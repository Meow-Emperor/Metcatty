#!/bin/sh
# Metcatty — GPL-3.0-or-later.
# Runs core-checks plus the Catty Agent end-to-end scenarios against the local
# fake endpoint (scripts/ai-fake-endpoint.py) and the interactive PTY checks
# (zsh / bash on a pseudo-terminal). Needs only swift and python3.
# Request logs go to a new directory under /tmp; nothing is deleted.
set -eu
cd "$(dirname "$0")/.."

OUT="${METCATTY_AI_E2E_DIR:-/tmp/metcatty-ai-e2e-$(date +%Y%m%d-%H%M%S)}"
mkdir -p "$OUT"

swift build --product core-checks >"$OUT/build.log" 2>&1 || { tail -40 "$OUT/build.log"; exit 1; }

python3 -u scripts/ai-fake-endpoint.py --port 0 --log-dir "$OUT" >"$OUT/server.out" 2>&1 &
SERVER=$!
trap 'kill "$SERVER" 2>/dev/null || true' EXIT INT TERM

PORT=""
i=0
while [ -z "$PORT" ] && [ $i -lt 100 ]; do
    PORT=$(sed -n 's/^PORT \([0-9]*\)$/\1/p' "$OUT/server.out" 2>/dev/null || true)
    [ -z "$PORT" ] && sleep 0.1
    i=$((i + 1))
done
[ -n "$PORT" ] || { echo "fake endpoint did not start"; cat "$OUT/server.out"; exit 1; }

set +e
"$(swift build --show-bin-path)/core-checks" --pty --e2e "http://127.0.0.1:$PORT" >"$OUT/core-checks.out" 2>&1
STATUS=$?
set -e
cat "$OUT/core-checks.out"
echo "Logs: $OUT"
exit $STATUS
