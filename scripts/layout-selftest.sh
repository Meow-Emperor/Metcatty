#!/bin/sh
# Metcatty — GPL-3.0-or-later.
# Runs the layout self test (LayoutSelfTest, debug build only): opens the real
# window at several sizes with the side panels shown and checks that nothing is
# cut off. A window appears for about a minute. Screenshots go to a new
# directory under /tmp; nothing is deleted.
set -eu
cd "$(dirname "$0")/.."

OUT="${METCATTY_LAYOUT_DIR:-/tmp/metcatty-layout-$(date +%Y%m%d-%H%M%S)}"
mkdir -p "$OUT"
swift build --product Metcatty >"$OUT/build.log" 2>&1 || { tail -40 "$OUT/build.log"; exit 1; }
set +e
METCATTY_LAYOUT_SELFTEST="$OUT" "$(swift build --show-bin-path)/Metcatty" >"$OUT/selftest.out" 2>&1
STATUS=$?
set -e
cat "$OUT/selftest.out"
echo "Screenshots: $OUT"
exit $STATUS
