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
name="Freefall Hands-Free"
bundle_id="ai.freefall.app.handsfree"
cp .build/release/FreefallApp "$contents/MacOS/$name"
cp Resources/Freefall-Info.plist "$contents/Info.plist"
# Keep the two signatures separate in macOS Privacy & Security.
plutil -replace CFBundleIdentifier -string "$bundle_id" "$contents/Info.plist"
for key in CFBundleDisplayName CFBundleName CFBundleExecutable; do
    plutil -replace "$key" -string "$name" "$contents/Info.plist"
done
cp Resources/AppIcon.icns ../src/freefall/model_picks.json "$contents/Resources/"
brain="$contents/Resources/brain"
ditto "$base/Contents/Resources/brain" "$brain"
package="$brain/python/lib/python3.13/site-packages/freefall"
# Only this build's full-display overlay is click-through. Keep the existing
# Keychain service, but have the bundled diagnostics read this app's preferences.
sed "s/^FREEFALL_BUNDLE = .*/FREEFALL_BUNDLE = \"$bundle_id\"/" ../src/freefall/act/focus.py > "$package/act/focus.py"
sed "s/\"read\", APP_ID, \"provider\"/\"read\", \"$bundle_id\", \"provider\"/" ../src/freefall/cli.py > "$package/cli.py"
rm -f "$package"/act/__pycache__/focus.*.pyc "$package"/__pycache__/cli.*.pyc
server="$package/server"
cp ../src/freefall/server/session.py "$server/session.py"
rm -f "$server"/__pycache__/session.*.pyc
# Catch changes to the upstream constants before signing the package.
grep -Fq "FREEFALL_BUNDLE = \"$bundle_id\"" "$package/act/focus.py"
grep -Fq "\"read\", \"$bundle_id\", \"provider\"" "$package/cli.py"
codesign --force --options runtime --entitlements Resources/Freefall.entitlements --sign - "$app"
codesign --verify --deep --strict "$app"
if [ -e "$out" ]; then
    mv "$out" "$stage/previous.app"
fi
mv "$app" "$out" || { mv "$stage/previous.app" "$out"; exit 1; }
echo "Built $out"
