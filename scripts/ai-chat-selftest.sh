#!/bin/sh
# Metcatty — GPL-3.0-or-later.
# Runs the stage-4 chat runtime self test (AIChatSelfTest, debug build only)
# against the local fake endpoint. No window is opened; settings are not
# written; chats and logs go to a new directory under /tmp. Nothing is deleted.
set -eu
cd "$(dirname "$0")/.."

OUT="${METCATTY_AI_CHAT_DIR:-/tmp/metcatty-ai-chat-$(date +%Y%m%d-%H%M%S)}"
mkdir -p "$OUT"

swift build --product Metcatty >"$OUT/build.log" 2>&1 || { tail -40 "$OUT/build.log"; exit 1; }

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
METCATTY_AI_CHAT_SELFTEST="$OUT" METCATTY_AI_CHAT_ENDPOINT="http://127.0.0.1:$PORT" \
    "$(swift build --show-bin-path)/Metcatty" >"$OUT/selftest.out" 2>&1
STATUS=$?
set -e
grep -E '^(✔|✘|ALL|[0-9]+ FAILED|AI chat)' "$OUT/selftest.out" || cat "$OUT/selftest.out"
echo "Logs: $OUT"
exit $STATUS
