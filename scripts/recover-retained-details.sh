#!/bin/bash
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_DIR"
mkdir -p .build/module-cache
TOOL_ARGUMENTS=(-D RETAINED_DETAIL_RECOVERY_TOOL scripts/recover-retained-details.swift)
BINARY=.build/recover-retained-details
OPTIMIZATION=-O
if [[ "${1:-}" == "--test" ]]; then
  shift
  TOOL_ARGUMENTS=(scripts/recover-retained-details.swift Tests/RetainedDetailRecoveryTests.swift)
  BINARY=.build/retained-detail-recovery-tests
  OPTIMIZATION=-Onone
fi
xcrun swiftc -swift-version 5 -whole-module-optimization "$OPTIMIZATION" -parse-as-library -D METER_TESTS \
  -target arm64-apple-macosx13.0 -module-cache-path .build/module-cache \
  Sources/UsageSnapshot.swift Sources/Provider.swift Sources/PlanYield.swift Sources/ClaudeClient.swift Sources/ProjectCategories.swift Sources/UserOverrides.swift Sources/CursorClient.swift \
  Sources/AntigravityClient.swift Sources/AntigravityAggregate.swift Sources/AntigravityCalibration.swift Sources/AntigravityTelemetry.swift Sources/CodexClient.swift Sources/Activity.swift Sources/ActivityCoverage.swift \
  Sources/CodexAccounts.swift Sources/UniversalReset.swift Sources/LocalLogScanner.swift Sources/AntigravityLogScanner.swift "${TOOL_ARGUMENTS[@]}" -o "$BINARY"
"$BINARY" "$@"
