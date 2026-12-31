#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/module-cache
xcrun swiftc -swift-version 5 -whole-module-optimization -Onone -parse-as-library -D METER_TESTS \
  -target arm64-apple-macosx13.0 -module-cache-path .build/module-cache \
  Sources/UsageSnapshot.swift Sources/Provider.swift Sources/PlanYield.swift Sources/ClaudeClient.swift Sources/ProjectCategories.swift \
  Sources/UserOverrides.swift Sources/CursorClient.swift Sources/AntigravityClient.swift Sources/AntigravityAggregate.swift Sources/AntigravityCalibration.swift Sources/AntigravityTelemetry.swift Sources/CodexClient.swift \
  Sources/Activity.swift Sources/ActivityCoverage.swift Sources/CodexAccounts.swift Sources/UniversalReset.swift Sources/LocalLogScanner.swift Sources/AntigravityLogScanner.swift \
  Tests/CheckpointReuseTests.swift -o .build/checkpoint-reuse-tests
.build/checkpoint-reuse-tests "$@"
