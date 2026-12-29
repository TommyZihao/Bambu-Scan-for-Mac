#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
/usr/bin/xcrun swiftc -swift-version 5 -target arm64-apple-macos26.0 tools/Icon.swift -o build/render-icon
build/render-icon build/S1.iconset
/usr/bin/iconutil -c icns build/S1.iconset -o build/S1.icns
/usr/bin/file build/S1.icns build/S1.iconset/icon_256x256.png
