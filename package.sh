#!/bin/bash
# Build from sources into a fresh staging area. No installed runtime is used.
set -euo pipefail
cd "$(dirname "$0")"
./build.sh
app=$(cat build/app-path)
stage=$(dirname "$app")
v=$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")
if [[ "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")" == *.preview ]]; then
    v="$v-preview"
fi
file="S1-Scan-for-Mac-$v-arm64.dmg"
mkdir -p dist
if [[ -e "dist/$file" ]]; then
    echo "Output already exists. Move the old artifact aside before packaging again." >&2
    exit 1
fi
(cd "$stage/Wine-Source" && shasum -a 256 -c SHA256SUMS)
cp 使用说明.txt "$stage/"
ln -s /Applications "$stage/Applications"
if LC_ALL=C grep -a -l -r -F -e "$HOME/" -e "$PWD/" -e 'S1_TRIAL_EVENT' -e 'S1_TRIAL_OBSERVE' "$app"; then
    echo "Found local paths or a test hook in signed application." >&2
    exit 1
fi
hdiutil create -fs HFS+ -volname 'S1 扫描助手' -srcfolder "$stage" -format UDZO "dist/$file"
hdiutil verify "dist/$file"
(cd dist && shasum -a 256 "$file" > "$file.sha256" && shasum -a 256 -c "$file.sha256")
