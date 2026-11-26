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

## Build and test

Use Forge 1.10.0, Node.js 22.18 or newer, and Python with NumPy for model training and parity tests. Set the temporary directory in the checkout before installing tools. The compiler binary stays in the checkout's ignored `.tmp` directory.

```sh
mkdir -p .tmp
export TMPDIR="$PWD/.tmp"
curl -fL 'https://raw.githubusercontent.com/ethereum/solc-bin/gh-pages/linux-amd64/solc-linux-amd64-v0.8.28+commit.7893614a' \
  -o "$TMPDIR/solc-0.8.28"
printf '%s  %s\n' '9a0fb7e0db2c0641dbae1c5cc645dc686820c83af516226abb1c0a2f76636f25' \
  "$TMPDIR/solc-0.8.28" | sha256sum -c -
chmod +x "$TMPDIR/solc-0.8.28"
forge install Reactive-Network/reactive-lib@v0.1.1 --no-git
forge build --offline
forge test --offline --color never -vv
npm ci --cache "$TMPDIR/npm-cache"
python3 -m venv "$TMPDIR/venv"
. "$TMPDIR/venv/bin/activate"
python3 -m pip install --cache-dir "$TMPDIR/pip-cache" -r model/requirements.txt
npm run typecheck
npm test
```

The installed Reactive dependency is tag `v0.1.1`, commit `8e54666dc49773c1bf09116abd11909e243b5779`. Forge tests cover real Solidity logs with the official ABI and in-memory billing and delivery mocks. The test named `testHappyPathV2AndGas` prints gas deltas around the two `react()` call sites and the two callback target calls. These measurements include external call overhead in the fixture. Testnet transaction receipts include additional transport and transaction overhead. The Node tests compare TypeScript and Python scores, decisions and feature explanations, and exercise the CLI, receipt measurement, MCP and reviewer dry run against a loopback RPC fixture.

### Model

The model is a NumPy-trained network with one 16-unit ReLU hidden layer and a sigmoid output. It uses normalized opcode frequencies, separate clipped counts of `SELFDESTRUCT`, `DELEGATECALL` and `CALL`, and membership in the selector vocabulary in `model/selectors.json`. The parser skips PUSH immediates when counting instructions and reports all observed PUSH4 candidates. The output is a preference for safe, presented in basis points on a 0–10000 scale. The minimum reentry score is 8000. To explain a prediction, the code zeros one feature at a time and reports the largest changes in score. A negative impact means the feature lowered the safe score.

The reviewer and read-only clients use the checked-in weights in `model/weights.json`. To regenerate them from the current vault build and the seeded synthetic generator:

```sh
forge build --offline
OPENBLAS_NUM_THREADS=1 python3 model/train.py
npm test
```

## Deploy to the testnets

Use only Base Sepolia (84532) and Lasna (5318007). The scripts read their chain IDs and the Base Sepolia callback proxy from `config/chains.json`. The Lasna subscription uses the service address bundled with reactive-lib. The chain config also records the supplied Lasna RPC, system address and test-token faucet addresses. Use the Base Sepolia faucet entry if you need lREACT. Deployment scripts reject a mismatched chain or missing service code.

Set environment variables in your shell using the names in `config/env.sample`. Use three distinct accounts:

| Account | Environment | Funding |
| --- | --- | --- |
| Deployer, depositor and RVM ID | `DEPLOYER_PRIVATE_KEY` | Base Sepolia ETH and Lasna lREACT |
| Vault upgrade admin | `UPGRADE_ADMIN_ADDRESS`, `UPGRADE_PRIVATE_KEY` | Base Sepolia ETH |
| Reviewer | `REVIEWER_ADDRESS`, `REVIEWER_PRIVATE_KEY` | Base Sepolia ETH for verdicts |

Use the same deployer key on both chains because `AbstractCallback` sets the expected RVM ID to the deposit manager's deployer. Dedicate that RVM ID to UpgradeWatch for the demo. The CLI and MCP need only the Base Sepolia RPC URL and the three public Base Sepolia addresses.

1. Set `BASE_SEPOLIA_RPC_URL` and `LASNA_RPC_URL`, then deploy Base Sepolia contracts. Save the returned proxy, registry and manager addresses as `VAULT_ADDRESS`, `VERDICT_REGISTRY_ADDRESS` and `DEPOSIT_MANAGER_ADDRESS`. Save the V2 and V3 addresses for the demo.

   ```sh
   forge script script/Deploy.s.sol:DeployBase --rpc-url base_sepolia --broadcast
   ```

2. Set `FIRST_WATCHED_BLOCK` to a Base Sepolia block after the vault deployment block, at or before any demonstration upgrade. Deploy the Lasna contract and set `REACTIVE_ADDRESS` to its returned address. Register both event subscriptions using the same deployer key before upgrading.

   ```sh
   forge script script/Deploy.s.sol:DeployReactive --rpc-url lasna --broadcast
   cast send "$REACTIVE_ADDRESS" 'registerSubscriptions()' \
     --rpc-url "$LASNA_RPC_URL" --private-key "$DEPLOYER_PRIVATE_KEY"
   ```

3. Fund the two callback participants. Set `BASE_CALLBACK_TOPUP_WEI` and `LASNA_TOPUP_WEI` to the amounts of their respective native test currencies, in wei. The inherited `coverDebt()` reads the vendor's reported debt and pays it from the contract's native balance. If a balance is insufficient, top it up before retrying. Confirm that debt is cleared on both sides before running the demo. Subscription billing and delivery recovery require verification on the public testnets.

   ```sh
   cast send "$DEPOSIT_MANAGER_ADDRESS" --value "$BASE_CALLBACK_TOPUP_WEI" \
     --rpc-url "$BASE_SEPOLIA_RPC_URL" --private-key "$DEPLOYER_PRIVATE_KEY"
   cast send "$REACTIVE_ADDRESS" --value "$LASNA_TOPUP_WEI" \
     --rpc-url "$LASNA_RPC_URL" --private-key "$DEPLOYER_PRIVATE_KEY"
   cast send "$DEPOSIT_MANAGER_ADDRESS" 'coverDebt()' \
     --rpc-url "$BASE_SEPOLIA_RPC_URL" --private-key "$DEPLOYER_PRIVATE_KEY"
   cast send "$REACTIVE_ADDRESS" 'coverDebt()' \
     --rpc-url "$LASNA_RPC_URL" --private-key "$DEPLOYER_PRIVATE_KEY"
   ```

4. Set `DEMO_CREDITS` to an integer between 1 and 1000. Seed the initial V1 vault position and start the reviewer in a separate terminal with the reviewer key and Base Sepolia settings. Use `--dry-run` for a single read and score with public settings alone.

   ```sh
   forge script script/Deploy.s.sol:SeedDemo --rpc-url base_sepolia --broadcast
   npm run review
   npm run review -- --dry-run
   ```

## Run the demo and capture evidence

1. Check the initial position with `bin/upgradewatch status`. To demonstrate that exit is independent of the reviewer, leave the reviewer stopped for the first upgrade until the exit arrives.
2. Set `NEXT_IMPLEMENTATION` to V2 and send the upgrade. Save the upgrade transaction hash. Observe the exit while the reviewer is stopped, then start the reviewer. The V2 verdict should lead to the reentry callback and restore the vault position.

   ```sh
   forge script script/Deploy.s.sol:UpgradeDemo --rpc-url base_sepolia --broadcast
   ```

3. After V2 reentry, set `NEXT_IMPLEMENTATION` to V3 and run the same command. The expected outcome is another exit and an unsafe verdict with the credits remaining in the manager. The V3 outflow function is specific to the test credits. The demo uses the upgrade signal and does not require invoking that function.
4. Run the read-only measurement command for each Base Sepolia upgrade hash. It correlates the vault, registry and destination events, and reports receipt gas and block timestamps. Supply `EXIT_REACT_TX_HASH` and, for V2, `REENTER_REACT_TX_HASH` if the corresponding Lasna receipts are readable through your Lasna RPC. The command checks those receipts for matching callback payloads. The Base Sepolia evidence can be collected with those hash variables unset. A missing stage is reported as `null`. Timestamp differences have second resolution.

   ```sh
   bin/upgradewatch measure "$UPGRADE_TX_HASH"
   ```

For submission, publish the repository, list the Base Sepolia and Lasna deployment addresses, and link the upgrade, Reactive reaction, destination callback and verdict transactions for both demonstrations. Record a video under three minutes covering the initial position, V2 exit and reentry, V3 exit and unsafe verdict, and the explanation from `upgradewatch status`. Live deployment, transaction links, network latency and the video still require a testnet run with the operator's keys.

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
- Training materials are synthetic snippets and byte-level variants of V1–V3. The holdout comes from the same generator, and its results measure fixture behavior. Scores are uncalibrated for arbitrary production bytecode. The pins are deliberately fixed to the two known demo builds. An optimistic score for unknown code leaves reentry blocked. A pessimistic score can keep even an approved build exited.
- Exit is best-effort. It calls the currently installed implementation's withdrawal and checks the resulting credit movement. An upgrade may move funds before any callback or make that withdrawal fail. Transaction order, reorgs, network outages, or unpaid debt can delay or prevent exit or reentry. The live redelivery behavior for missing or failed callbacks has yet to be verified. The reviewer follows the latest active upgrade and can skip rapidly superseded upgrades.
- A single reviewer key can withhold a verdict, score an approved build incorrectly, or spend its own transaction funds. The registry grants it verdict submission authority and the manager independently checks the live upgrade and pin. Credit positions and keys in the demo should be separate from production positions and keys.
