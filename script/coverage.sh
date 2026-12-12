#!/usr/bin/env bash
# Line/branch coverage of JetFiPool. `forge coverage` builds without the optimizer and via-IR
# (--ir-minimum at best), where the ABI encoder of the 16-field public `positions` getter is
# stack-too-deep. The production getter stays (compatibility); this script runs coverage on a
# temporary copy where it is `internal`. Tests read positions only through getPosition(), so they
# compile either way; the one test comparing getPosition with the getter skips itself here.
#
#   script/coverage.sh                      # summary table
#   script/coverage.sh --report lcov        # extra args go to forge coverage
# Env: FOUNDRY_FUZZ_RUNS / FOUNDRY_INVARIANT_RUNS as usual (defaults here: 256 / 32).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export PATH="$HOME/.foundry/bin:$PATH"
WORK="$(mktemp -d -t jetfi-coverage-XXXXXX)"
trap 'rm -rf "$WORK"' EXIT
cp -r "$ROOT/contracts" "$ROOT/test" "$ROOT/foundry.toml" "$WORK/"
# DeployPreflight.t.sol (JF-01) imports the mainnet deploy script.
mkdir -p "$WORK/script" && cp "$ROOT/script/Deploy.s.sol" "$WORK/script/"
ln -s "$ROOT/lib" "$WORK/lib"
SRC="$WORK/contracts/JetFiPool.sol"
grep -q 'mapping(address => Position) public positions;' "$SRC" || { echo "positions getter not found" >&2; exit 2; }
sed -i.bak 's/mapping(address => Position) public positions;/mapping(address => Position) internal positions;/' "$SRC"
rm -f "$SRC.bak"
cd "$WORK"
FOUNDRY_INVARIANT_RUNS="${FOUNDRY_INVARIANT_RUNS:-32}" \
  forge coverage --ir-minimum --no-match-coverage '^(test|script|lib)/' --report summary "$@"
if [ -f lcov.info ]; then cp lcov.info "$ROOT/lcov.info"; echo "lcov.info -> $ROOT/lcov.info"; fi
