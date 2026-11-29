import {
  BaseError,
  createPublicClient,
  getAddress,
  http,
  isAddressEqual,
  keccak256,
  parseAbi,
  parseAbiItem,
  zeroAddress,
} from 'viem';
import { baseSepolia } from 'viem/chains';
import type { Address } from 'viem';
import { evaluate, threshold } from './model.ts';

export const vaultAbi = parseAbi([
  'function implementation() view returns (address)',
  'function lastUpgradeBlock() view returns (uint256)',
]);
export const registryAbi = parseAbi([
  'function vault() view returns (address)',
  'function reviewer() view returns (address)',
  'function reviews(uint256) view returns (address implementation, bool safe, uint16 score, bytes32 codeHash, uint256 recordedBlock)',
  'function submit(address implementation, uint256 upgradeBlock, bool safe, uint16 score, bytes32 codeHash)',
]);
const managerAbi = parseAbi([
  'function vault() view returns (address)',
  'function registry() view returns (address)',
  'function credits() view returns (address)',
  'function depositedCredits() view returns (uint256)',
  'function exitedUpgradeBlock() view returns (uint256)',
  'function reenteredUpgradeBlock() view returns (uint256)',
  'function isPinned(address) view returns (bool)',
]);
const creditsAbi = parseAbi(['function balanceOf(address) view returns (uint256)']);
export const upgraded = parseAbiItem('event Upgraded(address indexed implementation)');
export const verdictEvent = parseAbiItem('event Verdict(address indexed implementation, bool safe, uint16 score)');
export const exited = parseAbiItem(
  'event Exited(address indexed implementation, uint256 indexed upgradeBlock, uint256 credits, uint256 at)',
);
export const reentered = parseAbiItem(
  'event Reentered(address indexed implementation, uint256 indexed upgradeBlock, uint256 credits, uint256 at)',
);

export function env(name: string) {
  const value = process.env[name];
  if (!value) throw new Error(`Set ${name} in the environment.`);
  return value;
}

export function address(name: string): Address {
  try {
    const value = getAddress(env(name));
    if (value === zeroAddress) throw new Error();
    return value;
  } catch {
    throw new Error(`Set ${name} to a nonzero address.`);
  }
}

export function message(error: unknown) {
  return error instanceof BaseError ? error.shortMessage : error instanceof Error ? error.message : String(error);
}

export function json(value: unknown) {
  return JSON.stringify(value, (_, item) => typeof item === 'bigint' ? item.toString() : item, 2);
}

export async function openReader() {
  const transport = http(env('BASE_SEPOLIA_RPC_URL'), { timeout: 10_000, retryCount: 0 });
  const client = createPublicClient({ chain: baseSepolia, transport, cacheTime: 0 });
  if (await client.getChainId() !== baseSepolia.id) throw new Error('BASE_SEPOLIA_RPC_URL must serve chain 84532.');
  const vault = address('VAULT_ADDRESS');
  const registry = address('VERDICT_REGISTRY_ADDRESS');
  const manager = address('DEPOSIT_MANAGER_ADDRESS');

  const [registryVault, managerVault, managerRegistry, credits, reviewer] = await Promise.all([
    client.readContract({ address: registry, abi: registryAbi, functionName: 'vault' }),
    client.readContract({ address: manager, abi: managerAbi, functionName: 'vault' }),
    client.readContract({ address: manager, abi: managerAbi, functionName: 'registry' }),
    client.readContract({ address: manager, abi: managerAbi, functionName: 'credits' }),
    client.readContract({ address: registry, abi: registryAbi, functionName: 'reviewer' }),
  ]);
  if (!isAddressEqual(registryVault, vault) || !isAddressEqual(managerVault, vault) || !isAddressEqual(managerRegistry, registry)) {
    throw new Error('The vault, review registry and deposit manager addresses do not agree.');
  }

  async function snapshot() {
    const blockNumber = await client.getBlockNumber();
    const [implementation, upgradeBlock, exitedBlock, reenteredBlock] = await Promise.all([
      client.readContract({ address: vault, abi: vaultAbi, functionName: 'implementation', blockNumber }),
      client.readContract({ address: vault, abi: vaultAbi, functionName: 'lastUpgradeBlock', blockNumber }),
      client.readContract({ address: manager, abi: managerAbi, functionName: 'exitedUpgradeBlock', blockNumber }),
      client.readContract({ address: manager, abi: managerAbi, functionName: 'reenteredUpgradeBlock', blockNumber }),
    ]);
    return { blockNumber, implementation, upgradeBlock, exitedBlock, reenteredBlock };
  }

  type Snapshot = Awaited<ReturnType<typeof snapshot>>;

  async function lastUpgrade(state: Snapshot) {
    if (!state.upgradeBlock) return null;
    const [logs, block] = await Promise.all([
      client.getLogs({
        address: vault,
        event: upgraded,
        args: { implementation: state.implementation },
        fromBlock: state.upgradeBlock,
        toBlock: state.upgradeBlock,
        strict: true,
      }),
      client.getBlock({ blockNumber: state.upgradeBlock }),
    ]);
    const matches = logs.filter((log) => !log.removed && log.blockHash === block.hash);
    if (matches.length !== 1) throw new Error('Expected one matching Upgraded log for the active upgrade.');
    return {
      implementation: state.implementation,
      blockNumber: state.upgradeBlock,
      timestamp: block.timestamp,
      transactionHash: matches[0].transactionHash,
    };
  }

  async function verdict(state: Snapshot) {
    if (!state.upgradeBlock) return null;
    const [implementation, safe, score, codeHash, recordedBlock] = await client.readContract({
      address: registry,
      abi: registryAbi,
      functionName: 'reviews',
      args: [state.upgradeBlock],
      blockNumber: state.blockNumber,
    });
    return implementation === zeroAddress ? null : { implementation, safe, score, threshold, codeHash, recordedBlock };
  }

  async function explain(state: Snapshot) {
    const code = await client.getCode({ address: state.implementation, blockNumber: state.blockNumber });
    if (!code || code === '0x') throw new Error('No runtime bytecode was returned for the current implementation.');
    return { implementation: state.implementation, codeHash: keccak256(code), ...evaluate(code) };
  }

  async function status() {
    const state = await snapshot();
    const [upgrade, publishedVerdict, explanation, position, outside, pinned] = await Promise.all([
      lastUpgrade(state),
      verdict(state),
      explain(state),
      client.readContract({
        address: manager, abi: managerAbi, functionName: 'depositedCredits', blockNumber: state.blockNumber,
      }),
      client.readContract({
        address: credits, abi: creditsAbi, functionName: 'balanceOf', args: [manager], blockNumber: state.blockNumber,
      }),
      client.readContract({
        address: manager, abi: managerAbi, functionName: 'isPinned', args: [state.implementation], blockNumber: state.blockNumber,
      }),
    ]);
    return {
      chainId: baseSepolia.id,
      vault,
      registry,
      manager,
      reviewer,
      credits,
      ...state,
      position,
      creditsOutsideVault: outside,
      codePinned: pinned,
      lastUpgrade: upgrade,
      verdict: publishedVerdict,
      explanation,
      explanationMatchesVerdict: publishedVerdict === null ? null
        : publishedVerdict.codeHash === explanation.codeHash
          && publishedVerdict.safe === explanation.safe && publishedVerdict.score === explanation.score,
    };
  }

  return { client, transport, vault, registry, manager, reviewer, snapshot, lastUpgrade, verdict, explain, status };
}

export type Reader = Awaited<ReturnType<typeof openReader>>;
