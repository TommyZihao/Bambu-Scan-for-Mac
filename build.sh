#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p build
./tools/icon.sh
./bridge/build.sh
STAGE=$(mktemp -d "$PWD/build/package.XXXXXXXX")
APP="$STAGE/S1 扫描助手.app"
CONTENTS="$APP/Contents"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Resources"
cp src/Info.plist "$CONTENTS/"
cp bridge/cudart64_12.so build/S1.icns "$CONTENTS/Resources/"
cp bridge/LICENSE "$CONTENTS/Resources/Macport-LICENSE.txt"
cp LICENSE "$CONTENTS/Resources/LICENSE.txt"
cp 使用说明.txt "$CONTENTS/Resources/"
HASH=$(shasum -a 256 bridge/cudart64_12.so | awk '{print $1}')
plutil -replace S1BridgeDigest -string "$HASH" "$CONTENTS/Info.plist"
SDK="$(xcrun --sdk macosx --show-sdk-path)"
if [[ -d /Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk ]]; then
    SDK=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk
fi
swiftc -sdk "$SDK" -swift-version 5 -O -target arm64-apple-macos26.0 -parse-as-library src/*.swift -o "$CONTENTS/MacOS/S1ScanHelper"
codesign --force -s - --options runtime "$APP"
codesign --verify --deep --strict "$APP"
printf '%s\n' "$APP" >build/app-path
echo "$APP"
