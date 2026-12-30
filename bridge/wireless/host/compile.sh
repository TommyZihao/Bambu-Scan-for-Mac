#!/bin/bash
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd -P)"
work=${1:?private staging directory}
contents=${2:?new Contents directory}
sdk="$(xcrun --sdk macosx --show-sdk-path)"
if [[ -d /Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk ]]; then
    sdk=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk
fi
dir="$work/src/native/wlan-runtime"
cc=(-arch arm64 -isysroot "$sdk" -mmacosx-version-min=14.0 -O2 -Wall -Wextra -Werror -I"$work/src/include")
clang "${cc[@]}" -fobjc-arc -c "$dir/bs_wlan.m" -o "$work/wlan.o"
clang "${cc[@]}" -std=c11 -c "$dir/bs_wlan_server.c" -o "$work/server.o"
swiftc -sdk "$sdk" -swift-version 5 -O -target arm64-apple-macosx14.0 -lz -framework AppKit -framework UniformTypeIdentifiers \
    -framework Metal -framework CryptoKit -framework CoreLocation -framework CoreWLAN -Xlinker -ObjC \
    "$work/src/macos-app/"{AppPaths,Preflight,WineManager}.swift "$here/"{Stock,main}.swift \
    "$work/wlan.o" "$work/server.o" -o "$contents/MacOS/BambuScanLauncher"
install -m 644 "$here/../../LICENSE" "$contents/Resources/Macport-LICENSE.txt"
codesign --force --sign - --timestamp=none --options runtime --entitlements "$here/../Location.entitlements" "$(dirname "$contents")"
