#!/usr/bin/env bash
# Offline: real solc and ABI; every RPC call and both explorers are replaced by fixtures.
set -euo pipefail
ROOT=$(realpath "$(dirname "$0")/..")
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
export WORK RAYON_NUM_THREADS=1 TOKIO_WORKER_THREADS=1
export ENV_FILE=/dev/null RPC_URL=mock://offline ETHERSCAN_API_KEY=fixture NO_BUILD=0 SKIP_VERIFY=0
export POOL=0x1111111111111111111111111111111111111111
export HASH=0x$(printf 'a%.0s' {1..64}) DEPLOY_TX=0x$(printf 'b%.0s' {1..64}) GENESIS_TX_BLOCK=0x$(printf 'c%.0s' {1..64})
while IFS='=' read -r name value; do
  [[ $name == JETFI_* ]] && export "$name=$value"
done < "$ROOT/.env.example"
export JETFI_FEE_RECIPIENT=0x2222222222222222222222222222222222222222
forge build --root "$ROOT" --offline --no-cache --out "$WORK/out" --cache-path "$WORK/cache" --quiet "$ROOT/contracts/JetFiPool.sol"
mkdir "$WORK/script"
ln -s "$ROOT/contracts" "$WORK/contracts"
ln -s "$ROOT/script/check-deployment.sh" "$WORK/script/check-deployment.sh"
# The synthetic approved list lives only in the fixture directory; the real Deploy stays blocked.
python3 -I - "$ROOT" <<'PY'
import json, os, re, sys
from pathlib import Path
root, work = Path(sys.argv[1]), Path(os.environ['WORK'])
source = (root/'script/Deploy.s.sol').read_text()
fragment = re.search(r'function _approved\(\).*?\}\);', source, re.S)[0]
(work/'script/Deploy.s.sol').write_text(fragment.replace('0x'+'0'*40, os.environ['JETFI_FEE_RECIPIENT']))
art = json.loads((work/'out/JetFiPool.sol/JetFiPool.json').read_text())
selectors = art['methodIdentifiers']
values = [int(os.environ['JETFI_'+name], 0) for name in ('TOKEN','FEE_RECIPIENT','MIN_DEPOSIT','MIN_REF_DEPOSIT',
    'EPOCH1','EPOCH2','RANK_VOLUME','PASS_PILOT','PASS_CAPTAIN','PASS_COMMANDER')]
args = ''.join(f'{v:064x}' for v in values)
runtime = art['deployedBytecode']
code = bytearray.fromhex(runtime['object'][2:])
for value, (_, refs) in zip(values, sorted(runtime['immutableReferences'].items(), key=lambda kv:int(kv[0]))):
    for loc in refs:
        i = loc['start']
        code[i:i+32] = value.to_bytes(32, 'big')
(work/'runtime').write_text('0x'+code.hex())
(work/'input').write_text(art['bytecode']['object']+args)
(work/'args').write_text(args)
(work/'compiler').write_text(art['metadata']['compiler']['version'])
sol = (root/'contracts/JetFiPool.sol').read_text()
getters = dict(zip(re.findall(r'public immutable (\w+);',sol), values))
for key, n, unit in re.findall(r'public constant (\w+) = ([\d_]+)\s*(\w*);',sol):
    getters[key] = int(n)*{'':1, 'days':86400, 'hours':3600}[unit]
getters.update(pendingFees=2, pendingReferrals=3, freeBalance=5, lifetimeDeposits=0,
               totalActivePrincipal=0, epoch=0, cachedDailyRateBps=250, lastCheckpoint=1)
responses = {selectors[k+'()']:v for k,v in getters.items()}
for i in range(3):
    responses[selectors['capBps(uint8)']+f'{i:064x}'] = (15000,12000,9000)[i]
    responses[selectors['passPrice(uint8)']+f'{i+1:064x}'] = values[7+i]
responses['313ce567'] = 18
responses['70a08231'+os.environ['POOL'][2:].zfill(64)] = 10
for selector,value in responses.items():
    (work/('0x'+selector)).write_text(f'0x{value:064x}')
(work/'0x95d89b41').write_text('0x'+f'{32:064x}{4:064x}'+b'USDT'.hex().ljust(64,'0'))
PY

forge() {
  [[ $1 == build ]] || return 1
  while [[ $1 != --out ]]; do shift; done
  ln -s "$WORK/out" "$2"
}
cast() {
  case $1 in
    abi-encode|to-check-sum-address|calldata|abi-decode) command cast "$@"; return;;
    chain-id) printf '56\n'; return;;
    rpc) shift 3;;
    *) return 1;;
  esac
  local hash=$HASH status=0x1 pool=$POOL data input code
  if [[ $1 == eth_call || $1 == eth_getCode ]]; then
    [[ $3 == "{\"blockHash\":\"$HASH\",\"requireCanonical\":true}" ]] || return 1
  fi
  case $1 in
    eth_getBlockByNumber)
      case $2 in
        latest) printf '{"number":"0x20","hash":"%s"}\n' "$HASH";;
        0x10) printf '{"number":"0x10","hash":"%s"}\n' "$GENESIS_TX_BLOCK";;
        0x20) [[ $CASE != reorg ]] || hash=$GENESIS_TX_BLOCK
          printf '{"number":"0x20","hash":"%s"}\n' "$hash";;
        *) return 1;;
      esac;;
    eth_getCode)
      if [[ ${2,,} == "$POOL" ]]; then
        code=$(<"$WORK/runtime")
        [[ $CASE != metadata ]] || code=${code:0:-12}ff${code: -10}
      elif [[ ${2,,} == "$JETFI_FEE_RECIPIENT" ]]; then code=0x; else return 1; fi
      printf '"%s"\n' "$code";;
    eth_call)
      data=${2##*\"data\":\"}; data=${data%%\"*}
      [[ -f $WORK/$data && $CASE != unsupported ]] || return 1
      printf '"%s"\n' "$(<"$WORK/$data")";;
    eth_getTransactionByHash)
      input=$(<"$WORK/input")
      [[ $CASE != creation ]] || input=0x00${input:4}
      printf '{"hash":"%s","input":"%s","to":null,"blockNumber":"0x10","blockHash":"%s"}\n' "$2" "$input" "$GENESIS_TX_BLOCK";;
    eth_getTransactionReceipt)
      [[ $CASE != reverted ]] || status=0x0
      [[ $CASE != wrong_pool ]] || pool=$JETFI_FEE_RECIPIENT
      printf '{"transactionHash":"%s","status":"%s","contractAddress":"%s","blockNumber":"0x10","blockHash":"%s"}\n' "$2" "$status" "$pool" "$GENESIS_TX_BLOCK";;
    *) return 1;;
  esac
}
curl() {
  if [[ $* == *sourcify.dev* ]]; then
    if [[ $CASE == partial ]]; then printf '{"match":"match"}'; else printf '{"match":"exact_match"}'; fi
  elif [[ $CASE == api ]]; then printf '{"status":"0","result":"rate limited"}'
  else
    printf '{"status":"1","result":[{"ContractName":"JetFiPool","SourceCode":"fixture","CompilerVersion":"v%s","OptimizationUsed":"1","Runs":"200","ConstructorArguments":"%s"}]}' "$(<"$WORK/compiler")" "$(<"$WORK/args")"
  fi
}
export -f cast forge curl
check() {
  local scenario=$1 expected=$2 message=$3 result=0 script=$WORK/script/check-deployment.sh
  shift 3
  if [[ $scenario == blocked ]]; then script=$ROOT/script/check-deployment.sh; fi
  CASE=$scenario bash "$script" "$@" "$POOL" >"$WORK/log" 2>&1 || result=$?
  if [[ $result != "$expected" ]] || ! grep -Fq "$message" "$WORK/log" ||
      { [[ $scenario != exact ]] && grep -q '^RESULT: PASS' "$WORK/log"; }; then
    printf 'Failed scenario: %s (exit %s)\n' "$scenario" "$result" >&2
    printf '%s\n' "$(<"$WORK/log")" >&2
    exit 1
  fi
  if [[ $scenario == exact ]]; then grep -Fq "snapshot block 32 hash $HASH" "$WORK/log"; fi
  printf 'ok: %s\n' "$scenario"
}
check blocked 1 'feeRecipient not approved'
JETFI_PASS_CAPTAIN=151000000000000000000 check drift 1 'unapproved captainPrice'
JETFI_CHAIN_ID=97 check testnet 1 'release requires BSC'
DEPLOY_TX= check missing_tx 1 'DEPLOY_TX required'
ETHERSCAN_API_KEY= check missing_key 1 'ETHERSCAN_API_KEY required'
SKIP_VERIFY=1 check skip 1 'SKIP_VERIFY forbidden'
NO_BUILD=1 check stale 1 'NO_BUILD forbidden'
check exact 0 'RESULT: PASS'
check unsupported 1 'pinned eth_call failed'
check metadata 1 'runtime mismatch'
check creation 1 'creation input mismatch'
check reverted 1 'invalid creation receipt'
check wrong_pool 1 'invalid creation receipt'
check partial 1 'WARN 1'
check api 1 'WARN 1'
check reorg 1 'snapshot block 32 changed'
SKIP_VERIFY=1 NO_BUILD=1 check rehearsal 0 'RESULT: DIAGNOSTIC ONLY' --diagnostic
