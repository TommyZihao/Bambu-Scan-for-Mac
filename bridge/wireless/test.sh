#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
umask 077
work="$(mktemp -d "${TMPDIR:-/tmp}/s1-wlan.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
python3 -B prepare.py "${1:?path to macport v0.1.2 source}" "$work/src"
dir="$work/src/native/wlan-runtime"
python3 -B - "$dir" <<'PY'
from pathlib import Path
import sys
folder = Path(sys.argv[1])
s = (folder / 'bs_wlan.m').read_text()
start = s.index('static NSArray<CWInterface *> *bs_get_interfaces(void) {')
s = s[:s.index('{', start)+1] + '\n    return @[fakeInterface];\n' + s[s.index('\n}',start):]
if 'CWWiFiClient' in s:
    raise SystemExit("The test cannot use the real Wi-Fi client")
start = s.index('static BOOL bs_is_location_authorized(void) {')
s = s[:s.index('{', start)+1] + '\n    return NO;\n' + s[s.index('\n}',start):]
s = s.replace('(void)[CLLocationManager class];', '(void)0;')
if 'CLLocationManager' in s:
    raise SystemExit("The test cannot use the real location client")
(folder / 'fixture-runtime.m').write_text(s)
PY
clang -fobjc-arc -Wall -Wextra -Werror -O2 -I"$dir" -I"$work/src/include" fixture.m \
    -framework Foundation -framework CoreLocation -framework CoreWLAN -o "$work/test"
"$work/test" "$work/profiles" 2>"$work/diagnostic" || { cat "$work/diagnostic" >&2; exit 1; }
[[ "$(grep -c 'reused current association' "$work/diagnostic")" == 26 ]]
