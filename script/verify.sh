#!/usr/bin/env bash
# Verify a deployed JetFiPool on Sourcify (no key) and BscScan (Etherscan API V2).
# Usage: script/verify.sh <pool-address> [chain-id=56]
#   VERIFIER=all (default) | sourcify | etherscan
#     all: Sourcify always; BscScan only when ETHERSCAN_API_KEY is set (otherwise skipped with a note).
#   DRY_RUN=1   print the commands only (the key is masked)
#   ENV_FILE    env file with the constructor args (default .env; already-exported vars are kept)
# Constructor args are the same JETFI_* values as script/Deploy.s.sol. Afterwards run
# script/check-deployment.sh <pool> to confirm both verifications and the immutables.
set -euo pipefail
cd "$(dirname "$0")/.."
POOL="${1:?usage: script/verify.sh <pool-address> [chain-id]}"
CHAIN="${2:-56}"
VERIFIER="${VERIFIER:-all}"
ENV_FILE="${ENV_FILE:-.env}"
if [ -f "$ENV_FILE" ]; then
  # Values exported by the caller win over the file.
  while IFS='=' read -r k v; do
    [[ "$k" =~ ^[A-Z_][A-Z0-9_]*$ ]] || continue
    v="${v%$'\r'}"; v="${v%\"}"; v="${v#\"}"
    [ -n "${!k:-}" ] || export "$k=$v"
  done < <(grep -E '^[A-Z_][A-Z0-9_]*=' "$ENV_FILE")
fi
for v in JETFI_TOKEN JETFI_FEE_RECIPIENT JETFI_MIN_DEPOSIT JETFI_MIN_REF_DEPOSIT JETFI_EPOCH1 JETFI_EPOCH2 JETFI_RANK_VOLUME JETFI_PASS_PILOT JETFI_PASS_CAPTAIN JETFI_PASS_COMMANDER; do
  [ -n "${!v:-}" ] || { echo "missing $v (env or $ENV_FILE)" >&2; exit 1; }
done
case "$VERIFIER" in all|sourcify|etherscan) ;; *) echo "VERIFIER must be all | sourcify | etherscan" >&2; exit 1;; esac
FORGE="${FORGE:-$(command -v forge || echo "$HOME/.foundry/bin/forge")}"
CAST="${CAST:-$(command -v cast || echo "$HOME/.foundry/bin/cast")}"
ARGS=$("$CAST" abi-encode "constructor(address,address,uint256,uint256,uint256,uint256,uint256,uint256,uint256,uint256)" \
  "$JETFI_TOKEN" "$JETFI_FEE_RECIPIENT" "$JETFI_MIN_DEPOSIT" "$JETFI_MIN_REF_DEPOSIT" "$JETFI_EPOCH1" "$JETFI_EPOCH2" \
  "$JETFI_RANK_VOLUME" "$JETFI_PASS_PILOT" "$JETFI_PASS_CAPTAIN" "$JETFI_PASS_COMMANDER")
BASE=("$FORGE" verify-contract "$POOL" contracts/JetFiPool.sol:JetFiPool --chain "$CHAIN" --constructor-args "$ARGS" --watch --retries 30 --delay 10)

run() { # name, extra args...
  local name="$1"; shift
  echo "== $name"
  if [ "${DRY_RUN:-0}" = 1 ]; then
    printf '%q ' "${BASE[@]}" "$@" | sed -E 's/(--etherscan-api-key )[^ ]+/\1<ETHERSCAN_API_KEY>/'; echo
    return 0
  fi
  "${BASE[@]}" "$@"
}

fail=0
if [ "$VERIFIER" != etherscan ]; then
  run "Sourcify" --verifier sourcify || fail=1
  echo "https://repo.sourcify.dev/$CHAIN/$POOL"
fi
if [ "$VERIFIER" != sourcify ]; then
  if [ -z "${ETHERSCAN_API_KEY:-}" ] && [ "${DRY_RUN:-0}" != 1 ]; then
    if [ "$VERIFIER" = etherscan ]; then echo "missing ETHERSCAN_API_KEY" >&2; exit 1; fi
    echo "== BscScan: SKIPPED (no ETHERSCAN_API_KEY). Set it and re-run with VERIFIER=etherscan."
  else
    run "BscScan (Etherscan API V2)" --verifier etherscan --etherscan-api-key "${ETHERSCAN_API_KEY:-<ETHERSCAN_API_KEY>}" || fail=1
    case "$CHAIN" in 56) echo "https://bscscan.com/address/$POOL#code";; 97) echo "https://testnet.bscscan.com/address/$POOL#code";; esac
  fi
fi
exit "$fail"
