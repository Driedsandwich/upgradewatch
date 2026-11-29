import { createPublicClient, http, isAddressEqual, parseAbiItem, parseEventLogs } from 'viem';
import type { Hash } from 'viem';
import { address, env, exited, message, reentered, registryAbi, upgraded, vaultAbi, verdictEvent } from './chain.ts';
import type { Reader } from './chain.ts';
import { threshold } from './model.ts';

const exitRequest = parseAbiItem(
  'event reviewRequested(address indexed implementation, uint256 indexed upgradeBlock, bytes32 indexed originTxHash)',
);
const reentryRequest = parseAbiItem(
  'event ReentryRequested(address indexed implementation, uint256 indexed upgradeBlock, bytes32 indexed verdictTxHash, uint256 verdictBlock)',
);
const destination = parseAbiItem('function destination() view returns (address)');

export async function measure(reader: Reader, upgradeHash: Hash) {
  const { client, vault, registry, manager } = reader;
  const origin = await client.getTransactionReceipt({ hash: upgradeHash });
  const upgrades = parseEventLogs({ abi: [upgraded], logs: origin.logs.filter((log) => isAddressEqual(log.address, vault)) });
  if (origin.status !== 'success' || upgrades.length !== 1) {
    throw new Error('Expected a successful receipt with one Upgraded log from the configured vault.');
  }
  const epoch = origin.blockNumber;
  const { implementation } = upgrades[0].args;
  const recordedEpoch = await client.readContract({
    address: vault, abi: vaultAbi, functionName: 'lastUpgradeBlock', blockNumber: epoch,
  });
  if (recordedEpoch !== epoch) throw new Error('The receipt is outside the vault upgrade history.');

  const [reviewed, safe, score, codeHash, recordedBlock] = await client.readContract({
    address: registry, abi: registryAbi, functionName: 'reviews', args: [epoch],
  });
  const latest = await client.getBlockNumber();
  const canReenter = recordedBlock === 0n || safe;
  let exitHash: Hash | undefined;
  let reentryHash: Hash | undefined;
  for (let from = epoch; from <= latest && (!exitHash || (canReenter && !reentryHash)); from += 1_000n) {
    const to = from + 999n < latest ? from + 999n : latest;
    const [exits, returns] = await Promise.all([
      exitHash ? [] : client.getLogs({ address: manager, event: exited, args: { implementation, upgradeBlock: epoch },
        fromBlock: from, toBlock: to, strict: true }),
      reentryHash || !canReenter ? [] : client.getLogs({ address: manager, event: reentered, args: { implementation, upgradeBlock: epoch },
        fromBlock: from, toBlock: to, strict: true }),
    ]);
    exitHash ??= exits.find((log) => !log.removed)?.transactionHash;
    reentryHash ??= returns.find((log) => !log.removed)?.transactionHash;
  }

  const verdicts = recordedBlock === 0n ? [] : await client.getLogs({
    address: registry, event: verdictEvent, args: { implementation }, fromBlock: recordedBlock,
    toBlock: recordedBlock, strict: true,
  });
  const verdictHash = verdicts.find((log) => !log.removed)?.transactionHash;
  if (recordedBlock && (verdicts.length !== 1 || !isAddressEqual(reviewed, implementation) || !verdictHash)) {
    throw new Error('The registry review could not be matched to its Verdict log.');
  }

  async function baseStage(hash?: Hash) {
    if (!hash) return null;
    const receipt = await client.getTransactionReceipt({ hash });
    const block = await client.getBlock({ blockHash: receipt.blockHash });
    return { chainId: 84532, transactionHash: hash, blockNumber: receipt.blockNumber,
      timestamp: block.timestamp, gasUsed: receipt.gasUsed, status: receipt.status };
  }

  async function optionalReaction(name: string, sourceHash?: Hash, verdictBlock?: bigint) {
    const hint = process.env[name] as Hash | undefined;
    if (!hint && (!sourceHash || !process.env.LASNA_RPC_URL || !process.env.REACTIVE_ADDRESS)) {
      return { stage: null, error: null };
    }
    try {
      if (hint && !/^0x[0-9a-fA-F]{64}$/.test(hint)) throw new Error(`Set ${name} to a transaction hash.`);
      if (!sourceHash) throw new Error(`No matching Base Sepolia event for ${name}.`);
      const lasna = createPublicClient({ transport: http(env('LASNA_RPC_URL'), { timeout: 10_000, retryCount: 0 }) });
      if (await lasna.getChainId() !== 5318007) throw new Error('LASNA_RPC_URL must serve chain 5318007.');
      const reactive = address('REACTIVE_ADDRESS');
      const hintedReceipt = hint ? await lasna.getTransactionReceipt({ hash: hint }) : undefined;
      const start = hintedReceipt?.blockNumber ?? BigInt(env('REACTIVE_DEPLOYMENT_BLOCK'));
      if (start < 0n) throw new Error('REACTIVE_DEPLOYMENT_BLOCK must be a nonnegative Lasna block number.');
      const end = hintedReceipt?.blockNumber ?? await lasna.getBlockNumber();

      for (let from = start; from <= end; from += 1_000n) {
        const range = { address: reactive, fromBlock: from, toBlock: from + 999n < end ? from + 999n : end,
          strict: true as const };
        const logs = verdictBlock === undefined
          ? await lasna.getLogs({ ...range, event: exitRequest,
            args: { implementation, upgradeBlock: epoch, originTxHash: sourceHash } })
          : (await lasna.getLogs({ ...range, event: reentryRequest,
            args: { implementation, upgradeBlock: epoch, verdictTxHash: sourceHash } }))
            .filter((log) => log.args.verdictBlock === verdictBlock);
        const match = logs.find((log) => !log.removed && (!hint || log.transactionHash === hintedReceipt?.transactionHash));
        if (!match?.transactionHash) continue;
        const receipt = hintedReceipt ?? await lasna.getTransactionReceipt({ hash: match.transactionHash });
        if (receipt.status !== 'success' || receipt.blockHash !== match.blockHash) {
          throw new Error('The Lasna callback request could not be matched to a successful receipt.');
        }
        const [block, configuredManager] = await Promise.all([
          lasna.getBlock({ blockHash: receipt.blockHash }),
          lasna.readContract({
            address: reactive, abi: [destination], functionName: 'destination', blockNumber: receipt.blockNumber,
          }),
        ]);
        if (!isAddressEqual(configuredManager, manager)) {
          throw new Error('The Lasna callback request targeted a different deposit manager.');
        }
        return { stage: { chainId: 5318007, transactionHash: receipt.transactionHash, blockNumber: receipt.blockNumber,
          timestamp: block.timestamp, gasUsed: receipt.gasUsed, eventEmitter: match.address }, error: null };
      }
      if (hint) throw new Error(`The receipt in ${name} has no matching Omni callback request.`);
      return { stage: null, error: null };
    } catch (error) {
      return { stage: null, error: message(error) };
    }
  }

  const [upgrade, exit, verdict, reentry, exitReaction, reentryReaction] = await Promise.all([
    baseStage(upgradeHash), baseStage(exitHash), baseStage(verdictHash), baseStage(reentryHash),
    optionalReaction('EXIT_REACT_TX_HASH', upgradeHash),
    optionalReaction('REENTER_REACT_TX_HASH', safe && score >= threshold ? verdictHash : undefined, recordedBlock),
  ]);
  return {
    vault, manager, registry, implementation, upgradeBlock: epoch,
    upgrade, exitReaction: exitReaction.stage, exitReactionError: exitReaction.error, exit,
    verdict: verdict ? { ...verdict, safe, score, codeHash } : null,
    reentryReaction: reentryReaction.stage, reentryReactionError: reentryReaction.error, reentry,
    upgradeToExitSeconds: upgrade && exit ? exit.timestamp - upgrade.timestamp : null,
    verdictToReentrySeconds: verdict && reentry ? reentry.timestamp - verdict.timestamp : null,
    upgradeToReentrySeconds: upgrade && reentry ? reentry.timestamp - upgrade.timestamp : null,
  };
}
