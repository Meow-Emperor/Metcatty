#!/bin/sh
# Metcatty — GPL-3.0-or-later.
# Runs the "Copy to Session/Host" self test (SFTPSendSelfTest, debug build
# only) against a throw-away sshd on 127.0.0.1. Uses only the system's sshd and
# ssh-keygen. Everything goes to a new directory under /tmp; nothing is deleted.
set -eu
cd "$(dirname "$0")/.."

OUT="${METCATTY_SFTP_DIR:-/tmp/metcatty-sftp-$(date +%Y%m%d-%H%M%S)}"
mkdir -p "$OUT"
PORT="${METCATTY_SFTP_PORT:-22522}"

swift build --product Metcatty >"$OUT/build.log" 2>&1 || { tail -40 "$OUT/build.log"; exit 1; }

ssh-keygen -q -t ed25519 -N '' -f "$OUT/host_key"
ssh-keygen -q -t ed25519 -N '' -f "$OUT/user_key"
cat >"$OUT/sshd_config" <<EOF
Port $PORT
ListenAddress 127.0.0.1
HostKey $OUT/host_key
AuthorizedKeysFile $OUT/user_key.pub
PidFile $OUT/sshd.pid
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM no
StrictModes no
Subsystem sftp internal-sftp
EOF
/usr/sbin/sshd -D -e -f "$OUT/sshd_config" 2>"$OUT/sshd.log" &
SERVER=$!
trap 'kill "$SERVER" 2>/dev/null || true' EXIT INT TERM
sleep 1

set +e
METCATTY_SFTP_SELFTEST="$OUT" METCATTY_SFTP_SELFTEST_SSH="$PORT:$(id -un):$OUT/user_key" \
    "$(swift build --show-bin-path)/Metcatty" >"$OUT/selftest.out" 2>&1
STATUS=$?
set -e
cat "$OUT/selftest.out"
echo "Logs: $OUT"
exit $STATUS
