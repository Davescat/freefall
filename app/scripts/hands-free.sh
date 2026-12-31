#!/bin/sh
# Build a separate macOS app with the matching official 0.6.0 Python runtime.
set -eu
cd "$(dirname "$0")/.."
base="${1:-/Applications/Freefall.app}"
out="$PWD/build/Freefall Hands-Free.app"
if [ "$(plutil -extract CFBundleShortVersionString raw "$base/Contents/Info.plist")" != 0.6.0 ]; then
    echo "This branch needs the Freefall 0.6.0 macOS bundle." >&2
    exit 1
fi
codesign --verify --deep --strict "$base"
swift build -c release --product FreefallApp
mkdir -p build
stage=$(mktemp -d "$PWD/build/prepare.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
app="$stage/Freefall Hands-Free.app"
contents="$app/Contents"
mkdir -p "$contents/MacOS" "$contents/Resources"
cp .build/release/FreefallApp "$contents/MacOS/Freefall"
cp Resources/Freefall-Info.plist "$contents/Info.plist"
plutil -replace CFBundleDisplayName -string 'Freefall Hands-Free' "$contents/Info.plist"
cp Resources/AppIcon.icns ../src/freefall/model_picks.json "$contents/Resources/"
brain="$contents/Resources/brain"
ditto "$base/Contents/Resources/brain" "$brain"
server="$brain/python/lib/python3.13/site-packages/freefall/server"
cp ../src/freefall/server/session.py "$server/session.py"
rm -f "$server"/__pycache__/session.*.pyc
codesign --force --options runtime --entitlements Resources/Freefall.entitlements --sign - "$app"
codesign --verify --deep --strict "$app"
if [ -e "$out" ]; then
    mv "$out" "$stage/previous.app"
fi
mv "$app" "$out" || { mv "$stage/previous.app" "$out"; exit 1; }
echo "Built $out"
