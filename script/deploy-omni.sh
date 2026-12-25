#!/usr/bin/env bash
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."

fail() { echo "$*" >&2; exit 1; }

: "${BASE_SEPOLIA_RPC_URL:?Set BASE_SEPOLIA_RPC_URL}"
: "${LASNA_RPC_URL:?Set LASNA_RPC_URL}"
: "${DEPLOYER_PRIVATE_KEY:?Set DEPLOYER_PRIVATE_KEY}"
: "${UPGRADE_ADMIN_ADDRESS:?Set UPGRADE_ADMIN_ADDRESS}"
: "${REVIEWER_ADDRESS:?Set REVIEWER_ADDRESS}"

# Lasna accepted creations using 1,760,347 and 1,968,493 gas on 2026-11-29 (UTC).
# Leave headroom above both observations. The 900,000 cap applies to react execution.
reactive_creation_gas_limit=${REACTIVE_CREATION_GAS_LIMIT-2500000}
[[ "$reactive_creation_gas_limit" =~ ^[1-9][0-9]*$ ]] \
  || fail 'REACTIVE_CREATION_GAS_LIMIT must be a positive integer.'

for tool in forge cast jq; do
  command -v "$tool" >/dev/null || fail "$tool is required."
done

normalize_address() {
  [[ "$1" =~ ^0x[0-9a-fA-F]{40}$ && "$1" != 0x0000000000000000000000000000000000000000 ]] \
    || fail "$2 must be a nonzero address."
  printf '%s\n' "$1" | tr 'A-F' 'a-f'
}

deployer=$(cast wallet address --private-key "$DEPLOYER_PRIVATE_KEY")
deployer=$(normalize_address "$deployer" 'Deployer')
admin=$(normalize_address "$UPGRADE_ADMIN_ADDRESS" 'UPGRADE_ADMIN_ADDRESS')
reviewer=$(normalize_address "$REVIEWER_ADDRESS" 'REVIEWER_ADDRESS')
[[ "$deployer" != "$admin" && "$deployer" != "$reviewer" && "$admin" != "$reviewer" ]] \
  || fail 'Use distinct deployer, upgrade admin and reviewer accounts.'

base_wei=${BASE_CALLBACK_TOPUP_WEI:-10000000000000000}
lasna_wei=${LASNA_TOPUP_WEI:-100000000000000000}
requested_block=${FIRST_WATCHED_BLOCK:-}
[[ "$base_wei" =~ ^[1-9][0-9]*$ && "$lasna_wei" =~ ^[1-9][0-9]*$ ]] \
  || fail 'Set funding amounts to positive integers in wei.'
if [[ -n "$requested_block" && ! "$requested_block" =~ ^[1-9][0-9]*$ ]]; then
  fail 'FIRST_WATCHED_BLOCK must be a positive decimal Base Sepolia block number.'
fi

base_chain=$(jq -er '.destinations.baseSepolia.chainId' config/chains.json)
lasna_chain=$(jq -er '.reactive.chainId' config/chains.json)
callback_proxy=$(jq -er '.destinations.baseSepolia.callbackProxy' config/chains.json)
system=$(jq -er '.reactive.systemContract' config/chains.json)
[[ "$(cast chain-id --rpc-url "$BASE_SEPOLIA_RPC_URL")" == "$base_chain" ]] \
  || fail "BASE_SEPOLIA_RPC_URL must serve chain $base_chain."
[[ "$(cast chain-id --rpc-url "$LASNA_RPC_URL")" == "$lasna_chain" ]] \
  || fail "LASNA_RPC_URL must serve chain $lasna_chain."
[[ "$(cast code "$callback_proxy" --rpc-url "$BASE_SEPOLIA_RPC_URL")" =~ ^0x[0-9a-fA-F]+$ ]] \
  || fail "Base Sepolia callback proxy has no code at $callback_proxy."
[[ "$(cast code "$system" --rpc-url "$LASNA_RPC_URL")" =~ ^0x[0-9a-fA-F]+$ ]] \
  || fail "Lasna system contract has no code at $system."

mkdir -p deployments
manifest=deployments/lasna-omni.json
lock=deployments/.lasna-omni.lock
mkdir "$lock" || fail "Another deployment may be writing $manifest."
scratch=
cleanup() {
  if [[ -n "$scratch" ]]; then rm -f "$scratch"; fi
  rmdir "$lock"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

write_manifest() {
  scratch=$(mktemp deployments/.lasna-omni.XXXXXX)
  jq "$@" > "$scratch"
  mv "$scratch" "$manifest"
  scratch=
}

settings=$(jq -n \
  --argjson baseChain "$base_chain" --arg callbackProxy "$callback_proxy" \
  --argjson lasnaChain "$lasna_chain" --arg system "$system" \
  --arg deployer "$deployer" --arg admin "$admin" --arg reviewer "$reviewer" \
  --arg baseWei "$base_wei" --arg lasnaWei "$lasna_wei" \
  '{baseSepolia: {chainId: $baseChain, callbackProxy: $callbackProxy},
    lasna: {chainId: $lasnaChain, systemContract: $system},
    roles: {deployer: $deployer, upgradeAdmin: $admin, reviewer: $reviewer},
    fundingWei: {baseSepolia: $baseWei, lasna: $lasnaWei}}')
if [[ -e "$manifest" ]]; then
  jq -e --argjson expected "$settings" '.settings == $expected' "$manifest" >/dev/null \
    || fail "$manifest uses different deployment settings."
else
  write_manifest -n --argjson settings "$settings" '{settings: $settings, contracts: {}, transactions: {}}'
fi

receipt_succeeded() {
  jq -e '.status | tostring | . == "0x1" or . == "1"' >/dev/null <<< "$1"
}

create_contract() {
  local name=$1 contract=$2 rpc=$3
  shift 3
  if jq -e --arg name "$name" '.transactions[$name]' "$manifest" >/dev/null; then return; fi

  local output address tx receipt block
  local options=(--broadcast --json --rpc-url "$rpc" --private-key "$DEPLOYER_PRIVATE_KEY")
  if [[ "$name" == reactive ]]; then
    options+=(--legacy --gas-price 100gwei --gas-limit "$reactive_creation_gas_limit")
  fi
  output=$(forge create "$contract" "${options[@]}" --constructor-args "$@")
  address=$(jq -er '.deployedTo | select(test("^0x[0-9a-fA-F]{40}$"))' <<< "$output")
  tx=$(jq -er '.transactionHash | select(test("^0x[0-9a-fA-F]{64}$"))' <<< "$output")
  echo "$name $address $tx" >&2
  receipt=$(cast receipt "$tx" --rpc-url "$rpc" --json)
  receipt_succeeded "$receipt" || fail "$name creation failed in $tx."
  block=$(cast to-dec "$(jq -er '.blockNumber' <<< "$receipt")")

  write_manifest --arg name "$name" --arg address "$address" --arg tx "$tx" --argjson block "$block" \
    '.contracts[$name] = {address: $address, blockNumber: $block} | .transactions[$name] = $tx' "$manifest"
}

send_transaction() {
  local name=$1 rpc=$2 value=$3 recipient=$4 signature=$5
  shift 5
  local tx receipt
  local options=(--rpc-url "$rpc" --private-key "$DEPLOYER_PRIVATE_KEY" --value "$value")
  if [[ "$name" != fundCallback ]]; then
    options+=(--legacy --gas-price 100gwei)
  fi

  tx=$(jq -r --arg name "$name" '.transactions[$name] // empty' "$manifest")
  if [[ -z "$tx" ]]; then
    tx=$(cast send "${options[@]}" --async "$recipient" "$signature" "$@")
    [[ "$tx" =~ ^0x[0-9a-fA-F]{64}$ ]] || fail "Could not read the transaction hash for $name."
    echo "$name $tx" >&2
    write_manifest --arg name "$name" --arg tx "$tx" '.transactions[$name] = $tx' "$manifest"
  fi
  receipt=$(cast receipt "$tx" --rpc-url "$rpc" --confirmations 1 --json)
  if ! receipt_succeeded "$receipt"; then
    if jq -e '.status | tostring | . == "0x0" or . == "0"' >/dev/null <<< "$receipt"; then
      write_manifest --arg name "$name" --arg tx "$tx" \
        '.failedTransactions = ((.failedTransactions // []) + [{stage: $name, transactionHash: $tx}])
         | del(.transactions[$name])' "$manifest"
    fi
    fail "$name failed in $tx. Check the receipt before retrying."
  fi
}

contract_address() {
  jq -er --arg name "$1" '.contracts[$name].address' "$manifest"
}

create_contract credits src/Vault.sol:DemoCredits "$BASE_SEPOLIA_RPC_URL" "$deployer" 1000
credits=$(contract_address credits)
create_contract vaultV1 src/Vault.sol:VaultV1 "$BASE_SEPOLIA_RPC_URL" "$credits"
create_contract vaultV2 src/Vault.sol:VaultV2 "$BASE_SEPOLIA_RPC_URL" "$credits"
create_contract vaultV3 src/Vault.sol:VaultV3 "$BASE_SEPOLIA_RPC_URL" "$credits"
create_contract vault src/Vault.sol:VaultProxy "$BASE_SEPOLIA_RPC_URL" "$(contract_address vaultV1)" "$admin"
vault=$(contract_address vault)
create_contract verdictRegistry src/VerdictRegistry.sol:VerdictRegistry "$BASE_SEPOLIA_RPC_URL" "$vault" "$reviewer"
registry=$(contract_address verdictRegistry)

vault_block=$(jq -er '.contracts.vault.blockNumber' "$manifest")
saved_block=$(jq -r '.firstWatchedBlock // empty' "$manifest")
first_watched=${requested_block:-${saved_block:-$((vault_block + 1))}}
(( first_watched > vault_block )) || fail 'FIRST_WATCHED_BLOCK must be after the vault deployment block.'
[[ -z "$saved_block" || "$saved_block" == "$first_watched" ]] \
  || fail "$manifest already records a different FIRST_WATCHED_BLOCK."
write_manifest --argjson block "$first_watched" '.firstWatchedBlock = $block' "$manifest"

create_contract reactive src/UpgradeWatchReactive.sol:UpgradeWatchReactive "$LASNA_RPC_URL" \
  "$vault" "$registry" "$first_watched"
reactive=$(contract_address reactive)
create_contract depositManager src/DepositManager.sol:DepositManager "$BASE_SEPOLIA_RPC_URL" \
  "$vault" "$credits" "$registry" "$callback_proxy" "$reactive" "$deployer" "$(contract_address vaultV2)"
manager=$(contract_address depositManager)

send_transaction setDestination "$LASNA_RPC_URL" 0 "$reactive" 'setDestination(address)' "$manager"
send_transaction fundReactive "$LASNA_RPC_URL" "$lasna_wei" "$system" 'depositTo(address)' "$reactive"
send_transaction fundCallback "$BASE_SEPOLIA_RPC_URL" "$base_wei" "$callback_proxy" 'depositTo(address)' "$manager"

echo "Deployment records saved to $manifest."
