#!/bin/bash
# Build the menu bar app into ./AudioFix.app
set -e
cd "$(dirname "$0")"

APP=AudioFix.app
echo "→ Compiling Swift..."
swiftc -O main.swift -o AudioFix
echo "→ Compiling CLI helpers (invoked by the app)..."
swiftc -O displayretime.swift -o displayretime
swiftc -O setrate.swift -o setrate

echo "→ 打包 $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp AudioFix "$APP/Contents/MacOS/"
cp displayretime setrate "$APP/Contents/Resources/"
# m1ddc: reuse an installed copy, bundle it into the app
M1DDC=""
for p in /opt/homebrew/bin/m1ddc /usr/local/bin/m1ddc "$(command -v m1ddc 2>/dev/null)"; do
  [ -x "$p" ] && M1DDC="$p" && break
done
if [ -n "$M1DDC" ]; then
  cp "$M1DDC" "$APP/Contents/Resources/m1ddc"
  echo "   bundled m1ddc from $M1DDC"
else
  echo "   WARNING: m1ddc not found — DDC volume disabled. Install with: brew install m1ddc"
fi
cp Info.plist "$APP/Contents/"
chmod +x "$APP/Contents/MacOS/AudioFix" "$APP/Contents/Resources/displayretime" "$APP/Contents/Resources/setrate"
[ -f "$APP/Contents/Resources/m1ddc" ] && chmod +x "$APP/Contents/Resources/m1ddc"
rm -f AudioFix displayretime setrate

echo "✓ Done: $(pwd)/$APP"
echo "  Run it directly; unsigned app — right-click → Open on first launch if Gatekeeper complains."
