#!/usr/bin/env bash
# Read-only. Default mode is a mainnet release check: no skips and no partial matches.
# --diagnostic for testnet/fork: allows SKIP_VERIFY and NO_BUILD, never prints a release PASS.
set -euo pipefail
ROOT=$(realpath "$(dirname "$0")/..")
MODE=release
if [[ ${1:-} == --diagnostic ]]; then MODE=diagnostic; shift; fi
[[ $# == 1 ]] || { echo 'usage: check-deployment.sh [--diagnostic] <pool-address>' >&2; exit 2; }
POOL_IN=$1
ENV_FILE="${ENV_FILE:-$ROOT/.env}"
if [ -f "$ENV_FILE" ]; then
  while IFS='=' read -r k v; do
    [[ "$k" =~ ^(JETFI_[A-Z0-9_]+|RPC_URL|ETHERSCAN_API_KEY|DEPLOY_TX|SKIP_VERIFY|NO_BUILD)$ ]] || continue
    v="${v%$'\r'}"; v="${v%\"}"; v="${v#\"}"
    [ -n "${!k:-}" ] || export "$k=$v"
  done < <(grep -E '^[A-Z_][A-Z0-9_]*=' "$ENV_FILE")
fi
export PATH="$PATH:$HOME/.foundry/bin"
die() { printf 'FAIL: %s\nRESULT: FAIL\n' "$*" >&2; exit 1; }
for bin in cast forge jq curl python3; do command -v "$bin" >/dev/null || die "missing tool: $bin"; done
: "${RPC_URL:?RPC_URL is required (env or $ENV_FILE)}"
EXPECT_CHAIN=${JETFI_CHAIN_ID:?JETFI_CHAIN_ID is required}
EXPECT_DECIMALS=${JETFI_TOKEN_DECIMALS:?JETFI_TOKEN_DECIMALS is required}
BSC_USDT=0x55d398326f99059ff775485246999027b3197955
SRC="$ROOT/contracts/JetFiPool.sol"
ART="$ROOT/out/JetFiPool.sol/JetFiPool.json"
if [[ $MODE == release ]]; then
  [[ $EXPECT_CHAIN == 56 && $EXPECT_DECIMALS == 18 ]] || die 'release requires BSC 56 and 18 decimals'
  [[ ${NO_BUILD:-0} == 0 ]] || die 'NO_BUILD forbidden for release'
  [[ ${SKIP_VERIFY:-0} == 0 ]] || die 'SKIP_VERIFY forbidden for release'
  [[ -n ${ETHERSCAN_API_KEY:-} ]] || die 'ETHERSCAN_API_KEY required for release'
fi
[[ ${DEPLOY_TX:-} =~ ^0x[[:xdigit:]]{64}$ ]] || die 'DEPLOY_TX required (32 bytes)'

lc() { tr '[:upper:]' '[:lower:]'; }
POOL=$(cast to-check-sum-address "$POOL_IN")
pool_lc=$(echo "$POOL" | lc)

# ---------- result table ----------
ROWS=(); NPASS=0; NFAIL=0; NWARN=0; NSKIP=0
row() { # status, check, actual, expected
  ROWS+=("$1|$2|$3|$4")
  case "$1" in PASS) NPASS=$((NPASS + 1));; FAIL) NFAIL=$((NFAIL + 1));; WARN) NWARN=$((NWARN + 1));; SKIP) NSKIP=$((NSKIP + 1));; esac
}
cmp() { # check, actual, expected
  if [ "$2" = "$3" ]; then row PASS "$1" "$2" "$3"; else row FAIL "$1" "$2" "$3"; fi
}
print_table() {
  printf '\nJetFiPool %s on chain %s (%s)\nsnapshot block %s hash %s\n\n' "$POOL" "$CHAIN" "$MODE" "$BLOCK" "$BLOCK_HASH"
  {
    echo "STATUS|CHECK|ACTUAL|EXPECTED"
    printf '%s\n' "${ROWS[@]}"
  } | awk -F'|' '{ printf "%-5s  %-58s  %-44s  %s\n", $1, substr($2,1,58), $3, substr($4,1,66) }'
  printf '\nPASS %d  FAIL %d  WARN %d  SKIP %d\n' "$NPASS" "$NFAIL" "$NWARN" "$NSKIP"
  if (( NFAIL || NWARN )) || [[ $MODE == release && $NSKIP != 0 ]]; then echo "RESULT: FAIL"; exit 1; fi
  if [[ $MODE == diagnostic ]]; then echo "RESULT: DIAGNOSTIC ONLY (NOT RELEASE)"; else echo "RESULT: PASS"; fi
}
num() { awk '{print $1}'; } # cast prints "250000000000000000000000 [2.5e23]"

# EIP-1898: read only the pinned block hash, even if the chain reorgs between two requests.
rpc() { cast rpc --rpc-url "$RPC_URL" "$@"; }
header() {
  rpc eth_getBlockByNumber "$1" false | jq -er '
    select((.number | test("^0x[0-9a-fA-F]+$")) and (.hash | test("^0x[0-9a-fA-F]{64}$"))) |
    [.number, (.hash | ascii_downcase)] | @tsv'
}
code() { rpc eth_getCode "$1" "$BLOCK_ID" | jq -er 'select(test("^0x([0-9a-fA-F]{2})*$")) | ascii_downcase'; }
read_call() {
  local addr=$1 sig=$2 data result
  shift 2
  data=$(cast calldata "$sig" "$@") || return 1
  result=$(rpc eth_call "{\"to\":\"$addr\",\"data\":\"$data\"}" "$BLOCK_ID" | jq -er 'select(test("^0x[0-9a-fA-F]+$"))') || die "pinned eth_call failed: $sig at $BLOCK_HASH"
  cast abi-decode "$sig" "$result" | num
}
call() { read_call "$POOL" "$@"; }

# ---------- expected immutables (source declaration order -> env) ----------
declare -A ENVOF=(
  [token]=JETFI_TOKEN [feeRecipient]=JETFI_FEE_RECIPIENT [minDeposit]=JETFI_MIN_DEPOSIT
  [minRefDeposit]=JETFI_MIN_REF_DEPOSIT [epoch1Threshold]=JETFI_EPOCH1 [epoch2Threshold]=JETFI_EPOCH2
  [rankVolume]=JETFI_RANK_VOLUME [pilotPrice]=JETFI_PASS_PILOT [captainPrice]=JETFI_PASS_CAPTAIN
  [commanderPrice]=JETFI_PASS_COMMANDER
)
mapfile -t IMMUTABLES < <(grep -E '^\s+[A-Za-z0-9_]+ public immutable [A-Za-z0-9_]+;' "$SRC" | sed -E 's/.* public immutable ([A-Za-z0-9_]+);/\1/')
[[ ${#IMMUTABLES[@]} == 10 ]] || die 'expected ten immutables'
VALUES=()
for name in "${IMMUTABLES[@]}"; do
  var=${ENVOF[$name]:-}
  [[ -n $var && -n ${!var:-} ]] || die "missing constructor value for $name"
  VALUES+=("${!var}")
  if [[ $name == token || $name == feeRecipient ]]; then
    [[ ${!var} =~ ^0x[[:xdigit:]]{40}$ && ! ${!var} =~ ^0x0+$ ]] || die "invalid $var"
  else
    [[ ${!var} =~ ^[1-9][0-9]*$ ]] || die "invalid $var"
  fi
done
if [[ $MODE == release ]]; then
  # Read only literals from _approved, without eval. An unknown format is a failure.
  python3 -I - "$ROOT/script/Deploy.s.sol" "${IMMUTABLES[@]}" "${VALUES[@]}" <<'PY_APPROVED'
import re, sys
from pathlib import Path
source = Path(sys.argv[1]).read_text()
body = source.split('function _approved()', 1)[1].split('return Params({', 1)[1].split('});', 1)[0]
fields = [field.strip().split(': ') for field in body.strip().rstrip(',').split(',')]
if [name for name, value in fields] != sys.argv[2:12]:
    sys.exit('FAIL: unexpected approval list layout')
for (name, value), actual in zip(fields, sys.argv[12:]):
    if name in ('token', 'feeRecipient'):
        if not re.fullmatch('0x[0-9a-fA-F]{40}', value) or int(value, 16) == 0:
            sys.exit(f'FAIL: {name} not approved')
        expected = value.lower()
    else:
        if not re.fullmatch('[0-9_]+e18', value):
            sys.exit(f'FAIL: invalid approval for {name}')
        expected = str(int(value[:-3]) * 10**18)
    if actual.lower() != expected:
        sys.exit(f'FAIL: unapproved {name}')
PY_APPROVED
fi

CHAIN=$(cast chain-id --rpc-url "$RPC_URL")
[[ $CHAIN == "$EXPECT_CHAIN" ]] || die "chain id $CHAIN != $EXPECT_CHAIN"
cmp "chain id" "$CHAIN" "$EXPECT_CHAIN"
if [[ $CHAIN == 56 ]]; then
  [[ ${JETFI_TOKEN,,} == "$BSC_USDT" && $EXPECT_DECIMALS == 18 ]] || die 'BSC-USD with 18 decimals required'
fi
SNAPSHOT=$(header latest) || die 'cannot pin snapshot'
read -r BLOCK_HEX BLOCK_HASH <<<"$SNAPSHOT"
BLOCK=$((BLOCK_HEX))
BLOCK_ID="{\"blockHash\":\"$BLOCK_HASH\",\"requireCanonical\":true}"
CODE=$(code "$POOL") || die 'cannot read pinned pool code'
[[ $CODE != 0x ]] || die "no code at $POOL"
row PASS "pool has code" "$(( (${#CODE} - 2) / 2 )) bytes" "deployed contract"
DEC=$(read_call "$JETFI_TOKEN" 'decimals()(uint8)')
cmp "token decimals" "$DEC" "$EXPECT_DECIMALS"
SYM=$(read_call "$JETFI_TOKEN" 'symbol()(string)' | tr -d '"')
row INFO "token symbol" "$SYM" "-"

# ---------- immutables via getters ----------
for name in "${IMMUTABLES[@]}"; do
  var="${ENVOF[$name]}"
  if [ "$name" = token ] || [ "$name" = feeRecipient ]; then
    got=$(call "$name()(address)" | lc); want=$(echo "${!var}" | lc)
  else
    got=$(call "$name()(uint256)"); want="${!var}"
  fi
  cmp "immutable $name = $var" "$got" "$want"
done
for t in 1 2 3; do
  case $t in 1) var=JETFI_PASS_PILOT;; 2) var=JETFI_PASS_CAPTAIN;; 3) var=JETFI_PASS_COMMANDER;; esac
  cmp "passPrice($t)" "$(call "passPrice(uint8)(uint256)" $t)" "${!var}"
done
FEE_CODE=$(code "$JETFI_FEE_RECIPIENT")
if [ "${#FEE_CODE}" -gt 2 ]; then row INFO "feeRecipient type" "contract (Safe?)" "-"; else row INFO "feeRecipient type" "EOA" "-"; fi

# ---------- constants (parsed from the source) ----------
to_int() { # "10_000" | "1 days" | "12 hours"
  local v="${1//_/}" n unit
  read -r n unit <<<"$v"
  case "$unit" in
    "") echo "$n";; seconds) echo "$n";; minutes) echo $((n * 60));; hours) echo $((n * 3600));;
    days) echo $((n * 86400));; weeks) echo $((n * 604800));; *) echo "?";;
  esac
}
while IFS='|' read -r typ name val; do
  want=$(to_int "$val")
  cmp "constant $name" "$(call "$name()($typ)")" "$want"
done < <(grep -E '^\s+uint(8|256) public constant [A-Z0-9_]+ = [^;]+;' "$SRC" \
  | sed -E 's/^\s+(uint8|uint256) public constant ([A-Z0-9_]+) = ([^;]+);.*/\1|\2|\3/')
# capBps returns named constants (EPOCHn_CAP_BPS) or plain literals; resolve names from the source.
const_val() { grep -E "^\s+uint(8|256) public constant $1 = " "$SRC" | sed -E 's/.* = ([^;]+);.*/\1/' | head -1; }
mapfile -t CAPS < <(sed -n '/function capBps/,/^    }/p' "$SRC" | grep -oE 'return [A-Z0-9_]+' | awk '{print $2}' | while read -r v; do
  if [[ "$v" =~ ^[0-9_]+$ ]]; then to_int "$v"; else to_int "$(const_val "$v")"; fi
done)
for e in 0 1 2; do cmp "capBps($e)" "$(call "capBps(uint8)(uint256)" $e)" "${CAPS[$e]:-?}"; done

# ---------- exact runtime and creation transaction ----------
if [[ ${NO_BUILD:-0} != 1 ]]; then
  BUILD=$(mktemp -d)
  trap 'rm -rf "$BUILD"' EXIT
  forge build --root "$ROOT" --offline --no-cache --out "$BUILD/out" --cache-path "$BUILD/cache" --quiet "$SRC"
  ART="$BUILD/out/JetFiPool.sol/JetFiPool.json"
fi
SOLC=$(jq -er '.metadata | select(.settings.evmVersion == "cancun" and .settings.viaIR == true
  and .settings.optimizer.enabled == true and .settings.optimizer.runs == 200)
  | .compiler.version | select(startswith("0.8.39+"))' "$ART") || die 'unexpected compiler settings'
row INFO "local build settings" "solc $SOLC, cancun, via_ir, runs 200" "-"
ARGS=$(cast abi-encode "constructor(address,address,uint256,uint256,uint256,uint256,uint256,uint256,uint256,uint256)" \
  "${VALUES[@]}")
# Immutables are declared in constructor-argument order. Substitute every reference
# into the local runtime; nothing is masked or stripped (CBOR included).
python3 -I - "$ART" "$ARGS" "$CODE" <<'PY_RUNTIME' || die 'runtime mismatch (including metadata and immutables)'
import json, sys
from pathlib import Path
runtime = json.loads(Path(sys.argv[1]).read_text())['deployedBytecode']
expected = bytearray.fromhex(runtime['object'].removeprefix('0x'))
refs = runtime['immutableReferences']
args = bytes.fromhex(sys.argv[2][2:])
if len(args) != 320 or len(refs) != 10 or not all(refs.values()):
    sys.exit('incomplete immutable references')
for i, key in enumerate(sorted(refs, key=int)):
    for loc in refs[key]:
        start = loc['start']
        if start < 0 or loc['length'] != 32 or expected[start:start+32] != bytes(32):
            sys.exit('invalid immutable reference')
        expected[start:start+32] = args[i*32:(i+1)*32]
sys.exit(expected != bytes.fromhex(sys.argv[3][2:]))
PY_RUNTIME
row PASS "runtime incl. metadata and every immutable" "exact" "local build + args"

TX=$(rpc eth_getTransactionByHash "$DEPLOY_TX")
RCPT=$(rpc eth_getTransactionReceipt "$DEPLOY_TX")
INPUT=$(jq -er --arg hash "${DEPLOY_TX,,}" 'select(has("to") and .to == null and (.hash | ascii_downcase) == $hash)
  | .input | ascii_downcase' <<<"$TX") || die 'expected direct creation transaction'
CREATION=$(jq -er '.bytecode.object | select(test("^0x([0-9a-fA-F]{2})+$")) | ascii_downcase' "$ART")
[[ $INPUT == "$CREATION${ARGS#0x}" ]] || die 'creation input mismatch (local creation code + args)'
jq -e --arg hash "${DEPLOY_TX,,}" --arg pool "$pool_lc" --argjson tx "$TX" '
  .status == "0x1" and (.transactionHash | ascii_downcase) == $hash and (.contractAddress | ascii_downcase) == $pool
  and .blockNumber == $tx.blockNumber and .blockHash == $tx.blockHash
  and (.blockNumber | test("^0x[0-9a-fA-F]+$")) and (.blockHash | test("^0x[0-9a-fA-F]{64}$"))
' <<<"$RCPT" >/dev/null || die 'invalid creation receipt or wrong pool'
DEPLOY_HEX=$(jq -r '.blockNumber' <<<"$RCPT")
DEPLOY_HASH=$(jq -r '.blockHash | ascii_downcase' <<<"$RCPT")
DEPLOY_BLOCK=$((DEPLOY_HEX))
(( DEPLOY_BLOCK > 0 && DEPLOY_BLOCK <= BLOCK )) || die 'creation outside snapshot'
CANONICAL=$(header "$DEPLOY_HEX") || die 'missing creation block'
[[ $CANONICAL == "$DEPLOY_HEX"$'\t'"$DEPLOY_HASH" ]] || die 'creation block changed'
row PASS "DEPLOY_TX created pool, exact creation input" "${DEPLOY_TX,,}" "local build + args"
row INFO "deploy block (DEPLOY_BLOCK / NEXT_PUBLIC_POOL_DEPLOY_BLOCK)" "$DEPLOY_BLOCK" "-"

# ---------- state sanity ----------
BAL=$(read_call "$JETFI_TOKEN" "balanceOf(address)(uint256)" "$POOL")
PF=$(call "pendingFees()(uint256)"); PR=$(call "pendingReferrals()(uint256)")
FREE=$(call "freeBalance()(uint256)")
reserved=$(python3 -c "print($PF + $PR)" 2>/dev/null || echo "$PF+$PR")
if python3 -c "import sys; sys.exit(0 if $BAL >= $PF + $PR else 1)" 2>/dev/null; then
  row PASS "reserves backed: balance >= pendingFees + pendingReferrals" "$BAL" ">= $reserved"
else
  row FAIL "reserves backed: balance >= pendingFees + pendingReferrals" "$BAL" ">= $reserved"
fi
cmp "freeBalance = balance - reserves" "$FREE" "$(python3 -c "print(max(0, $BAL - $PF - $PR))")"
LD=$(call "lifetimeDeposits()(uint256)"); EP=$(call "epoch()(uint8)")
want_ep=$(python3 -c "print(2 if $LD >= $JETFI_EPOCH2 else 1 if $LD >= $JETFI_EPOCH1 else 0)")
cmp "epoch matches lifetimeDeposits" "$EP" "$want_ep"
RATE=$(call "cachedDailyRateBps()(uint256)")
BASE=$(call "BASE_DAILY_RATE_BPS()(uint256)"); MINR=$(call "MIN_DAILY_RATE_BPS()(uint256)")
if [ "$RATE" -ge "$MINR" ] && [ "$RATE" -le "$BASE" ]; then row PASS "cachedDailyRateBps in [MIN, BASE]" "$RATE" "[$MINR, $BASE]"; else row FAIL "cachedDailyRateBps in [MIN, BASE]" "$RATE" "[$MINR, $BASE]"; fi
LC=$(call "lastCheckpoint()(uint64)")
[ "$LC" -gt 0 ] && row PASS "lastCheckpoint set" "$LC" "> 0" || row FAIL "lastCheckpoint set" "$LC" "> 0"
ACTIVE=$(call "totalActivePrincipal()(uint256)")
row INFO "pool state" "balance $BAL, lifetimeDeposits $LD, totalActivePrincipal $ACTIVE" "-"

# ---------- explorers ----------
if [ "${SKIP_VERIFY:-0}" = 1 ]; then
  row SKIP "Sourcify verification" "SKIP_VERIFY=1" "-"
  row SKIP "BscScan verification" "SKIP_VERIFY=1" "-"
else
  SF=$(curl -fsS -m 20 "https://sourcify.dev/server/v2/contract/$CHAIN/$POOL?fields=deployment" || echo '{}')
  m=$(echo "$SF" | jq -r '.match // "none"' 2>/dev/null || echo "none")
  case "$m" in
    exact_match) row PASS "Sourcify verification" "exact_match" "exact_match";;
    match) row WARN "Sourcify verification" "match (partial: metadata differs)" "exact_match";;
    *) row FAIL "Sourcify verification" "not verified" "exact_match (script/verify.sh)";;
  esac
  sblock=$(echo "$SF" | jq -r '.deployment.blockNumber // empty' 2>/dev/null || true)
  [ -n "$sblock" ] && row INFO "deploy block (Sourcify)" "$sblock, tx $(echo "$SF" | jq -r '.deployment.transactionHash')" "-"
  if [ -z "${ETHERSCAN_API_KEY:-}" ]; then
    row SKIP "BscScan verification" "no ETHERSCAN_API_KEY" "check https://bscscan.com/address/$POOL#code"
  else
    ES=$(curl -fsS -m 30 "https://api.etherscan.io/v2/api?chainid=$CHAIN&module=contract&action=getsourcecode&address=$POOL&apikey=$ETHERSCAN_API_KEY" || echo '{}')
    if [ "$(echo "$ES" | jq -r '.status // "0"')" = 1 ]; then
      R=$(echo "$ES" | jq -c '.result[0]')
      if [ -n "$(echo "$R" | jq -r '.SourceCode // empty')" ]; then
        row PASS "BscScan verification" "$(echo "$R" | jq -r '.ContractName') $(echo "$R" | jq -r '.CompilerVersion')" "JetFiPool v$SOLC"
        cmp "BscScan contract name" "$(echo "$R" | jq -r '.ContractName')" "JetFiPool"
        cmp "BscScan compiler" "$(jq -r '.CompilerVersion' <<<"$R")" "v$SOLC"
        cmp "BscScan optimizer runs" "$(echo "$R" | jq -r '.OptimizationUsed')/$(echo "$R" | jq -r '.Runs')" "1/200"
        cmp "BscScan constructor args = JETFI_*" "$(echo "$R" | jq -r '.ConstructorArguments' | lc)" "$(echo "${ARGS#0x}" | lc)"
      else
        row FAIL "BscScan verification" "not verified (or still in queue)" "verified (script/verify.sh)"
      fi
    else
      # Etherscan API V2 reads on BSC mainnet need a paid plan; verification itself does not.
      row WARN "BscScan verification" "API: $(echo "$ES" | jq -r '.result // .message' | head -c 90)" "check https://bscscan.com/address/$POOL#code"
    fi
  fi
fi

FINAL=$(header "$BLOCK_HEX") || die "snapshot block $BLOCK unavailable"
[[ $FINAL == "$SNAPSHOT" ]] || die "snapshot block $BLOCK changed: $BLOCK_HASH -> $FINAL"
print_table
