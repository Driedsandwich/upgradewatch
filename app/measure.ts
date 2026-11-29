import { createPublicClient, decodeFunctionData, http, isAddressEqual, parseAbi, parseAbiItem, parseEventLogs } from 'viem';
import type { Hash, Hex } from 'viem';
import { env, exited, message, reentered, registryAbi, upgraded, vaultAbi, verdictEvent } from './chain.ts';
import type { Reader } from './chain.ts';

const callback = parseAbiItem('event Callback(uint256 indexed chainId, address indexed target, uint64 indexed gasLimit, bytes payload)');
const destinationAbi = parseAbi([
  'function exit(address rvmId, address implementation, uint256 upgradeBlock)',
  'function reenter(address rvmId, address implementation, uint256 upgradeBlock, uint256 verdictBlock)',
]);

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

  async function lasnaStage(name: string, method: 'exit' | 'reenter', hash: Hex) {
    if (!/^0x[0-9a-fA-F]{64}$/.test(hash)) throw new Error(`Set ${name} to a transaction hash.`);
    const lasna = createPublicClient({ transport: http(env('LASNA_RPC_URL'), { timeout: 10_000, retryCount: 0 }) });
    if (await lasna.getChainId() !== 5318007) throw new Error('LASNA_RPC_URL must serve chain 5318007.');
    const receipt = await lasna.getTransactionReceipt({ hash });
    const events = parseEventLogs({ abi: [callback], logs: receipt.logs });
    const matches = events.filter((event) => {
      if (event.args.chainId !== 84532n || !isAddressEqual(event.args.target, manager)) return false;
      try {
        const data = decodeFunctionData({ abi: destinationAbi, data: event.args.payload });
        return data.functionName === method && isAddressEqual(data.args[1], implementation) && data.args[2] === epoch
          && (data.functionName === 'exit' || data.args[3] === recordedBlock);
      } catch {
        return false;
      }
    });
    if (receipt.status !== 'success' || matches.length !== 1) {
      throw new Error(`The receipt in ${name} has no matching callback request.`);
    }
    return { chainId: 5318007, transactionHash: hash, blockNumber: receipt.blockNumber,
      gasUsed: receipt.gasUsed, eventEmitter: matches[0].address };
  }

  async function optionalReaction(name: string, method: 'exit' | 'reenter') {
    const hash = process.env[name] as Hex | undefined;
    if (!hash) return { stage: null, error: null };
    try {
      return { stage: await lasnaStage(name, method, hash), error: null };
    } catch (error) {
      return { stage: null, error: message(error) };
    }
  }

  const [upgrade, exit, verdict, reentry, exitReaction, reentryReaction] = await Promise.all([
    baseStage(upgradeHash), baseStage(exitHash), baseStage(verdictHash), baseStage(reentryHash),
    optionalReaction('EXIT_REACT_TX_HASH', 'exit'), optionalReaction('REENTER_REACT_TX_HASH', 'reenter'),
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
