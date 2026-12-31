#!/bin/bash
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_DIR"
mkdir -p .build/module-cache
OPTIMIZATION=-Onone
BINARY=.build/history-recovery-tests
# Real retained logs can be many GB. Stage with the app's optimized scanner, and
# support running the same synthetic regressions against that exact optimized binary.
if [[ "${1:-}" == "--stage" || "${1:-}" == "--optimized-tests" ]]; then
  OPTIMIZATION=-O
  BINARY=.build/history-recovery-stage
fi
if [[ "${1:-}" == "--optimized-tests" ]]; then shift; fi
xcrun swiftc -swift-version 5 -whole-module-optimization "$OPTIMIZATION" -parse-as-library -D METER_TESTS -target arm64-apple-macosx13.0 -module-cache-path .build/module-cache \
  Sources/UsageSnapshot.swift Sources/Provider.swift Sources/PlanYield.swift Sources/ClaudeClient.swift Sources/ProjectCategories.swift Sources/UserOverrides.swift Sources/CursorClient.swift \
  Sources/AntigravityClient.swift Sources/AntigravityAggregate.swift Sources/AntigravityCalibration.swift Sources/AntigravityTelemetry.swift Sources/CodexClient.swift Sources/Activity.swift Sources/ActivityCoverage.swift \
  Sources/CodexAccounts.swift Sources/UniversalReset.swift Sources/LocalLogScanner.swift Sources/AntigravityLogScanner.swift Tests/HistoryRecoveryTests.swift -o "$BINARY"
"$BINARY" "$@"
