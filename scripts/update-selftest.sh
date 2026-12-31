#!/bin/sh
# Metcatty — GPL-3.0-or-later.
# End-to-end test of the in-app updater (UpdateSelfTest, debug build only)
# against a local release server and small stand-in apps. Uses only system
# tools. Everything happens in a new directory under /tmp; the installed
# Metcatty is not touched and no app is started.
#   scripts/update-selftest.sh           # local test
#   scripts/update-selftest.sh --github  # downloads and checks the latest real release (read only)
set -eu
cd "$(dirname "$0")/.."

OUT="${METCATTY_UPDATE_DIR:-/tmp/metcatty-update-$(date +%Y%m%d-%H%M%S)}"
mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd -P)"
swift build --product Metcatty >"$OUT/build.log" 2>&1 || { tail -40 "$OUT/build.log"; exit 1; }
BIN="$(swift build --show-bin-path)/Metcatty"

if [ "${1:-}" = "--github" ]; then
  METCATTY_UPDATE_SELFTEST="$OUT" "$BIN"
  exit
fi

ARCH="$(uname -m)"
OTHER=x86_64
[ "$ARCH" = x86_64 ] && OTHER=arm64

# app <folder> <version> [arch] [bundle id] [minimum system]
app() {
  mkdir -p "$1/Metcatty.app/Contents/MacOS" "$1/Metcatty.app/Contents/Resources"
  printf 'int main(void) { return 0; }\n' >"$OUT/main.c"
  cc -arch "${3:-$ARCH}" -mmacosx-version-min=15.0 -o "$1/Metcatty.app/Contents/MacOS/Metcatty" "$OUT/main.c"
  echo "$2" >"$1/Metcatty.app/Contents/Resources/data.txt"
  cat >"$1/Metcatty.app/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>${4:-app.metcatty.Metcatty}</string>
  <key>CFBundleExecutable</key><string>Metcatty</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${2%%-*}</string>
  <key>MetcattyVersion</key><string>$2</string>
  <key>MetcattyOfficialBuild</key><true/>
  <key>LSMinimumSystemVersion</key><string>${5:-15.0}</string>
</dict></plist>
EOF
  codesign --force --sign - "$1/Metcatty.app" 2>/dev/null
}
dmg() { # <name>: image of $OUT/src/<name>
  hdiutil create -quiet -srcfolder "$OUT/src/$1" -volname Metcatty -fs HFS+ -format UDZO "$OUT/dmg/$1.dmg"
}

echo "▸ stand-in apps"
NEW=0.2.0-beta.1
mkdir -p "$OUT/dmg" "$OUT/src/empty" "$OUT/src/symlink"
app "$OUT/old" 0.1.0
app "$OUT/src/good" $NEW
app "$OUT/src/wrongarch" $NEW $OTHER
app "$OUT/src/otherid" $NEW "$ARCH" com.example.other
app "$OUT/src/newsystem" $NEW "$ARCH" app.metcatty.Metcatty 99.0
app "$OUT/src/otherversion" 0.2.0
app "$OUT/src/badsignature" $NEW
echo changed >"$OUT/src/badsignature/Metcatty.app/Contents/Resources/data.txt"
ln -s "$OUT/src/good/Metcatty.app" "$OUT/src/symlink/Metcatty.app"
ln -s /Applications "$OUT/src/good/Applications"
echo nothing >"$OUT/src/empty/readme.txt"
for NAME in good wrongarch otherid newsystem otherversion badsignature symlink empty; do dmg $NAME; done
head -c 200000 /dev/urandom >"$OUT/dmg/notadmg.dmg"

cat >"$OUT/opener" <<EOF
#!/bin/sh
echo "\$@" >>"$OUT/opened"
EOF
chmod +x "$OUT/opener"

cat >"$OUT/server.py" <<'EOF'
import hashlib, http.server, json, os, sys, time
out, arch, other = sys.argv[1:4]
seen = {}

class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        sys.stderr.write("%s %s %s\n" % (self.command, self.path, self.headers.get("Range", "")))

    def reply(self, code, body=b"", **headers):
        self.send_response(code)
        for k, v in headers.items():
            self.send_header(k.replace("_", "-"), v)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        _, scenario, kind, *rest = self.path.split("/")
        base = "http://%s/%s" % (self.headers["Host"], scenario)
        image = os.path.join(out, "dmg", scenario + ".dmg")
        data = open(image if os.path.exists(image) else os.path.join(out, "dmg", "good.dmg"), "rb").read()
        version = "0.1.0" if scenario == "same" else "0.2.0-beta.1"
        name = "Metcatty-%s-%s.dmg" % (version, other if scenario == "otherarch" else arch)
        sha = hashlib.sha256(data).hexdigest()
        count = seen[self.path] = seen.get(self.path, 0) + 1

        if kind == "latest":
            if scenario == "limited":
                return self.reply(403, b"{}", X_RateLimit_Remaining="0")
            if scenario == "missing":
                return self.reply(404, b"{}")
            if scenario == "garbage":
                return self.reply(200, b"<html>")
            if scenario == "flaky" and count == 1:
                self.close_connection = True
                return
            def asset(n, size, digest):
                host = "http://localhost:1/x" if scenario == "evil-address" else base
                return {"name": n, "size": size, "digest": digest, "state": "uploaded", "browser_download_url": "%s/download/v%s/%s" % (host, version, n)}
            digest = None if scenario in ("sums", "nochecksum") else "sha256:" + ("0" * 64 if scenario == "badsum" else sha)
            assets = [asset(name, len(data) - 10 if scenario == "toolong" else len(data), digest)]
            if scenario == "sums":
                assets.append(asset("SHA256SUMS.txt", 100, None))
            return self.reply(200, json.dumps({"tag_name": "v" + version, "assets": assets, "body": "## What's Changed\n* test"}).encode())

        if rest[-1] == "SHA256SUMS.txt":
            return self.reply(200, ("%s  %s\n" % (sha, name)).encode())
        if scenario == "evil-redirect":
            return self.reply(302, Location="http://localhost:%s/good/download/x" % self.headers["Host"].split(":")[1])
        if scenario == "flaky" and count == 1:
            self.send_response(200)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data[: len(data) // 2])
            self.close_connection = True
            return
        if scenario in ("resume", "expired"):
            start = int(self.headers.get("Range", "bytes=0-")[6:].split("-")[0])
            if start and scenario == "expired":
                return self.reply(403, b"expired")
            self.send_response(206 if start else 200)
            if start:
                self.send_header("Content-Range", "bytes %d-%d/%d" % (start, len(data) - 1, len(data)))
            self.send_header("Accept-Ranges", "bytes")
            self.send_header("ETag", '"%s"' % sha)
            self.send_header("Content-Length", str(len(data) - start))
            self.end_headers()
            self.wfile.write(data[start : start + 9000] if count == 1 else data[start:])
            self.close_connection = True
            return
        if scenario == "slow":
            self.send_response(200)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            try:
                for i in range(0, len(data), len(data) // 50):
                    self.wfile.write(data[i : i + len(data) // 50])
                    self.wfile.flush()
                    time.sleep(0.2)
            except OSError:
                pass
            return
        self.reply(200, data)

server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
with open(os.path.join(out, "port.tmp"), "w") as f:
    f.write(str(server.server_port))
os.rename(os.path.join(out, "port.tmp"), os.path.join(out, "port"))
server.serve_forever()
EOF
python3 "$OUT/server.py" "$OUT" "$ARCH" "$OTHER" 2>"$OUT/server.log" &
SERVER=$!
mkdir -p "$OUT/mounted"
hdiutil attach -quiet -readonly -nobrowse -noautoopen -mountpoint "$OUT/mounted" "$OUT/dmg/good.dmg"
trap 'kill "$SERVER" 2>/dev/null || true; hdiutil detach -quiet "$OUT/mounted" || true' EXIT INT TERM
n=0
while [ ! -f "$OUT/port" ]; do
  n=$((n + 1)); [ $n -lt 50 ] || { cat "$OUT/server.log"; exit 1; }
  sleep 0.1
done

echo "▸ self test"
set +e
METCATTY_UPDATE_SELFTEST="$OUT" METCATTY_UPDATE_SELFTEST_SERVER="http://127.0.0.1:$(cat "$OUT/port")" \
  "$BIN" -AppleLanguages '(en)' >"$OUT/selftest.out" 2>&1
STATUS=$?
set -e
cat "$OUT/selftest.out"
if [ $STATUS -eq 0 ]; then
  # The process has quit by itself; the helper script now replaces its app.
  STATUS=1
  n=0
  while [ $n -lt 50 ]; do
    if [ "$(plutil -extract MetcattyVersion raw "$OUT/installed-restart/Metcatty.app/Contents/Info.plist" 2>/dev/null)" = "$NEW" ] \
      && [ "$(tail -1 "$OUT/opened")" = "-n $OUT/installed-restart/Metcatty.app" ] \
      && codesign --verify --deep --strict "$OUT/installed-restart/Metcatty.app"; then
      STATUS=0; break
    fi
    n=$((n + 1)); sleep 0.2
  done
  [ $STATUS -eq 0 ] && echo "✔ replaced and reopened after quitting" || echo "✘ not replaced after quitting"
fi
if [ "$(plutil -extract MetcattyVersion raw "$OUT/installed-changed-meanwhile/Metcatty.app/Contents/Info.plist")" != 0.3.0 ] \
  || [ "$(ls -A "$OUT/installed-changed-meanwhile")" != Metcatty.app ]; then
  echo "✘ a version installed meanwhile was replaced"; STATUS=1
fi
for NAME in resume expired; do
  grep -q "/$NAME/download/.* bytes=[1-9]" "$OUT/server.log" || { echo "✘ $NAME: the download was not continued"; STATUS=1; }
done
if hdiutil info | grep "Metcatty-update-"; then echo "✘ disk image still mounted"; STATUS=1; fi
echo "Logs: $OUT"
exit $STATUS
