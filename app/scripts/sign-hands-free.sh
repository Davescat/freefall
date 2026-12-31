#!/bin/sh
# Sign local builds with the same certificate across updates. Never substitute
# an ad-hoc signature if that identity is missing or cannot be unlocked.
set -eu
umask 077
app=${1:?Pass the path of a staged Freefall Hands-Free.app}
scripts=$(cd "$(dirname "$0")" && pwd)
bundle_id=ai.freefall.app.handsfree
[ "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")" = "$bundle_id" ] || {
    echo "Refusing to sign a different app." >&2
    exit 1
}
kc="$HOME/Library/Keychains/freefall-signing.keychain-db"
passfile="$HOME/Library/Application Support/Freefall/signing-keychain.pass"
if [ -L "$kc" ] || [ -L "$passfile" ]; then
    echo "Refusing to follow a symlink for the signing keychain or its password." >&2
    exit 1
fi
if [ ! -f "$kc" ] && [ -e "$passfile" ]; then
    echo "Freefall's signing keychain is missing. Restore it before rebuilding." >&2
    exit 1
fi

# security create-keychain changes the search list. Capture it before the
# first run and restore it even if signing fails. Keep spaces in paths.
saved=$(security list-keychains -d user)
set_search_list() {
    set --
    while IFS= read -r path; do
        [ -z "$path" ] || set -- "$@" "$path"
    done
    security list-keychains -d user -s "$@"
}
previous=$(printf '%s\n' "$saved" | sed -e 's/^[[:space:]]*"//' -e 's/"[[:space:]]*$//')
restore() {
    printf '%s\n' "$previous" | set_search_list
    if [ -f "$kc" ]; then security lock-keychain "$kc"; fi
}
trap restore EXIT
identity=$("$scripts/local-identity.sh")
chmod 600 "$kc" "$passfile"
printf '%s\n' "$identity" | grep -Eq '^[[:xdigit:]]{40}$' || {
    echo "Freefall signing certificate unavailable." >&2
    exit 1
}
if ! printf '%s\n' "$previous" | grep -Fxq "$kc"; then
    printf '%s\n%s\n' "$previous" "$kc" | set_search_list
fi
codesign --force --keychain "$kc" --sign "$identity" --options runtime --timestamp=none \
    --entitlements "$scripts/../Resources/Freefall.entitlements" "$app"
codesign --verify --deep --strict "$app"
codesign --verify -R="identifier \"$bundle_id\" and certificate leaf = H\"$identity\"" "$app"
