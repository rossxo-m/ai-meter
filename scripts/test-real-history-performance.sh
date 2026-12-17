#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/module-cache
# Explicit desktop-only retained-metadata measurement. Never run by test.sh or CI.
xcrun swiftc -swift-version 5 -whole-module-optimization -O -parse-as-library -D METER_TESTS \
  -target arm64-apple-macosx13.0 -module-cache-path .build/module-cache \
  Sources/*.swift Tests/RealHistoryPerformanceTests.swift -o .build/real-history-performance-tests
.build/real-history-performance-tests
