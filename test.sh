#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p build
swiftc -swift-version 5 -O -warnings-as-errors src/{Device,Metrics,Runtime,Install}.swift tests/RuntimeTests.swift -o build/test-runtime
# Exercise the real Bundle.main resource and digest lookup without Wine or a scanner.
python3 -B - build/test-runtime <<'PY'
import hashlib
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile

# Keep the bundle under the checkout. macOS can spell the system temp
# directory via /private/var or /var, which our strict path check rejects.
with tempfile.TemporaryDirectory(dir="build") as temp:
    app = Path(temp).resolve() / "Runtime fixture.app"
    contents = app / "Contents"
    resources = contents / "Resources"
    executable = contents / "MacOS" / "RuntimeTests"
    resources.mkdir(parents=True)
    executable.parent.mkdir()
    shutil.copy(sys.argv[1], executable)
    info = dict(CFBundleExecutable=executable.name, CFBundleIdentifier="local.s1.runtime-tests",
                CFBundlePackageType="APPL", CFBundleVersion="1")
    for key, name in (("S1BridgeDigest", "cudart64_12"), ("S1USBDigest", "wineusb"), ("S1MemoryDigest", "ntdll")):
        library = resources / (name + ".so")
        subprocess.run(["clang", "-arch", "x86_64", "-dynamiclib", "-install_name", library.name,
                        "-x", "c", "-", "-o", library], check=True,
                       input=f"int fixture_{name}(void) {{ return 0; }}\n", text=True)
        subprocess.run(["codesign", "--force", "--sign", "-", "--timestamp=none", library], check=True)
        info[key] = hashlib.sha256(library.read_bytes()).hexdigest()
    (contents / "Info.plist").write_bytes(plistlib.dumps(info))
    subprocess.run(["codesign", "--force", "--sign", "-", "--timestamp=none", app], check=True)
    subprocess.run(["codesign", "--verify", "--deep", "--strict", app], check=True)
    subprocess.run([executable, "--signed-components"], check=True)
PY
if [[ "${1:-}" == --signed-components ]]; then exit 0; fi
swiftc -swift-version 5 -O -warnings-as-errors src/Metrics.swift tests/MetricsTests.swift -o build/test-metrics
build/test-metrics
build/test-runtime
swiftc -swift-version 5 -O -warnings-as-errors src/{Metrics,ScanMonitor}.swift tests/ScanMonitorTests.swift -o build/test-monitor
build/test-monitor
swiftc -swift-version 5 -O -warnings-as-errors src/LiveMetrics.swift tests/LiveMetricsTests.swift -o build/test-live
build/test-live
swiftc -swift-version 5 -O -warnings-as-errors src/Processing.swift tests/ProcessingTests.swift -o build/test-processing
build/test-processing
swiftc -swift-version 5 -O -warnings-as-errors src/ProjectBackup.swift tests/ProjectBackupTests.swift -o build/test-backup
build/test-backup
swiftc -swift-version 5 -O -warnings-as-errors src/{LiveMetrics,PerformanceHistory}.swift tests/PerformanceHistoryTests.swift -o build/test-performance
build/test-performance
swiftc -swift-version 5 -O -warnings-as-errors src/{Metrics,ScanQuality}.swift tests/ScanQualityTests.swift -o build/test-quality
build/test-quality
swiftc -swift-version 5 -O -warnings-as-errors src/Metrics.swift tests/SpeckleTests.swift -o build/test-speckle
build/test-speckle
swiftc -swift-version 5 -O -warnings-as-errors src/{Device,Metrics,Runtime,Install,Diagnostics}.swift tests/DiagnosticsTests.swift -o build/test-diagnostics
build/test-diagnostics
swiftc -swift-version 5 -O -warnings-as-errors src/Reconnect.swift tests/ReconnectTests.swift -o build/test-reconnect
build/test-reconnect
swiftc -swift-version 5 -O -warnings-as-errors src/{Metrics,Device}.swift tests/DeviceTests.swift -o build/test-device
build/test-device
swiftc -swift-version 5 -O -warnings-as-errors src/ScanProtection.swift tests/ScanProtectionTests.swift -o build/test-protection
build/test-protection
swiftc -swift-version 5 -O -warnings-as-errors src/LinkEvidence.swift tests/LinkEvidenceTests.swift -o build/test-link-evidence
build/test-link-evidence
swiftc -swift-version 5 -O -warnings-as-errors src/{Metrics,Device,Runtime,Install,Diagnostics,LinkEvidence,WirelessTraffic,ConnectionJournal}.swift tests/ConnectionJournalTests.swift -o build/test-journal
build/test-journal
swiftc -swift-version 5 -O -warnings-as-errors src/{Metrics,Device,Runtime,Install,Diagnostics,LinkEvidence,WirelessTraffic,ConnectionJournal,Compatibility,ClientShelf}.swift tests/CompatibilityTests.swift -o build/test-compatibility
build/test-compatibility
swiftc -swift-version 5 -O -warnings-as-errors src/WiFiActivity.swift tests/WiFiActivityTests.swift -o build/test-wifi-activity
build/test-wifi-activity
swiftc -swift-version 5 -O -warnings-as-errors src/WirelessTraffic.swift tests/WirelessTrafficTests.swift -o build/test-wireless-traffic
build/test-wireless-traffic
if [[ -n "${S1_MACPORT_SOURCE:-}" ]]; then
    ./bridge/wireless/test.sh "$S1_MACPORT_SOURCE"
    ./bridge/wireless/host/test.sh "$S1_MACPORT_SOURCE"
fi
swiftc -swift-version 5 -O -warnings-as-errors src/{Metrics,Infrared,ScanRounds}.swift tests/InfraredTests.swift -o build/test-infrared
build/test-infrared
swiftc -swift-version 5 -O -warnings-as-errors src/{Metrics,Infrared,ScreenSync}.swift tests/ScreenSyncTests.swift -o build/test-screen
build/test-screen
sdk=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk
[[ -d "$sdk" ]] || sdk=$(xcrun --sdk macosx --show-sdk-path)
swiftc -sdk "$sdk" -swift-version 5 -O -warnings-as-errors src/{Metrics,Infrared,ScreenSync,ScanNotice}.swift tests/ScanNoticeTests.swift -o build/test-notice
build/test-notice
swiftc -swift-version 5 -O -warnings-as-errors src/{Metrics,Infrared,ScanRounds}.swift tests/ScanRoundsTests.swift -o build/test-rounds
build/test-rounds
swiftc -swift-version 5 -O -warnings-as-errors src/{Metrics,ScanMonitor,Infrared,PausedScan,ProjectBackup}.swift tests/PausedScanTests.swift -o build/test-paused
build/test-paused
./bridge/usb/test.sh
./bridge/usb/trace/test.sh
python3 -B scripts/test_release.py
./bridge/bench.sh
./bridge/kernel_hint_test.sh > build/kernel-hint.csv
echo "PASS PTX layouts, kernel selection and batched launches"
./bridge/contiguous-test.sh
./bridge/ipc_writev_test.sh
python3 -B tests/test_scan_windows.py
python3 -B tests/test_live_profile.py
python3 -B tests/test_scan_trials.py
python3 -B tests/test_model_trials.py
python3 -B tests/test_texture_lab.py
python3 -B tests/test_hybrid_trials.py
