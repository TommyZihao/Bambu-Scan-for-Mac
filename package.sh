#!/bin/bash
# Build and validate the distributable in isolation. Never run the installer.
set -euo pipefail
cd "$(dirname "$0")"
exec python3 -B scripts/release.py package
