#!/bin/bash
# Build the menu bar app into ./AudioFix.app
set -e
cd "$(dirname "$0")"

APP=AudioFix.app
echo "→ Compiling Swift..."
swiftc -O RecoverySupport.swift PlaybackProbe.swift main.swift -o AudioFix
echo "→ Compiling CLI helpers (invoked by the app)..."
swiftc -O displayretime.swift -o displayretime
swiftc -O setrate.swift -o setrate

echo "→ 打包 $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp AudioFix "$APP/Contents/MacOS/"
cp displayretime setrate "$APP/Contents/Resources/"
cp vendor/bili_tick.wav vendor/bili_egg.wav "$APP/Contents/Resources/"
cp vendor/AudioFix.icns "$APP/Contents/Resources/"
# Include licenses in the app bundle for redistributable DMG/packaging compliance.
cp LICENSE LICENSE-m1ddc.txt "$APP/Contents/Resources/"
# m1ddc: vendor the binary in the repo; fall back to a system install
M1DDC=""
for p in "$(dirname "$0")/vendor/m1ddc" /opt/homebrew/bin/m1ddc /usr/local/bin/m1ddc "$(command -v m1ddc 2>/dev/null)"; do
  [ -x "$p" ] && M1DDC="$p" && break
done
if [ -n "$M1DDC" ]; then
  cp "$M1DDC" "$APP/Contents/Resources/m1ddc"
  echo "   bundled m1ddc from $M1DDC"
else
  echo "   WARNING: m1ddc not found — DDC volume disabled"
fi
cp Info.plist "$APP/Contents/"
chmod +x "$APP/Contents/MacOS/AudioFix" "$APP/Contents/Resources/displayretime" "$APP/Contents/Resources/setrate"
[ -f "$APP/Contents/Resources/m1ddc" ] && chmod +x "$APP/Contents/Resources/m1ddc"
rm -f AudioFix displayretime setrate

if [ -n "${SIGN_IDENTITY:-}" ]; then
  echo "→ Signing app bundle ($SIGN_IDENTITY)..."
  # Native executable helpers in Resources are not recognized as nested code
  # by --deep. Sign every helper explicitly before sealing the outer bundle.
  for helper in displayretime setrate m1ddc; do
    if [ -f "$APP/Contents/Resources/$helper" ]; then
      codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$APP/Contents/Resources/$helper"
      codesign --verify --strict "$APP/Contents/Resources/$helper"
    fi
  done
  codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$APP"
  codesign --verify --deep --strict "$APP"
  echo "✓ Done: $(pwd)/$APP (Developer ID signed; notarize before distribution)"
else
  echo "→ Signing app bundle (adhoc)..."
  codesign --force --deep --sign - "$APP"
  echo "✓ Done: $(pwd)/$APP (ad-hoc signed; run directly or via open $APP)"
fi
