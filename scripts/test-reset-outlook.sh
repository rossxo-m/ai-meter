#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/module-cache
xcrun swiftc -swift-version 5 -parse-as-library -D METER_TESTS -target arm64-apple-macosx13.0 \
  -module-cache-path .build/module-cache Sources/UsageSnapshot.swift Sources/Provider.swift Sources/PlanYield.swift \
  Sources/Activity.swift Sources/CodexAccounts.swift Sources/ComputeBudget.swift Sources/PromoFeed.swift Sources/UniversalReset.swift \
  Sources/Routing.swift Sources/BurnHistory.swift Sources/CadenceForecast.swift Sources/Alerts.swift \
  Sources/ResetOutlook.swift Tests/ForecastAuditSupport.swift Tests/ResetOutlookTests.swift \
  -o .build/reset-outlook-tests
.build/reset-outlook-tests
