#!/bin/bash
# Usage: build.sh <v0.1.2 source> <new absolute host.app> [pinned helper Info.plist]
set -euo pipefail
umask 077
exec python3 -B "$(dirname "$0")/prepare_host.py" "$@"
