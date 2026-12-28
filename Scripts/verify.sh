#!/bin/bash
set -euo pipefail
archive=${1:-.build/Relay-Preview.zip}
tmp=$(mktemp -d /private/tmp/RelayVerify.XXXXXXXX)
trap 'rm -rf "$tmp"' EXIT
ditto --norsrc --noextattr -x -k "$archive" "$tmp"
app="$tmp/Relay Preview.app"
bundle="$app/Contents/Resources/Relay_Relay.bundle"
codesign --verify --strict "$app"
cmp Packaging/Info.plist "$app/Contents/Info.plist"
for file in README.md README.zh-CN.md; do
    sed -E -f Scripts/offline-readme.sed "$file" | cmp - "$bundle/$file"
    if grep -q 'github.com/user-attachments/' "$bundle/$file"; then exit 1; fi
done
for file in LICENSE SECURITY.md; do
    cmp "$file" "$bundle/$file"
done
diff -r images "$bundle/images"
for lang in en zh-hans; do
    plutil -lint "$bundle/$lang.lproj/Localizable.strings"
done
