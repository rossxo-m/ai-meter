#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/test-core.sh
flags=(-swift-version 5 -whole-module-optimization -Onone -parse-as-library -D METER_TESTS
  -target arm64-apple-macosx13.0 -module-cache-path .build/module-cache)
xcrun swiftc "${flags[@]}" Sources/UsageSnapshot.swift Sources/Provider.swift Sources/PlanYield.swift \
  Sources/Activity.swift Sources/CodexAccounts.swift Sources/ComputeBudget.swift Sources/PromoFeed.swift Sources/UniversalReset.swift \
  Sources/Routing.swift Sources/BurnHistory.swift Sources/CadenceForecast.swift Sources/Alerts.swift \
  Tests/ForecastAuditSupport.swift Tests/HistoryDisplayTests.swift -o .build/history-display-tests
.build/history-display-tests
xcrun swiftc "${flags[@]}" Sources/Activity.swift Sources/ActivityCoverage.swift Sources/ActivityDailyAxis.swift Sources/ActivityStore.swift Sources/UsageTracking.swift Sources/ProjectCategories.swift Sources/UserOverrides.swift \
  Sources/LocalLogScanner.swift Sources/AntigravityLogScanner.swift Sources/Provider.swift Sources/PlanYield.swift Sources/UsageSnapshot.swift Sources/CodexAccounts.swift \
  Sources/CodexClient.swift Sources/CursorClient.swift Sources/ClaudeClient.swift Sources/AntigravityClient.swift Sources/AntigravityAggregate.swift Sources/AntigravityCalibration.swift Sources/AntigravityTelemetry.swift \
  Sources/PlanValue.swift Sources/Routing.swift Sources/PromoFeed.swift Sources/UniversalReset.swift Sources/ComputeBudget.swift \
  Sources/PeerQuota.swift Sources/Sync.swift Sources/ReleaseInfo.swift Tests/IntervalCoverageTests.swift -o .build/interval-coverage-tests
.build/interval-coverage-tests
meter_compile_test .build/capacity-overview-tests Tests/CapacityOverviewTests.swift
.build/capacity-overview-tests

meter_compile_test .build/capacity-aggregate-tests Tests/CapacityAggregateTests.swift
.build/capacity-aggregate-tests

for suite in DeviceScope PeerHistoryParity ClaudeRootDiscovery CodexCredit; do
  meter_compile_test ".build/${suite}-tests" "Tests/${suite}Tests.swift"
  ".build/${suite}-tests"
done
