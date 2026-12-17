#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/module-cache
xcrun swiftc -whole-module-optimization -Onone -swift-version 5 -parse-as-library \
  -D METER_TESTS -D PLAN_TELEMETRY_SETUP_TESTS \
  -target arm64-apple-macosx13.0 -module-cache-path .build/module-cache \
  Sources/PlanTelemetrySetup.swift Tests/PlanTelemetrySetupTests.swift -o .build/plan-telemetry-setup-tests
.build/plan-telemetry-setup-tests
