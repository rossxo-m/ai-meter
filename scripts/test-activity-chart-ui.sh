#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/module-cache
# Requires a logged-in macOS desktop; all rendered history and preferences are synthetic.
xcrun swiftc -swift-version 5 -whole-module-optimization -Onone -parse-as-library -D METER_TESTS \
  -target arm64-apple-macosx13.0 -module-cache-path .build/module-cache \
  Sources/*.swift Tests/SyntheticDayContext.swift Tests/ActivityChartUITests.swift Tests/ActivityInspectorUITests.swift Tests/ActivityHeatmapNativeUITests.swift -o .build/activity-chart-ui-tests
.build/activity-chart-ui-tests "$@"
