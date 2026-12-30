#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
APP_NAME=$(python3 -B scripts/release.py app-name)
mkdir -p build
if [[ ! -d "${S1_MACPORT_SOURCE:-}/native/wlan-runtime" ]]; then
    echo 'Set S1_MACPORT_SOURCE to the macport 0.1.2 source directory.' >&2
    exit 1
fi
archive=${S1_WINE_ARCHIVE:-"$PWD/build/wine-11.0.tar.xz"}
if [[ ! -f "$archive" || -L "$archive" ]]; then
    echo 'Set S1_WINE_ARCHIVE to the Wine 11.0 source archive. See bridge/memory/README.md.' >&2
    exit 1
fi
./tools/icon.sh
./bridge/build.sh
./bridge/usb/build.sh
STAGE=$(mktemp -d "$PWD/build/package.XXXXXXXX")
./bridge/memory/build.sh "$STAGE/.memory" "$archive"
mv "$STAGE/.memory/source" "$STAGE/Wine-Source"
APP="$STAGE/$APP_NAME"
CONTENTS="$APP/Contents"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Resources"
cp src/Info.plist "$CONTENTS/"
mv "$STAGE/.memory/ntdll.so" "$CONTENTS/Resources/"
rmdir "$STAGE/.memory"
cp bridge/memory/LICENSE "$CONTENTS/Resources/Wine-LICENSE.txt"
cp bridge/memory/COPYING.LIB "$CONTENTS/Resources/Wine-LGPL.txt"
cp bridge/cudart64_12.so build/usb-dev/wineusb.so build/S1.icns "$CONTENTS/Resources/"
cp bridge/LICENSE "$CONTENTS/Resources/Macport-LICENSE.txt"
cp LICENSE "$CONTENTS/Resources/LICENSE.txt"
cp 使用说明.txt "$CONTENTS/Resources/"
pin_component() {
    local lib="$CONTENTS/Resources/$2.so"
    codesign --verify --strict "$lib"
    plutil -replace "$1" -string "$(shasum -a 256 "$lib" | awk '{print $1}')" "$CONTENTS/Info.plist"
}
pin_component S1BridgeDigest cudart64_12
pin_component S1USBDigest wineusb
pin_component S1MemoryDigest ntdll
mkdir -p "$CONTENTS/Helpers"
HOST="$CONTENTS/Helpers/S1 Wireless Lab.app"
./bridge/wireless/host/build.sh "$S1_MACPORT_SOURCE" "$HOST" "$CONTENTS/Info.plist"
digest="$(codesign -dvvv "$HOST" 2>&1 | sed -n 's/^CDHash=//p')"
[[ "$digest" =~ ^[0-9a-f]{40}$ ]]
plutil -insert S1WirelessLabHash -string "$digest" "$CONTENTS/Info.plist"
SDK="$(xcrun --sdk macosx --show-sdk-path)"
if [[ -d /Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk ]]; then
    SDK=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk
fi
swiftc -sdk "$SDK" -swift-version 5 -O -target arm64-apple-macos26.0 -parse-as-library \
    -D S1_WIRELESS_HOST bridge/wireless/WirelessLab.swift src/*.swift -o "$CONTENTS/MacOS/S1ScanHelper"
codesign --force -s - --options runtime "$APP"
codesign --verify --deep --strict "$APP"
printf '%s\n' "$APP" >build/app-path
echo "$APP"
