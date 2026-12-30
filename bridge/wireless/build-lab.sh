#!/bin/bash
# Local test build with the lightweight host. Does not install, launch, change networks or touch the Wine prefix.
set -euo pipefail
umask 077
here="$(cd "$(dirname "$0")" && pwd)"
stock="/Applications/Bambu Scan (macport).app"
up="${1:?macport v0.1.2 source directory}"
base="${2:?signed local helper with 1.4.0 release components}"
out="${3:?new private output directory}"
[[ "$out" == /* && ! -L "$base" && ! -L "$stock" ]]
codesign --verify --deep --strict -R='identifier "io.github.bambus1.macport" and cdhash H"b00f5644dc2923478e3a74626fb71ab8fbcc88f3"' "$stock"
codesign --verify --deep --strict "$base"
"$here/test.sh" "$up"
sdk="$(xcrun --sdk macosx --show-sdk-path)"
if [[ -d /Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk ]]; then
    sdk=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk
fi
mkdir -m 700 "$out"
helper="$out/S1 扫描助手 无线实验.app"
host="$helper/Contents/Helpers/S1 Wireless Lab.app"
mkdir -p "$helper/Contents/Helpers"
mkdir -p "$helper/Contents/MacOS"
ditto "$base/Contents/Resources" "$helper/Contents/Resources"
for component in cudart64_12 wineusb ntdll; do
    case "$component" in
        cudart64_12) hash=a69c54fcb444bfaa1a310e408995dc1ee941db10d126dfa2f4eaeb52ab848861 ;;
        wineusb) hash=451b008e7cd480b03b1d109c61dba25b7bc5368c604d3952ff1db250f66d52a7 ;;
        ntdll) hash=344a51cacea78fe6cb0b58c01213710e79f1513511c2fb9256afd41dcc475e2a ;;
    esac
    [[ "$(shasum -a 256 "$helper/Contents/Resources/$component.so" | awk '{print $1}')" == "$hash" ]]
done
info="$helper/Contents/Info.plist"
cp "$base/Contents/Info.plist" "$info"
plutil -replace CFBundleIdentifier -string io.github.tommyzihao.s1scanhelper.wlanlab "$info"
plutil -replace CFBundleDisplayName -string "S1 扫描助手 无线实验" "$info"
plutil -replace CFBundleName -string "S1 扫描助手 无线实验" "$info"
plutil -replace CFBundleShortVersionString -string "1.5.0" "$info"
plutil -replace CFBundleVersion -string "12" "$info"
"$here/host/build.sh" "$up" "$host" "$info"
digest="$(codesign -dvvv "$host" 2>&1 | sed -n 's/^CDHash=//p')"
[[ "$digest" =~ ^[0-9a-f]{40}$ ]]
plutil -insert S1WirelessLabHash -string "$digest" "$info"
swiftc -sdk "$sdk" -swift-version 5 -O -warnings-as-errors -target arm64-apple-macos26.0 -parse-as-library \
    -D S1_WIRELESS_LAB -D S1_WIRELESS_HOST "$here/WirelessLab.swift" "$here"/../../src/*.swift -o "$helper/Contents/MacOS/S1ScanHelper"
codesign --force -s - --timestamp=none --options runtime "$helper"
codesign --verify --deep --strict "$helper"
"$helper/Contents/MacOS/S1ScanHelper" --check
echo "Verified lab build: $out"
