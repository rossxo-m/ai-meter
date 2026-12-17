#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/module-cache
# Desktop-only, synthetic stress measurement; optimized like the shipped app.
xcrun swiftc -swift-version 5 -whole-module-optimization -O -parse-as-library -D METER_TESTS \
  -target arm64-apple-macosx13.0 -module-cache-path .build/module-cache \
  Sources/*.swift Tests/SyntheticDayContext.swift Tests/ActivityPerformanceTests.swift -o .build/activity-performance-tests
.build/activity-performance-tests
