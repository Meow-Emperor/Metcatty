#!/usr/bin/env bash
# Build Metcatty.app from the SwiftPM executable.
#   scripts/bundle.sh            # release build → build/Metcatty.app
#   scripts/bundle.sh debug      # debug build
set -euo pipefail

cd "$(dirname "$0")/.."
CONFIG="${1:-release}"
APP="build/Metcatty.app"
VERSION="${METCATTY_VERSION:-0.1.0}"

echo "▸ swift build -c $CONFIG"
swift build -c "$CONFIG" --product Metcatty 2>&1 | grep -vE "^warning: '" | grep -E "error|warning: .*Sources/Metcatty|Compiling Metcatty|Build complete" || true
BIN="$(swift build -c "$CONFIG" --show-bin-path 2>/dev/null | tail -1)/Metcatty"
[ -x "$BIN" ] || { echo "✖ binary not found: $BIN"; exit 1; }

echo "▸ assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Metcatty"

# App icon (Resources/icon.png, 1024×1024 with alpha) → AppIcon.icns
if [ -f Resources/icon.png ]; then
  ICONSET="$(mktemp -d)/AppIcon.iconset"
  mkdir -p "$ICONSET"
  for s in 16 32 128 256 512; do
    sips -z $s $s Resources/icon.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
    sips -z $((s*2)) $((s*2)) Resources/icon.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
fi

# Localizations (en, zh-Hans)
cp -R Resources/Localization/*.lproj "$APP/Contents/Resources/"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Metcatty</string>
  <key>CFBundleDisplayName</key><string>Metcatty</string>
  <key>CFBundleIdentifier</key><string>app.metcatty.Metcatty</string>
  <key>CFBundleExecutable</key><string>Metcatty</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${VERSION}</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleLocalizations</key>
  <array><string>en</string><string>zh-Hans</string></array>
  <key>CFBundleAllowMixedLocalizations</key><true/>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSHumanReadableCopyright</key><string>Metcatty — GPL-3.0-or-later. Derived from Netcatty.</string>
  <key>NSLocalNetworkUsageDescription</key><string>Metcatty connects to SSH servers on your local network.</string>
  <key>UTExportedTypeDeclarations</key>
  <array>
    <dict>
      <key>UTTypeIdentifier</key><string>app.metcatty.file-ref</string>
      <key>UTTypeDescription</key><string>Metcatty file reference</string>
      <key>UTTypeConformsTo</key><array><string>public.data</string></array>
    </dict>
  </array>
</dict>
</plist>
PLIST

echo "▸ ad-hoc signing"
codesign --force --deep --sign - "$APP" >/dev/null
echo "✔ $APP"
