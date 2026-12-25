# UpgradeWatch

UpgradeWatch watches the ERC-1967 vault proxy that holds a depositor's position. When the vault emits `Upgraded(address)`, a Reactive subscription requests an exit to a separate deposit manager. A small local neural network then scores the new implementation's runtime bytecode. A qualifying score triggers a second Reactive callback. The manager re-deposits only after a matching exit, an authenticated verdict, and a match against a pinned implementation address and code hash. The demonstration uses purpose-built credits on Base Sepolia and a Reactive contract on Lasna.

## Testnet run

Two upgrades of the demo vault proxy on 2026-11-29 UTC, on Base Sepolia and Reactive Lasna. Run 1 upgraded to the harmless V2: Lasna requested the exit, the credits left the vault for the deposit manager, the reviewer wrote a safe verdict, and a second Lasna reaction returned the credits. Run 2 upgraded to the drain-path V3: the exit ran, the reviewer wrote an unsafe verdict with score 0, and the credits stayed in the manager with no re-entry. In run 1 the exit was observed before the reviewer was started. Block timestamps put the exit 2 s after the V2 upgrade and the re-entry 2 s after the verdict; the V3 exit came 1 s after the upgrade. The run 1 re-entry came 141 s after the upgrade (`upgradeToReentrySeconds`).

| Run | Step | Chain | Transaction |
| --- | --- | --- | --- |
| 1 (V2) | Proxy upgraded to V2 | Base Sepolia | `0x898853d9…ba0c` |
| 1 (V2) | Reaction to `Upgraded`, exit requested | Lasna | `0xb9c35705…8e32` |
| 1 (V2) | Exit callback | Base Sepolia | `0xa57203fa…fcd4` |
| 1 (V2) | Reviewer verdict, safe, score 9,994 | Base Sepolia | `0xcc4f4267…7a8c` |
| 1 (V2) | Reaction to `Verdict`, re-entry requested | Lasna | `0x70ee63e8…9b4a` |
| 1 (V2) | Re-entry callback | Base Sepolia | `0x9a31609f…1e9e` |
| 2 (V3) | Proxy upgraded to V3 | Base Sepolia | `0x496d0a4d…35b0` |
| 2 (V3) | Reaction to `Upgraded`, exit requested | Lasna | `0x14ef5424…df05` |
| 2 (V3) | Exit callback | Base Sepolia | `0x648717e0…4d13` |
| 2 (V3) | Reviewer verdict, unsafe, score 0 (no re-entry) | Base Sepolia | `0x997f97d0…0861` |

Receipt gas from the measure files: Lasna exit reaction 99,435 (V2) and 82,323 (V3), Base Sepolia exit callback 129,004 (V2) and 111,892 (V3), re-entry callback 189,619 (V2). One run each, so no distribution is claimed, and this is a test-credit demonstration, not an audit.

Records: [`deployments/DEMO_RUN_2026-11-30.md`](deployments/DEMO_RUN_2026-11-30.md) (contract addresses and full hashes), [`deployments/measure_0x898853d9.json`](deployments/measure_0x898853d9.json) (V2 run), [`deployments/measure_0x496d0a4d.json`](deployments/measure_0x496d0a4d.json) (V3 run) and [`deployments/lasna-omni.json`](deployments/lasna-omni.json) (deployment transactions).

Demo video: https://youtu.be/LlJ9ZJMhG5A

## Why Reactive

The security-sensitive signal is the proxy's upgrade event. A scheduled job discovers changes on its next poll, and a keeper or external bot needs its own trigger, a live process, and authority to move the position. Here, Lasna subscribes to two exact event filters and issues both authenticated callbacks through the Reactive transport. The reviewer can be offline while the first reaction requests exit. Its only on-chain role is submitting a verdict to the registry. The network's event delivery and callback billing are still dependencies.

```mermaid
sequenceDiagram
    participant A as Upgrade admin
    participant V as Vault proxy (Base Sepolia)
    participant R as UpgradeWatchReactive (Lasna Omni)
    participant M as Deposit manager (Base Sepolia)
    participant N as Local neural reviewer
    participant S as Verdict registry (Base Sepolia)
    A->>V: upgradeTo(V2 or V3)
    V-->>R: Upgraded(implementation)
    R->>R: Request exit via the Omni system and emit reviewRequested
    R->>M: Deliver exit through the callback proxy
    M->>V: Withdraw the manager's position
    N->>V: Read active upgrade log and get runtime bytecode over RPC
    N->>N: Normalize features and run the local model
    opt Positive verdict
        N->>M: Confirm matching exit before publication
    end
    N->>S: Submit authenticated score for this upgrade
    S-->>R: Verdict(implementation, safe, score)
    alt Safe and score at least 8000
        R->>R: Request reentry via the Omni system and emit ReentryRequested
        R->>M: Deliver reentry through the callback proxy
        M->>M: Check current upgrade, matching exit, verdict and code pin
        M->>V: Re-deposit available credits if all checks pass
    else Unsafe or below threshold
        Note over M: Credits stay in the manager after a successful exit
    end
```

The Lasna contract registers both subscriptions in its constructor. The Omni system at `0x8888888888888888888888888888888888888888` invokes `react()` on that same contract. The contract keeps its reaction state there and emits request logs that the Lasna RPC exposes through `eth_getLogs`. The Base Sepolia callback proxy supplies the Lasna contract's address as the first callback argument. The manager checks both the proxy and that address.

The reviewer reads the Base Sepolia event directly. The fixture proxy permits one upgrade per block and records that block as the upgrade's identity. A verdict must be written in a later block and applies to the active upgrade only. Elapsed time uses block timestamps. The depositor can claim exited credits from the manager with `claimExited(uint256)`. A later reentry uses the credits still held by the manager. Repeated or stale callbacks are checked against the live implementation and the upgrade block at the destination.

Each callback requests a 1,000,000 gas ceiling. The delivery transport subtracts its overhead and forwards the remainder to the manager. Billing depends on gas consumed during execution.

## Build and test

The local measurements use Forge 1.7.1 and Solidity 0.8.29. The app uses Node.js 22.18 or newer and Python with NumPy for model training and parity tests. `forge build` and `forge test -vv` select Solidity 0.8.29 from `foundry.toml`. On machines with a read-only home directory, put the compiler in the ignored `.tools` directory and pass its path with `--use`. The block below downloads the Linux x86-64 compiler; on other systems, skip the `curl`, `printf ... | sha256sum` and `chmod` lines and drop `--offline --use ...` from the two `forge` commands.

```sh
mkdir -p .tmp .tools
export TMPDIR="$PWD/.tmp"
curl -fL 'https://binaries.soliditylang.org/linux-amd64/solc-linux-amd64-v0.8.29+commit.ab55807c' \
  -o .tools/solc-0.8.29
printf '%s  %s\n' '18d418a40dc04d17656b1b5c8a7b35cfbab8942b51f38d005d5b59e8aa6637e0' \
  .tools/solc-0.8.29 | sha256sum -c -
chmod +x .tools/solc-0.8.29
forge install Reactive-Network/reactive-lib-omni@v0.1.0 --no-git
forge build --offline --use "$PWD/.tools/solc-0.8.29"
forge test --offline --use "$PWD/.tools/solc-0.8.29" --color never -vv
npm ci --cache "$TMPDIR/npm-cache"
python3 -m venv "$TMPDIR/venv"
. "$TMPDIR/venv/bin/activate"
python3 -m pip install --cache-dir "$TMPDIR/pip-cache" -r model/requirements.txt
npm run typecheck
npm test
```

The Omni dependency is tag `v0.1.0`, commit `3ade0dcf1d27e67e5783ef807e73a1b9e0c0cce8`. The Forge suite forwards logs captured by `vm.recordLogs()` through a mock Omni system at `0x8888…8888`. The mock records subscriptions and callback requests and models debt and reserves. The mock proxy injects the requesting contract's address, subtracts fixture transport overhead, delivers the call, and collects the fee through reserves or `pay()`. A 200,000-gas callback ceiling fails the fixture reentry with 75,000 gas of transport overhead. The same call succeeds at that ceiling with zero overhead and at the 1,000,000-gas ceiling with the fixture overhead.

| Local Forge measurement | Gas |
| --- | ---: |
| `react(Upgraded)` external call | 209,248 |
| Exit callback target call | 79,711 |
| `react(Verdict)` external call | 192,904 |
| Reentry callback target call | 142,913 |
| Reactive deployment with subscriptions and estimated intrinsic gas | 892,410 |

`testHappyPathV2AndGas` measures the external calls. The reaction figures include the mock system's callback request storage costs. The callback target figures stop before fee collection. `testReactiveDeploymentUnderLocalGasBudget` measures creation with both subscriptions and estimates intrinsic transaction gas from the creation input. The local creation figure of 892,410 gas is below the two Lasna creation figures of 1,760,347 and 1,968,493 gas from 2026-11-29 (UTC), documented in `test/UpgradeWatch.t.sol`. Public-testnet receipt gas for one run of each upgrade is in `deployments/measure_0x898853d9.json` and `deployments/measure_0x496d0a4d.json`. The Node tests check TypeScript/Python parity, CLI, receipt measurement, MCP and the reviewer dry run against local fixtures.

### Model

The model is a NumPy-trained network with one 16-unit ReLU hidden layer and a sigmoid output. It uses normalized opcode frequencies, clipped counts of `SELFDESTRUCT`, `DELEGATECALL` and `CALL`, and selector candidates such as ownership changes. It also looks for two instruction patterns near a standard token transfer. One matches a literal in the recipient slot. The other matches a caller check near a balance read followed by a transfer. The training vocabulary excludes the V3 and V4 outflow entry points.

The output is a preference for safe on a 0–10000 basis-point scale. A safe verdict at or above 8000 can authorize reentry for an address and code hash on the manager's pin list. Either a low score or a pin mismatch keeps credits in the manager after exit. To explain a prediction, the code zeros one feature at a time and reports the largest score changes. A negative impact means the feature lowered the safe score. Effects can overlap when several features flag the same bytecode.

The reviewer and read-only clients use the checked-in weights in `model/weights.json`. These commands regenerate the weights from the V1/V2 build and seeded synthetic generator, then check the held-out V3 and V4 builds.

```sh
forge build
OPENBLAS_NUM_THREADS=1 python3 model/train.py
npm test
```

## Testnet deployment

The deployment uses Base Sepolia (84532) for the vault, registry and deposit manager, and Lasna (5318007) for the Omni reactive contract. The script checks both chain IDs and the code at the Base Sepolia callback proxy and the Lasna system address from `config/chains.json`. The config also lists the Base Sepolia faucet for lREACT.

Set the variables in `config/env.sample` in your shell. Use three distinct accounts.

| Account | Environment | Funding |
| --- | --- | --- |
| Deployer and depositor | `DEPLOYER_PRIVATE_KEY` | Base Sepolia ETH and Lasna lREACT |
| Vault upgrade admin | `UPGRADE_ADMIN_ADDRESS`, `UPGRADE_PRIVATE_KEY` | Base Sepolia ETH |
| Reviewer | `REVIEWER_ADDRESS`, `REVIEWER_PRIVATE_KEY` | Base Sepolia ETH |

1. Set `BASE_SEPOLIA_RPC_URL` and `LASNA_RPC_URL`. The script requires Forge, Cast and `jq`. If you use the compiler from the build instructions, export `FOUNDRY_SOLC="$PWD/.tools/solc-0.8.29"`. Optionally set `BASE_CALLBACK_TOPUP_WEI` and `LASNA_TOPUP_WEI` to positive integer amounts in wei. They default to 0.01 Base Sepolia ETH and 0.1 lREACT. The deployer also needs Base Sepolia ETH for transaction gas. Before your first run, rename the committed `deployments/lasna-omni.json` (the record of the run above). The script stops if that file holds different accounts or funding amounts.

   Budget 0.25 lREACT for the default Lasna creation limit (`2,500,000 × 100 gwei = 250,000,000,000,000,000 wei`), plus the Lasna top-up and gas for the remaining Lasna transactions. To override the creation limit, set `REACTIVE_CREATION_GAS_LIMIT` to a positive integer and budget `limit × 100 gwei` for creation. `python3 test/deploy_omni_test.py` (Python 3.11 or newer) runs the script against local stand-ins for Forge and Cast and sends nothing.

   ```sh
   script/deploy-omni.sh
   ```

   The script deploys the origin contracts on Base Sepolia using `forge create --broadcast`, then deploys the reactive contract on Lasna with constructor subscriptions. It sets `FIRST_WATCHED_BLOCK` to the Base Sepolia vault deployment block plus one unless you set a later starting block. It deploys the deposit manager with the Base Sepolia proxy and the Lasna contract address, calls the owner-only `setDestination(address)`, then calls `depositTo(address)` on both chains. The Lasna transactions use a gas price of 100 gwei.

2. Read the public addresses, deployment blocks and transaction hashes in `deployments/lasna-omni.json`. The script records progress as it runs. Run it again with the same settings to reuse completed stages. If a broadcast result is missing or a transaction has failed, inspect the deployer account and receipt before retrying. Keep previous deployment records under a different filename if you want a fresh deployment.

   ```sh
   record=deployments/lasna-omni.json
   export VAULT_ADDRESS="$(jq -er '.contracts.vault.address' "$record")"
   export VERDICT_REGISTRY_ADDRESS="$(jq -er '.contracts.verdictRegistry.address' "$record")"
   export DEPOSIT_MANAGER_ADDRESS="$(jq -er '.contracts.depositManager.address' "$record")"
   export REACTIVE_ADDRESS="$(jq -er '.contracts.reactive.address' "$record")"
   export REACTIVE_DEPLOYMENT_BLOCK="$(jq -er '.contracts.reactive.blockNumber' "$record")"
   system="$(jq -er '.settings.lasna.systemContract' "$record")"
   proxy="$(jq -er '.settings.baseSepolia.callbackProxy' "$record")"
   cast call "$system" 'debt(address)(uint256)' "$REACTIVE_ADDRESS" --rpc-url "$LASNA_RPC_URL"
   cast call "$proxy" 'debt(address)(uint256)' "$DEPOSIT_MANAGER_ADDRESS" --rpc-url "$BASE_SEPOLIA_RPC_URL"
   ```

   Confirm both debts are zero before triggering the demo. To top up, call `depositTo` with the beneficiary and the additional amount in that chain's native currency.

   ```sh
   cast send "$system" 'depositTo(address)' "$REACTIVE_ADDRESS" --value "$LASNA_EXTRA_WEI" \
     --legacy --gas-price 100gwei --rpc-url "$LASNA_RPC_URL" --private-key "$DEPLOYER_PRIVATE_KEY"
   cast send "$proxy" 'depositTo(address)' "$DEPOSIT_MANAGER_ADDRESS" --value "$BASE_EXTRA_WEI" \
     --rpc-url "$BASE_SEPOLIA_RPC_URL" --private-key "$DEPLOYER_PRIVATE_KEY"
   ```

   Deposits clear service debt first and credit any remainder to reserves. Direct transfers to the app contracts add to their native balances. Their owners can call `coverDebt()` to pay outstanding service debt from those balances.

3. Set `DEMO_CREDITS` to an integer between 1 and 1000, then seed the V1 position. The optional dry run reads and scores it using public settings.

   ```sh
   script/broadcast.sh seed
   npm run review -- --dry-run
   ```

The seed and upgrade commands use the Base Sepolia Forge script and accept `--skip-simulation`. The status CLI and MCP use the Base Sepolia RPC URL and the three Base Sepolia app addresses.

## Run the demo and capture evidence

1. Check the initial position with `bin/upgradewatch status`. To demonstrate that exit is independent of the reviewer, leave the reviewer stopped for the first upgrade until the exit arrives.
2. Set `NEXT_IMPLEMENTATION` to the V2 address (`.contracts.vaultV2.address` in `deployments/lasna-omni.json`; V3 is `.contracts.vaultV3.address`) and send the upgrade. Save the upgrade transaction hash. Observe the exit while the reviewer is stopped, then start the reviewer. The V2 verdict should lead to the reentry callback and restore the vault position.

   ```sh
   script/broadcast.sh upgrade
   ```

   After observing the exit, run `npm run review` in a separate terminal with the reviewer key and Base Sepolia settings.

3. After V2 reentry, set `NEXT_IMPLEMENTATION` to V3 and run the same command. Expect another exit and an unsafe verdict with the credits remaining in the manager. Show `codePinned` and the model score in `bin/upgradewatch status` for both runs. On pinned V2 the model can authorize or withhold reentry. On unpinned V3 the manager blocks reentry even if the reviewer scores it safe. The demo exercises the upgrade signal, so leave V3's fixture outflow function alone.
4. For a held-out example, score V4 offline. It uses a different function and literal recipient, and the fixed token recipient pattern lowers its score.

   ```sh
   python3 model/model.py "$(node -p "require('./out/Vault.sol/VaultV4.json').deployedBytecode.object")"
   ```

5. Run the read-only measurement command for each Base Sepolia upgrade hash. It correlates `Upgraded`, `Verdict`, `Exited` and `Reentered` by implementation and upgrade block and reports receipt gas and block timestamps. With `LASNA_RPC_URL`, `REACTIVE_ADDRESS` and `REACTIVE_DEPLOYMENT_BLOCK` set, it also queries the Lasna contract's `reviewRequested` and `ReentryRequested` logs through `eth_getLogs`. It matches each request to its source transaction and to a successful Lasna receipt, then checks the configured recipient at that Lasna block. Set `EXIT_REACT_TX_HASH` or `REENTER_REACT_TX_HASH` to limit that lookup to the block of a known receipt. Missing stages are `null`, and failed Lasna lookups have companion error fields. Base Sepolia evidence is available independently of those lookups. Timestamp differences have second resolution.

   ```sh
   bin/upgradewatch measure "$UPGRADE_TX_HASH"
   ```

The testnet run recorded under Testnet run above provides the deployment, the transaction hashes and timing for one run of each upgrade, and the demo video is linked there. A latency distribution over repeated runs is not recorded.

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
- Exit is best-effort. It calls the currently installed implementation's withdrawal and checks the resulting credit movement. An upgrade may move funds before any callback or make that withdrawal fail. Transaction order, reorgs, network outages, or unpaid debt can delay exit or reentry. The Lasna contract requests each callback at most once per upgrade. Live automatic redelivery is unverified. The manual fallback requires the depositor and the active upgrade, and an unsafe or unpinned target still prevents reentry. The reviewer can skip rapidly superseded upgrades.
- A single reviewer key can withhold a verdict, score an approved build incorrectly, or spend its own transaction funds. The registry grants it verdict submission authority and the manager independently checks the live upgrade and pin. Credit positions and keys in the demo should be separate from production positions and keys.
- The upgrade, verdict, destination setup and recovery triggers require their assigned private keys. The callback path checks the Omni system, the callback proxy and the reactive contract address. Anyone can fund the service reserves. Each owner can invoke their contract’s `coverDebt()`. The measurement command uses Base Sepolia events for destination evidence, including when the depositor recovers a missed callback.
