#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p build
swiftc -swift-version 5 -O -warnings-as-errors src/Metrics.swift tests/MetricsTests.swift -o build/test-metrics
build/test-metrics
swiftc -swift-version 5 -O -warnings-as-errors src/{Device,Metrics,Runtime,Install}.swift tests/RuntimeTests.swift -o build/test-runtime
build/test-runtime
./bridge/bench.sh
