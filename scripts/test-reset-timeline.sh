#!/bin/bash
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_DIR"
mkdir -p .build/module-cache
xcrun swiftc -swift-version 5 -parse-as-library -D METER_TESTS -target arm64-apple-macosx13.0 \
  -module-cache-path .build/module-cache Sources/UsageSnapshot.swift Sources/Provider.swift Sources/PlanYield.swift \
  Sources/Activity.swift Sources/CodexAccounts.swift Sources/ComputeBudget.swift Sources/PromoFeed.swift Sources/UniversalReset.swift \
  Sources/Routing.swift Sources/BurnHistory.swift Sources/CadenceForecast.swift Sources/Alerts.swift \
  Sources/QuotaResetTimeline.swift Tests/ForecastAuditSupport.swift Tests/QuotaResetTimelineTests.swift \
  -o .build/reset-timeline-tests
.build/reset-timeline-tests
