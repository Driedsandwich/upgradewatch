import { setTimeout as sleep } from 'node:timers/promises';
import {
  createWalletClient,
  isAddressEqual,
  TransactionNotFoundError,
  WaitForTransactionReceiptTimeoutError,
} from 'viem';
import type { Hex } from 'viem';
import { privateKeyToAccount } from 'viem/accounts';
import { baseSepolia } from 'viem/chains';
import { env, json, message, openReader, registryAbi } from './chain.ts';

async function run() {
  const mode = process.argv[2];
  if (process.argv.length > 3 || (mode && mode !== '--dry-run')) {
    throw new Error('Usage: node app/reviewer.ts [--dry-run]');
  }
  const reader = await openReader();
  if (mode === '--dry-run') {
    const state = await reader.snapshot();
    const upgrade = await reader.lastUpgrade(state);
    console.log(json({ upgrade, explanation: await reader.explain(state) }));
    return;
  }

  const key = env('REVIEWER_PRIVATE_KEY');
  if (!/^0x[0-9a-fA-F]{64}$/.test(key)) throw new Error('Set REVIEWER_PRIVATE_KEY to a 32-byte 0x-prefixed key.');
  const account = privateKeyToAccount(key as Hex);
  if (!isAddressEqual(account.address, reader.reviewer)) throw new Error('REVIEWER_PRIVATE_KEY does not match the registry reviewer.');
  const wallet = createWalletClient({ account, chain: baseSepolia, transport: reader.transport });
  let pending: Hex | undefined;

  console.error(`Reviewing upgrades of ${reader.vault} on Base Sepolia.`);
  for (;;) {
    try {
      if (pending) {
        const pendingHash = pending;
        try {
          const receipt = await reader.client.waitForTransactionReceipt({ hash: pendingHash, timeout: 30_000 });
          console.error(json({ transactionHash: receipt.transactionHash, status: receipt.status }));
          pending = undefined;
        } catch (error) {
          if (!(error instanceof WaitForTransactionReceiptTimeoutError)) throw error;
          try {
            await reader.client.getTransaction({ hash: pendingHash });
          } catch (lookupError) {
            if (!(lookupError instanceof TransactionNotFoundError)) throw lookupError;
            console.error(`Verdict transaction ${pendingHash} is no longer visible. Checking the registry before retrying.`);
            pending = undefined;
          }
          if (pending) continue;
        }
      }

      const state = await reader.snapshot();
      if (state.upgradeBlock > 0n && state.blockNumber > state.upgradeBlock && !await reader.verdict(state)) {
        await reader.lastUpgrade(state);
        const prediction = await reader.explain(state);
        // A positive signal follows the authenticated exit. An unsafe verdict can be recorded even if exit failed.
        if (!prediction.safe || state.exitedBlock === state.upgradeBlock) {
          const { implementation, safe, score, codeHash } = prediction;
          const { request } = await reader.client.simulateContract({
            address: reader.registry,
            abi: registryAbi,
            functionName: 'submit',
            args: [implementation, state.upgradeBlock, safe, score, codeHash],
            account,
          });
          pending = await wallet.writeContract(request);
          console.error(json({ upgradeBlock: state.upgradeBlock, transactionHash: pending, ...prediction }));
        }
      }
    } catch (error) {
      console.error(message(error));
    }
    await sleep(1_000);
  }
}

run().catch((error) => {
  console.error(message(error));
  process.exitCode = 1;
});
