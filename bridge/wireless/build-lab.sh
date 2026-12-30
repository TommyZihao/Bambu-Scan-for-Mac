#!/bin/bash
# Local two-app test fixture. Does not install, launch, change networks or touch the Wine prefix.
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
work="$(mktemp -d "${TMPDIR:-/tmp}/s1-build.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
python3 -B "$here/prepare.py" "$up" "$work/src"
sdk="$(xcrun --sdk macosx --show-sdk-path)"
if [[ -d /Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk ]]; then
    sdk=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk
fi
dir="$work/src/native/wlan-runtime"
cc=(-arch arm64 -isysroot "$sdk" -mmacosx-version-min=14.0 -O2 -Wall -Wextra -Werror -I"$work/src/include")
clang "${cc[@]}" -fobjc-arc -c "$dir/bs_wlan.m" -o "$work/wlan.o"
clang "${cc[@]}" -std=c11 -c "$dir/bs_wlan_server.c" -o "$work/server.o"
swiftc -sdk "$sdk" -O -target arm64-apple-macosx14.0 -lz -framework AppKit -framework UniformTypeIdentifiers \
    -framework Metal -framework CryptoKit -framework CoreLocation -framework CoreWLAN -Xlinker -ObjC \
    "$work/src/macos-app/"*.swift "$work/wlan.o" "$work/server.o" -o "$work/BambuScanLauncher"
mkdir -m 700 "$out"
host="$out/S1 Wireless Lab.app"
helper="$out/S1 扫描助手 无线实验.app"
ditto "$stock" "$host"
codesign --verify --deep --strict -R='identifier "io.github.bambus1.macport" and cdhash H"b00f5644dc2923478e3a74626fb71ab8fbcc88f3"' "$host"
install -m 755 "$work/BambuScanLauncher" "$host/Contents/MacOS/BambuScanLauncher"
info="$host/Contents/Info.plist"
plutil -replace CFBundleIdentifier -string io.github.tommyzihao.s1scanhelper.wlanlab.host "$info"
plutil -replace CFBundleDisplayName -string "S1 Wireless Lab" "$info"
plutil -replace CFBundleName -string "S1 Wireless Lab" "$info"
plutil -remove CFBundleURLTypes "$info"
for key in NSLocationUsageDescription NSLocationWhenInUseUsageDescription NSLocationAlwaysAndWhenInUseUsageDescription; do
    plutil -replace "$key" -string "无线测试版需要通过 macOS 识别附近 Wi-Fi 和当前连接的 S1 热点。" "$info"
done
codesign --force --sign - --timestamp=none --options runtime --entitlements "$here/Location.entitlements" "$host"
codesign --verify --deep --strict "$host"
digest="$(codesign -dvvv "$host" 2>&1 | sed -n 's/^CDHash=//p')"
[[ "$digest" =~ ^[0-9a-f]{40}$ ]]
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
plutil -replace CFBundleVersion -string "11" "$info"
plutil -insert S1WirelessLabHash -string "$digest" "$info"
swiftc -sdk "$sdk" -swift-version 5 -O -warnings-as-errors -target arm64-apple-macos26.0 -parse-as-library \
    -D S1_WIRELESS_LAB "$here/WirelessLab.swift" "$here"/../../src/*.swift -o "$helper/Contents/MacOS/S1ScanHelper"
codesign --force -s - --timestamp=none --options runtime "$helper"
codesign --verify --deep --strict "$helper"
"$helper/Contents/MacOS/S1ScanHelper" --check
echo "Verified lab build: $out"
