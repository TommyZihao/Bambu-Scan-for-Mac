#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p build
swiftc -swift-version 5 -O -warnings-as-errors src/Metrics.swift tests/MetricsTests.swift -o build/test-metrics
build/test-metrics
swiftc -swift-version 5 -O -warnings-as-errors src/{Device,Metrics,Runtime,Install}.swift tests/RuntimeTests.swift -o build/test-runtime
build/test-runtime
swiftc -swift-version 5 -O -warnings-as-errors src/{Metrics,ScanMonitor}.swift tests/ScanMonitorTests.swift -o build/test-monitor
build/test-monitor
swiftc -swift-version 5 -O -warnings-as-errors src/LiveMetrics.swift tests/LiveMetricsTests.swift -o build/test-live
build/test-live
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
./bridge/bench.sh
./bridge/contiguous-test.sh
./bridge/ipc_writev_test.sh
python3 -B tests/test_scan_windows.py
python3 -B tests/test_live_profile.py
