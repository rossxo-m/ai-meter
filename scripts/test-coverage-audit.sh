#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/module-cache
sources=(Sources/Activity.swift Sources/ActivityCoverage.swift Sources/ActivityDailyAxis.swift Sources/ActivityStore.swift Sources/UsageTracking.swift Sources/ProjectCategories.swift Sources/UserOverrides.swift Sources/LocalLogScanner.swift Sources/AntigravityLogScanner.swift
  Sources/Provider.swift Sources/PlanYield.swift Sources/UsageSnapshot.swift Sources/CodexAccounts.swift Sources/CodexClient.swift
  Sources/CursorClient.swift Sources/ClaudeClient.swift Sources/AntigravityClient.swift Sources/AntigravityAggregate.swift Sources/AntigravityCalibration.swift Sources/AntigravityTelemetry.swift Sources/PlanValue.swift
  Sources/Routing.swift Sources/PromoFeed.swift Sources/UniversalReset.swift Sources/ComputeBudget.swift Sources/PeerQuota.swift Sources/Sync.swift Sources/ReleaseInfo.swift)
flags=(-D COVERAGE_CORE_TESTS)
if [[ "${1:-}" == --full-ui ]]; then sources=(Sources/*.swift); flags=(-D COVERAGE_FULL_UI_TESTS); fi
xcrun swiftc -whole-module-optimization -Onone -swift-version 5 -parse-as-library -D METER_TESTS "${flags[@]}" \
  -target arm64-apple-macosx13.0 -module-cache-path .build/module-cache \
  "${sources[@]}" Tests/SyntheticDayContext.swift Tests/CoverageAuditTests.swift -o .build/coverage-audit-tests
.build/coverage-audit-tests
for test in windows/ui/*.test.cjs; do
  node "$test"
done
