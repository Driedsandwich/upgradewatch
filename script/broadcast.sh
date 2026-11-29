#!/usr/bin/env bash
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."

case "${1:-}" in
  base) target=DeployBase; rpc=base_sepolia ;;
  lasna) target=DeployReactive; rpc=lasna ;;
  seed) target=SeedDemo; rpc=base_sepolia ;;
  upgrade) target=UpgradeDemo; rpc=base_sepolia ;;
  *) echo "Usage: $0 {base|lasna|seed|upgrade} [--skip-simulation]" >&2; exit 2 ;;
esac
shift
if (( $# > 1 )) || [[ $# == 1 && "$1" != --skip-simulation ]]; then
  echo "Expected only an optional --skip-simulation flag." >&2
  exit 2
fi

exec forge script "script/Deploy.s.sol:$target" --rpc-url "$rpc" --broadcast "$@"
