# UpgradeWatch

UpgradeWatch watches the ERC-1967 vault proxy that holds a depositor's position. When the vault emits `Upgraded(address)`, a Reactive subscription requests an exit to a separate deposit manager. A small local neural network then scores the new implementation's runtime bytecode. A qualifying score triggers a second Reactive callback. The manager re-deposits only after a matching exit, an authenticated verdict, and a match against a pinned implementation address and code hash. The demonstration uses purpose-built credits on Base Sepolia and a Reactive contract on Lasna.

## Why Reactive

The security-sensitive signal is the proxy's upgrade event. A scheduled job discovers changes on its next poll, and a keeper or external bot needs its own trigger, a live process, and authority to move the position. Here, Lasna subscribes to two exact event filters and issues both authenticated callbacks through the Reactive transport. The reviewer can be offline while the first reaction requests exit. Its only on-chain role is submitting a verdict to the registry. The network's event delivery and callback billing are still dependencies.

```mermaid
sequenceDiagram
    participant A as Upgrade admin
    participant V as Vault proxy (Base Sepolia)
    participant R as ReactVM (Lasna subscription)
    participant M as Deposit manager (Base Sepolia)
    participant N as Local neural reviewer
    participant S as Verdict registry (Base Sepolia)
    A->>V: upgradeTo(V2 or V3)
    V-->>R: Upgraded(implementation)
    R->>R: Record reviewRequested
    R->>M: Callback exit
    M->>V: Withdraw the manager's position
    N->>V: Read active upgrade log and get runtime bytecode over RPC
    N->>N: Normalize features and run the local model
    opt Positive verdict
        N->>M: Confirm matching exit before publication
    end
    N->>S: Submit authenticated score for this upgrade
    S-->>R: Verdict(implementation, safe, score)
    alt Safe and score at least 8000
        R->>M: Callback reenter
        M->>M: Check current upgrade, matching exit, verdict and code pin
        M->>V: Re-deposit available credits if all checks pass
    else Unsafe or below threshold
        Note over M: Credits stay in the manager after a successful exit
    end
```

The deployer registers both subscriptions on the Reactive Network instance in a separate transaction to keep deployment within the local gas budget. `react()` and `reviewRequested` run on the ReactVM instance. The reviewer reads the corresponding Base Sepolia event directly, so it can score without a Lasna event-indexing API. The fixture proxy permits one upgrade per block and records that block as the upgrade's identity. A verdict must be written in a later block and applies to the active upgrade only. Elapsed time uses block timestamps. The depositor can claim exited credits from the manager with `claimExited(uint256)`. A later reentry uses the credits still held by the manager. Repeated or stale callbacks are checked against the live implementation and the upgrade block at the destination.

Public getters for state written only in `react()` would show the default zero values on the Lasna Reactive Network instance because the writes happen in the ReactVM. UpgradeWatch keeps that reaction state private.

Each callback requests a 1,000,000 gas ceiling. The delivery transport subtracts its overhead and forwards the remainder to the manager. Billing depends on gas consumed during execution.

## Build and test

Use Forge 1.10.0, Node.js 22.18 or newer, and Python with NumPy for model training and parity tests. After installing the Reactive dependency, `forge build` and `forge test -vv` select Solidity 0.8.28 from `foundry.toml`. On machines with a read-only home directory, use the checked compiler in the ignored `.tools` directory and pass its path with `--use`.

```sh
mkdir -p .tmp .tools
export TMPDIR="$PWD/.tmp"
curl -fL 'https://raw.githubusercontent.com/ethereum/solc-bin/gh-pages/linux-amd64/solc-linux-amd64-v0.8.28+commit.7893614a' \
  -o .tools/solc-0.8.28
printf '%s  %s\n' '9a0fb7e0db2c0641dbae1c5cc645dc686820c83af516226abb1c0a2f76636f25' \
  .tools/solc-0.8.28 | sha256sum -c -
chmod +x .tools/solc-0.8.28
forge install Reactive-Network/reactive-lib@v0.1.1 --no-git
forge build --offline --use "$PWD/.tools/solc-0.8.28"
forge test --offline --use "$PWD/.tools/solc-0.8.28" --color never -vv
npm ci --cache "$TMPDIR/npm-cache"
python3 -m venv "$TMPDIR/venv"
. "$TMPDIR/venv/bin/activate"
python3 -m pip install --cache-dir "$TMPDIR/pip-cache" -r model/requirements.txt
npm run typecheck
npm test
```

The installed Reactive dependency is tag `v0.1.1`, commit `8e54666dc49773c1bf09116abd11909e243b5779`. The Forge suite passes real logs from `vm.recordLogs()` into `react()`. The mock proxy subtracts fixed overhead from the callback ceiling and calls `pay()` after successful target delivery. With 75,000 gas of fixture overhead, the old 200,000 ceiling fails reentry. The same payload succeeds with zero overhead at the old ceiling and with 75,000 overhead at the new ceiling. The fixed overhead and mock charge are test parameters.

| Local Forge measurement | Gas |
| --- | ---: |
| `react(Upgraded)` external call | 59,335 |
| Exit callback target call | 88,949 |
| `react(Verdict)` external call | 41,682 |
| Reentry callback target call | 159,651 |
| Reactive deployment including estimated intrinsic gas | 808,952 |
| Subscription registration including estimated intrinsic gas | 363,494 |

`testHappyPathV2AndGas` measures the four calls, including their external call overhead. The target measurements stop before `pay()`. `testReactiveDeploymentUnderLocalGasBudget` estimates intrinsic gas separately for the two deployment steps. Public-testnet receipt gas is unmeasured. The Node tests check TypeScript/Python parity, CLI, receipt measurement, MCP and the reviewer dry run against local fixtures.

### Model

The model is a NumPy-trained network with one 16-unit ReLU hidden layer and a sigmoid output. It uses normalized opcode frequencies, clipped counts of `SELFDESTRUCT`, `DELEGATECALL` and `CALL`, and selector candidates such as ownership changes. It also looks for two instruction patterns near a standard token transfer. One matches a literal in the recipient slot. The other matches a caller check near a balance read followed by a transfer. The training vocabulary excludes the V3 and V4 outflow entry points.

The output is a preference for safe on a 0–10000 basis-point scale. A safe verdict at or above 8000 can authorize reentry for an address and code hash on the manager's pin list. Either a low score or a pin mismatch keeps credits in the manager after exit. To explain a prediction, the code zeros one feature at a time and reports the largest score changes. A negative impact means the feature lowered the safe score. Effects can overlap when several features flag the same bytecode.

The reviewer and read-only clients use the checked-in weights in `model/weights.json`. These commands regenerate the weights from the V1/V2 build and seeded synthetic generator, then check the held-out V3 and V4 builds.

```sh
forge build
OPENBLAS_NUM_THREADS=1 python3 model/train.py
npm test
```

## Deploy to the testnets

Deploy UpgradeWatch on Base Sepolia (84532) and Lasna (5318007). The scripts read those chain IDs and the Base Sepolia callback proxy from `config/chains.json`. The supplied audit lists Base Sepolia, Ethereum Sepolia (11155111), Unichain Sepolia (1301) and Lasna as eligible both as origin and destination. UpgradeWatch was built for the Base Sepolia and Lasna route. On Lasna the audit records code at both reactive-lib's default service address (`0x0000000000000000000000000000000000fffFfF`) and the system address (`0x8888888888888888888888888888888888888888`). Subscriptions and VM detection use the reactive-lib default. Use the Base Sepolia faucet entry from the config if you need lREACT. Deployment scripts reject a mismatched chain or missing service code.

Set environment variables in your shell using the names in `config/env.sample`. Use three distinct accounts:

| Account | Environment | Funding |
| --- | --- | --- |
| Deployer, depositor and RVM ID | `DEPLOYER_PRIVATE_KEY` | Base Sepolia ETH and Lasna lREACT |
| Vault upgrade admin | `UPGRADE_ADMIN_ADDRESS`, `UPGRADE_PRIVATE_KEY` | Base Sepolia ETH |
| Reviewer | `REVIEWER_ADDRESS`, `REVIEWER_PRIVATE_KEY` | Base Sepolia ETH for verdicts |

Use the same deployer key on both chains because `AbstractCallback` sets the expected RVM ID to the deposit manager's deployer. Dedicate that RVM ID to UpgradeWatch for the demo. The CLI and MCP need only the Base Sepolia RPC URL and the three public Base Sepolia addresses.

1. Set `BASE_SEPOLIA_RPC_URL` and `LASNA_RPC_URL`. Set `BASE_CALLBACK_TOPUP_WEI` and `LASNA_TOPUP_WEI` to fund the manager and the Reactive contract at creation in their respective native test currency. Unset values default to zero. If using the compiler in `.tools`, export `FOUNDRY_SOLC="$PWD/.tools/solc-0.8.28"` in the deployment shell. Deploy Base Sepolia contracts and save the returned proxy, registry and manager addresses as `VAULT_ADDRESS`, `VERDICT_REGISTRY_ADDRESS` and `DEPOSIT_MANAGER_ADDRESS`. Save the V2 and V3 addresses for the demo.

   ```sh
   script/broadcast.sh base
   ```

2. Set `FIRST_WATCHED_BLOCK` to a Base Sepolia block after the vault deployment block, at or before any demonstration upgrade. Deploy the Lasna contract and set `REACTIVE_ADDRESS` to its returned address. Register both event subscriptions using the same deployer key before upgrading.

   ```sh
   script/broadcast.sh lasna
   cast send "$REACTIVE_ADDRESS" 'registerSubscriptions()' \
     --rpc-url "$LASNA_RPC_URL" --private-key "$DEPLOYER_PRIVATE_KEY"
   ```

3. Confirm the balances and clear vendor-reported debt on both chains before running the demo. If you need to add funds after deployment, send only the additional wei required. The inherited `coverDebt()` pays the current vendor-reported debt from the contract's native balance.

   ```sh
   cast balance "$DEPOSIT_MANAGER_ADDRESS" --rpc-url "$BASE_SEPOLIA_RPC_URL"
   cast balance "$REACTIVE_ADDRESS" --rpc-url "$LASNA_RPC_URL"
   cast send "$DEPOSIT_MANAGER_ADDRESS" 'coverDebt()' \
     --rpc-url "$BASE_SEPOLIA_RPC_URL" --private-key "$DEPLOYER_PRIVATE_KEY"
   cast send "$REACTIVE_ADDRESS" 'coverDebt()' \
     --rpc-url "$LASNA_RPC_URL" --private-key "$DEPLOYER_PRIVATE_KEY"
   ```

   If more funding is needed, set the corresponding `BASE_EXTRA_WEI` or `LASNA_EXTRA_WEI` and execute that chain's top-up command before retrying `coverDebt()`.

   ```sh
   cast send "$DEPOSIT_MANAGER_ADDRESS" --value "$BASE_EXTRA_WEI" \
     --rpc-url "$BASE_SEPOLIA_RPC_URL" --private-key "$DEPLOYER_PRIVATE_KEY"
   cast send "$REACTIVE_ADDRESS" --value "$LASNA_EXTRA_WEI" \
     --rpc-url "$LASNA_RPC_URL" --private-key "$DEPLOYER_PRIVATE_KEY"
   ```

4. Set `DEMO_CREDITS` to an integer between 1 and 1000 and seed the initial V1 position. The optional dry run reads and scores it using public settings.

   ```sh
   script/broadcast.sh seed
   npm run review -- --dry-run
   ```

If Forge fails during on-chain simulation, first check the broadcast records and receipts to see which transactions, if any, were sent. For a step that has sent no transactions, rerun it with `--skip-simulation`. The script still runs its local chain, service and role checks. The same flag is available for the seed and upgrade steps.

```sh
script/broadcast.sh base --skip-simulation
script/broadcast.sh lasna --skip-simulation
```

## Run the demo and capture evidence

1. Check the initial position with `bin/upgradewatch status`. To demonstrate that exit is independent of the reviewer, leave the reviewer stopped for the first upgrade until the exit arrives.
2. Set `NEXT_IMPLEMENTATION` to V2 and send the upgrade. Save the upgrade transaction hash. Observe the exit while the reviewer is stopped, then start the reviewer. The V2 verdict should lead to the reentry callback and restore the vault position.

   ```sh
   script/broadcast.sh upgrade
   ```

   After observing the exit, run `npm run review` in a separate terminal with the reviewer key and Base Sepolia settings.

3. After V2 reentry, set `NEXT_IMPLEMENTATION` to V3 and run the same command. Expect another exit and an unsafe verdict with the credits remaining in the manager. Show `codePinned` and the model score in `bin/upgradewatch status` for both runs. On pinned V2 the model can authorize or withhold reentry. On unpinned V3 the manager blocks reentry even if the reviewer scores it safe. The demo exercises the upgrade signal, so leave V3's fixture outflow function alone.
4. For a held-out example, score V4 offline. It uses a different function and literal recipient, and the fixed token recipient pattern lowers its score.

   ```sh
   python3 model/model.py "$(node -p "require('./out/Vault.sol/VaultV4.json').deployedBytecode.object")"
   ```

5. Run the read-only measurement command for each Base Sepolia upgrade hash. It correlates `Upgraded`, `Verdict`, `Exited` and `Reentered` by implementation and upgrade block and reports receipt gas and block timestamps. Supply `EXIT_REACT_TX_HASH` and, for V2, `REENTER_REACT_TX_HASH` when the corresponding Lasna receipts are available. The command checks those receipts for matching callback payloads. It returns the Base Sepolia evidence when reaction hashes are unset or the optional lookups fail. Missing stages are `null`, and failed Lasna lookups have companion error fields. Timestamp differences have second resolution.

   ```sh
   bin/upgradewatch measure "$UPGRADE_TX_HASH"
   ```

For submission, publish the repository, list the Base Sepolia and Lasna deployment addresses, and link the upgrade, Reactive reaction, destination callback and verdict transactions for both demonstrations. Record a video under three minutes covering the initial position, V2 exit and reentry, V3 exit and unsafe verdict, and the explanation from `upgradewatch status`. Live deployment, transaction links, network latency and the video still require a testnet run with the operator's keys.

### Recover a missed delivery

Check `bin/upgradewatch status` for the active implementation and upgrade block. If `exitedBlock` differs from `upgradeBlock`, the depositor can retry the exit on Base Sepolia. If a matching exit and qualifying verdict exist but `reenteredBlock` differs from `upgradeBlock`, use the verdict's `recordedBlock` for reentry. Both retries share the callback checks and are idempotent. The depositor pays the Base Sepolia gas. Wait for the automatic callback when collecting Reactive transport evidence, and label any manual transaction as recovery.

```sh
cast send "$DEPOSIT_MANAGER_ADDRESS" 'retryExit(address,uint256)' "$IMPLEMENTATION" "$UPGRADE_BLOCK" \
  --rpc-url "$BASE_SEPOLIA_RPC_URL" --private-key "$DEPLOYER_PRIVATE_KEY"
cast send "$DEPOSIT_MANAGER_ADDRESS" 'retryReentry(address,uint256,uint256)' \
  "$IMPLEMENTATION" "$UPGRADE_BLOCK" "$VERDICT_BLOCK" \
  --rpc-url "$BASE_SEPOLIA_RPC_URL" --private-key "$DEPLOYER_PRIVATE_KEY"
```

## Read-only CLI and MCP

```sh
export PATH="$PWD/bin:$PATH"
upgradewatch status
```

The status output includes the vault address, manager-tracked position, credits outside the vault, latest upgrade, recorded verdict, current code pin and model explanation. Before the first upgrade, `lastUpgrade` and `verdict` are null. The explanation is a fresh local inference. The status output flags whether its bytecode hash and score agree with the published verdict.

Start MCP over stdio using `node /absolute/path/to/UpgradeWatch/app/mcp.ts` from an MCP host. Pass `BASE_SEPOLIA_RPC_URL`, `VAULT_ADDRESS`, `VERDICT_REGISTRY_ADDRESS` and `DEPOSIT_MANAGER_ADDRESS` as process environment variables. The tools take no arguments.

| Tool | Result |
| --- | --- |
| `last_upgrade` | The active upgrade's implementation, source block, timestamp and transaction hash |
| `verdict` | The recorded verdict, score, code hash and recording block |
| `explain` | The live bytecode score, opcode counts, PUSH4 candidates and feature impacts |

## Limits

- This is a test-credit demonstration with a purpose-built proxy. Production custody requires a security audit and independent review of each approved implementation. The model processes a linear byte scan, including unreachable bytes, and PUSH4 values are selector candidates. It has no execution traces, storage analysis, or full control-flow recovery.
- Training uses synthetic snippets and variants of V1/V2. V3/V4 are fixture checks, and the synthetic holdout comes from the same generator. The transfer patterns use proximity in the instruction stream and can miss other compiler layouts, recipient sources, authorization schemes and token interfaces. For example, V4's score is driven by the fixed recipient feature because the caller-check pattern misses its compiled layout. Scores are uncalibrated for arbitrary production bytecode. The pins are fixed to the two known demo builds.
- Exit is best-effort. It calls the currently installed implementation's withdrawal and checks the resulting credit movement. An upgrade may move funds before any callback or make that withdrawal fail. Transaction order, reorgs, network outages, or unpaid debt can delay exit or reentry. ReactVM emits each callback at most once per upgrade, and live automatic redelivery is unverified. The manual fallback requires the depositor and the active upgrade, and an unsafe or unpinned target still prevents reentry. The reviewer can skip rapidly superseded upgrades.
- A single reviewer key can withhold a verdict, score an approved build incorrectly, or spend its own transaction funds. The registry grants it verdict submission authority and the manager independently checks the live upgrade and pin. Credit positions and keys in the demo should be separate from production positions and keys.
- The upgrade, verdict, subscription and recovery triggers require their assigned private keys or the authenticated Reactive proxy. Anyone can fund a contract or call the inherited `coverDebt()`, which pays only the outstanding amount reported by the configured vendor. Availability of ReactVM logs over standard `eth_getLogs` and WebSocket is unverified. The measurement command uses Base Sepolia events for destination evidence, including when the depositor recovers a missed callback.
