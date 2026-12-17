#!/bin/bash
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_DIR"
python3 -m unittest discover -s Tests -p 'UpdateConfigTests.py'
python3 -m unittest discover -s Tests -p 'ModelCapabilitiesTests.py'
# Runner phase guards use mock commands; this is not native UI acceptance.
python3 -m unittest discover -s Tests -p 'NativeUIRunnerTests.py'
mkdir -p .build/module-cache
xcrun swiftc -swift-version 5 -whole-module-optimization -Onone -parse-as-library -D METER_TESTS -module-cache-path .build/module-cache \
  Sources/UsageSnapshot.swift Tests/UsageSnapshotTests.swift -o .build/usage-tests
.build/usage-tests

xcrun swiftc -swift-version 5 -whole-module-optimization -Onone -parse-as-library -D METER_TESTS -module-cache-path .build/module-cache \
  Sources/CodexClient.swift Tests/CodexClientTests.swift -o .build/client-tests
.build/client-tests

xcrun swiftc -swift-version 5 -whole-module-optimization -Onone -parse-as-library -D METER_TESTS -module-cache-path .build/module-cache \
  Sources/UsageSnapshot.swift Sources/ComputeBudget.swift Tests/ComputeBudgetTests.swift -o .build/budget-tests
.build/budget-tests

xcrun swiftc -swift-version 5 -whole-module-optimization -Onone -parse-as-library -D METER_TESTS -module-cache-path .build/module-cache \
  Sources/UsageSnapshot.swift Sources/DockStyle.swift Tests/DockStyleTests.swift -o .build/dock-style-tests
.build/dock-style-tests

xcrun swiftc -swift-version 5 -whole-module-optimization -Onone -parse-as-library -D METER_TESTS -module-cache-path .build/module-cache \
  Sources/PanelPlacement.swift Tests/PanelPlacementTests.swift -o .build/placement-tests
.build/placement-tests

xcrun swiftc -swift-version 5 -whole-module-optimization -Onone -parse-as-library -D METER_TESTS -module-cache-path .build/module-cache \
  Sources/ReleaseInfo.swift Tests/ReleaseInfoTests.swift -o .build/release-info-tests
.build/release-info-tests

xcrun swiftc -swift-version 5 -whole-module-optimization -Onone -parse-as-library -D METER_TESTS -module-cache-path .build/module-cache \
  Sources/ReleaseInfo.swift Sources/ReleaseChecker.swift Sources/SparkleInstaller.swift Tests/ReleaseCheckerTests.swift -o .build/release-checker-tests
.build/release-checker-tests

xcrun swiftc -swift-version 5 -whole-module-optimization -Onone -parse-as-library -D METER_TESTS -module-cache-path .build/module-cache \
  Sources/ReleaseInfo.swift Sources/ResetAnnouncements.swift Tests/ResetFeedTests.swift -o .build/reset-feed-tests
.build/reset-feed-tests

xcrun swiftc -swift-version 5 -whole-module-optimization -Onone -parse-as-library -D METER_TESTS -module-cache-path .build/module-cache \
  Sources/ReleaseInfo.swift Sources/ResetAnnouncements.swift Tests/ResetReadStateTests.swift -o .build/reset-read-tests
.build/reset-read-tests

# The scripts below that link the whole app share one MeterCore build (scripts/test-core.sh).
(source scripts/test-core.sh && meter_compile_test .build/provider-tests Tests/SyntheticDayContext.swift Tests/ProviderTests.swift)
.build/provider-tests

./scripts/test-strip-state.sh

./scripts/test-claude-cooldown.sh
./scripts/test-provider-resilience.sh
./scripts/test-claude-switch.sh
./scripts/test-cursor-identity.sh
./scripts/test-codex-identity.sh
./scripts/test-codex-accounting.sh
./scripts/test-antigravity-headline.sh
./scripts/test-antigravity-aggregate.sh
./scripts/test-antigravity-calibration.sh
./scripts/test-antigravity-telemetry.sh
./scripts/test-plan-yield.sh
./scripts/test-plan-telemetry.sh
./scripts/test-plan-telemetry-setup.sh
./scripts/test-cursor-plan-calibration.sh
./scripts/test-plan-yield-integration.sh
./scripts/test-antigravity-accounts.sh
./scripts/test-peer-health-routing.sh
./scripts/test-wire-calendar.sh
./scripts/test-activity-sparse-axis.sh
./scripts/test-phone-sync.sh
./scripts/test-phone-pairing.sh
./scripts/test-activity-replacement.sh
./scripts/test-activity-lifetime.sh
./scripts/test-activity-clock.sh

./scripts/test-day-provenance.sh
./scripts/test-history-recovery.sh
./scripts/test-checkpoint-reuse.sh
./scripts/test-forecast-audit.sh
./scripts/test-burn-persistence.sh
./scripts/test-quota-archive.sh
./scripts/test-quota-log-recovery.sh
./scripts/test-historical-quota-estimate.sh
./scripts/test-burn-hydration.sh
./scripts/test-coverage-audit.sh

./scripts/test-trajectory-continuity.sh
./scripts/test-forecast-continuation.sh
./scripts/test-attribution-reconciliation.sh
./scripts/test-data-attribution.sh
./scripts/test-pricing-provenance.sh
./scripts/test-desktop-peer-headline.sh
./scripts/test-desktop-plan-usage.sh
./scripts/test-sign-in-setup.sh
./scripts/test-activity-range.sh
./scripts/test-activity-ranking.sh
./scripts/test-activity-granularity.sh
./scripts/test-activity-timeline-cache.sh
./scripts/test-project-categories.sh
./scripts/test-claude-roots.sh
./scripts/test-visible-history.sh
./scripts/test-reset-timeline.sh
./scripts/test-reset-outlook.sh
./scripts/test-account-planning.sh
./scripts/test-retained-resets.sh
./scripts/test-universal-reset.sh
./scripts/test-chart-resets.sh
./scripts/recover-retained-details.sh --test

./scripts/test-snapshot-performance.sh
bash ./scripts/test-snapshot-clock.sh

./scripts/test-snapshot-assembly.sh

./scripts/test-cursor-activity-ownership.sh

./scripts/test-usage-tracking.sh

./scripts/test-account-privacy.sh
