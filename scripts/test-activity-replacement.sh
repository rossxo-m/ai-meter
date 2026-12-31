#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/module-cache
sources=(Sources/Activity.swift Sources/ActivityCoverage.swift Sources/ActivityDailyAxis.swift Sources/ActivityStore.swift Sources/UsageTracking.swift Sources/ProjectCategories.swift Sources/UserOverrides.swift Sources/LocalLogScanner.swift Sources/AntigravityLogScanner.swift
  Sources/Provider.swift Sources/PlanYield.swift Sources/UsageSnapshot.swift Sources/CodexAccounts.swift Sources/CodexClient.swift
  Sources/CursorClient.swift Sources/ClaudeClient.swift Sources/AntigravityClient.swift Sources/AntigravityAggregate.swift Sources/AntigravityCalibration.swift Sources/AntigravityTelemetry.swift Sources/PlanValue.swift
  Sources/Routing.swift Sources/PromoFeed.swift Sources/UniversalReset.swift Sources/ComputeBudget.swift Sources/PeerQuota.swift Sources/Sync.swift Sources/ReleaseInfo.swift)
xcrun swiftc -whole-module-optimization -Onone -swift-version 5 -parse-as-library -D METER_TESTS \
  -target arm64-apple-macosx13.0 -module-cache-path .build/module-cache \
  "${sources[@]}" Tests/ActivityReplacementTests.swift -o .build/activity-replacement-tests
for zone in UTC America/New_York Asia/Tokyo Asia/Kathmandu America/St_Johns Australia/Lord_Howe; do
  TZ="$zone" .build/activity-replacement-tests
done
