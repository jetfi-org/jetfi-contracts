#!/usr/bin/env bash
# Только собственный Anvil. Запуск из любого каталога без .env, без ключей и форка.
set -euo pipefail
ROOT=$(realpath "$(dirname "${BASH_SOURCE[0]}")/..")
[[ $# == 0 ]] || exit 2
# Не наследуем RPC, ключи, настройки Foundry и экспортированные функции из других тестов.
if [[ $0 == "${BASH_SOURCE[0]}" ]]; then
  exec env -i PATH="$HOME/.foundry/bin:$PATH" XDG_DATA_HOME="${XDG_DATA_HOME:-$HOME/.local/share}" \
    bash -c 'source "$0/test/rehearse-local.sh"' "$ROOT"
elif [[ $0 != "$ROOT" ]]; then
  return 2
fi

fail() { printf 'Ошибка репетиции: %s\n' "$*" >&2; exit 1; }
# Foundry может загружать dotenv самостоятельно, независимо от ENV_FILE проверяющего скрипта.
for dir in "$ROOT" "$(pwd -P)"; do
  while :; do
    [[ ! -e $dir/.env ]] || fail "найден .env в $dir; запуск отменён"
    [[ $dir != / ]] || break
    dir=$(dirname "$dir")
  done
done
umask 077
work=$(mktemp -d /tmp/jetfi-local.XXXXXXXX)
pid=
cleanup() {
  if [[ -n $pid ]]; then
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  fi
  rm -rf -- "$work"
  printf 'Cleanup: Anvil PID %s завершён, %s удалён\n' "${pid:-не запущен}" "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
export HOME="$work" TMPDIR="$work" ENV_FILE=/dev/null SKIP_VERIFY=1 NO_BUILD=0
export FOUNDRY_OFFLINE=true RAYON_NUM_THREADS=2 TOKIO_WORKER_THREADS=2
export JETFI_CHAIN_ID=97 JETFI_TOKEN_DECIMALS=18
printf 'JetFi local diagnostic | %s | SKIP_VERIFY=1 NO_BUILD=0\n' "$(date -u +%FT%TZ)"
for tool in anvil cast forge; do "$tool" --version | grep 'Version:'; done
# Прогоняем штатный сценарий тестнета на одноразовой локальной сети с тем же chain ID.
export FOUNDRY_BROADCAST="$work/broadcast" FOUNDRY_CACHE_PATH="$work/cache" FOUNDRY_OUT="$work/out"

# Даже при гонке за порт не обращаемся к RPC до подтверждения bind от своего Anvil.
port=$(python3 -I - <<'PY'
import random, socket
with socket.socket() as sock:
    for port in random.sample(range(40000, 61000), 100):
        try:
            sock.bind(('127.0.0.1', port))
        except OSError:
            continue
        print(port)
        break
    else:
        raise SystemExit('нет свободного порта')
PY
)
export RPC_URL="http://127.0.0.1:$port"
anvil --host 127.0.0.1 --port "$port" --no-cors --chain-id 97 --hardfork cancun \
  --accounts 2 --mnemonic-random 12 > >(grep --line-buffered -Fx "Listening on 127.0.0.1:$port" >"$work/ready") &
pid=$!
for ((i=0; i<100; i++)); do
  kill -0 "$pid" 2>/dev/null || fail 'Anvil остановился при запуске'
  [[ ! -s $work/ready ]] || break
  sleep 0.1
done
[[ -s $work/ready ]] || fail 'таймаут запуска Anvil'
[[ $(cast chain-id --rpc-url "$RPC_URL") == 97 ]] || fail 'не локальная сеть'
accounts=$(cast rpc --rpc-url "$RPC_URL" eth_accounts | jq -er '
  select(length == 2 and all(.[]; test("^0x[0-9a-fA-F]{40}$"))) | @tsv')
read -r sender _ <<<"$accounts"
export JETFI_FEE_RECIPIENT="$sender"
export JETFI_MIN_DEPOSIT=1000000000000000000 JETFI_MIN_REF_DEPOSIT=50000000000000000000
export JETFI_EPOCH1=250000000000000000000000 JETFI_EPOCH2=1000000000000000000000000
export JETFI_RANK_VOLUME=5000000000000000000000 JETFI_PASS_PILOT=25000000000000000000
export JETFI_PASS_CAPTAIN=150000000000000000000 JETFI_PASS_COMMANDER=1500000000000000000000
printf 'Local Anvil %s chain=97 | feeRecipient=%s\n' "$RPC_URL" "$JETFI_FEE_RECIPIENT"
# RPC и отправителя выбираем только внутри стенда. Никаких внешних ключей и публичных RPC.
kill -0 "$pid" || fail 'Anvil остановился'
forge script --root "$ROOT" "$ROOT/script/DeployTestnet.s.sol:DeployTestnet" --offline \
  --rpc-url "$RPC_URL" --sender "$sender" --unlocked --broadcast --quiet
receipt="$work/broadcast/DeployTestnet.s.sol/97/run-latest.json"
created() {
  jq -er --arg name "$1" '.transactions[] | select(.transactionType == "CREATE" and .contractName == $name) |
    [.contractAddress, .hash] | @tsv' "$receipt"
}
token_receipt=$(created MockUSDT)
pool_receipt=$(created JetFiPool)
read -r JETFI_TOKEN token_tx <<<"$token_receipt"
read -r pool pool_tx <<<"$pool_receipt"
export JETFI_TOKEN
printf 'MockUSDT %s tx=%s\nJetFiPool %s tx=%s\n' "$JETFI_TOKEN" "$token_tx" "$pool" "$pool_tx"

# У проверяющего скрипта собственная чистая сборка, отдельная от симуляции.
unset FOUNDRY_BROADCAST FOUNDRY_OUT FOUNDRY_CACHE_PATH
check() {
  local tx=$1 expected=$2 result=$3 status=0
  DEPLOY_TX="$tx" bash "$ROOT/script/check-deployment.sh" --diagnostic "$pool" >"$work/check.log" 2>&1 || status=$?
  printf '%s\nexit=%s\n' "$(<"$work/check.log")" "$status"
  [[ $status == "$expected" && $(grep '^RESULT:' "$work/check.log") == "$result" ]] || fail 'неожиданный результат проверки'
}
check "$pool_tx" 0 'RESULT: DIAGNOSTIC ONLY (NOT RELEASE)'
grep -Eq '^PASS [1-9][0-9]*  FAIL 0  WARN 0  SKIP 2$' "$work/check.log"
for explorer in Sourcify BscScan; do
  grep -Eq "^SKIP +$explorer verification +SKIP_VERIFY=1 " "$work/check.log"
done
grep -q '^PASS  *runtime incl. metadata and every immutable' "$work/check.log"
grep -q '^PASS  *DEPLOY_TX created pool, exact creation input' "$work/check.log"
printf '\nНегативный случай: DEPLOY_TX создания MockUSDT вместо JetFiPool\n'
check "$token_tx" 1 'RESULT: FAIL'
grep -Fxq 'FAIL: creation input mismatch (local creation code + args)' "$work/check.log"
printf 'Оба сценария проверены. Только локальная диагностика, не релиз.\n'
