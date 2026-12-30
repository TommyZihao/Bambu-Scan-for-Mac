#!/bin/bash
set -euo pipefail
umask 077
exec python3 -B "$(dirname "$0")/test_host.py" "${1:?path to macport v0.1.2 source}"
