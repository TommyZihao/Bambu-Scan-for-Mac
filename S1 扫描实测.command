#!/bin/bash
set -eu
cd "$(dirname "$0")"
exec /usr/bin/python3 -B -u tools/live_profile.py --start
