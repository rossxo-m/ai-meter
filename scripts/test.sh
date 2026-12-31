#!/bin/bash
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_DIR"

mkdir -p .build/module-cache

# Pre-build both MeterCore static libraries (-Onone and -O) once in parallel so
# the concurrent test scripts below never race to compile or overwrite them.
(source scripts/test-core.sh && meter_build_core) &
pid_core_onone=$!
(meter_core_optimization=-O && source scripts/test-core.sh && meter_build_core) &
pid_core_opt=$!
wait "$pid_core_onone"
wait "$pid_core_opt"

# Run independent offline test targets with bounded parallelism while buffering
# each target's output so logs never interleave.
python3 - <<'PY'
import concurrent.futures
import os
import subprocess
import sys

def env_jobs() -> int:
    raw = os.environ.get("AI_METER_TEST_JOBS", "").strip()
    if raw:
        try:
            return max(1, int(raw))
        except ValueError:
            pass
    return max(1, min(os.cpu_count() or 4, 8))

TASKS = [
    ("UpdateConfigTests.py", "python3 -m unittest discover -s Tests -p 'UpdateConfigTests.py'"),
    ("ModelCapabilitiesTests.py", "python3 -m unittest discover -s Tests -p 'ModelCapabilitiesTests.py'"),
    # Runner phase guards use mock commands; this is not native UI acceptance.
    ("NativeUIRunnerTests.py", "python3 -m unittest discover -s Tests -p 'NativeUIRunnerTests.py'"),
    (
        "usage-tests",
        "xcrun swiftc -swift-version 5 -whole-module-optimization -Onone -parse-as-library -D METER_TESTS -module-cache-path .build/module-cache "
        "Sources/UsageSnapshot.swift Tests/UsageSnapshotTests.swift -o .build/usage-tests && .build/usage-tests",
    ),
    (
        "client-tests",
        "xcrun swiftc -swift-version 5 -whole-module-optimization -Onone -parse-as-library -D METER_TESTS -module-cache-path .build/module-cache "
        "Sources/CodexClient.swift Tests/CodexClientTests.swift -o .build/client-tests && .build/client-tests",
    ),
    (
        "budget-tests",
        "xcrun swiftc -swift-version 5 -whole-module-optimization -Onone -parse-as-library -D METER_TESTS -module-cache-path .build/module-cache "
        "Sources/UsageSnapshot.swift Sources/ComputeBudget.swift Tests/ComputeBudgetTests.swift -o .build/budget-tests && .build/budget-tests",
    ),
    (
        "dock-style-tests",
        "xcrun swiftc -swift-version 5 -whole-module-optimization -Onone -parse-as-library -D METER_TESTS -module-cache-path .build/module-cache "
        "Sources/UsageSnapshot.swift Sources/DockStyle.swift Tests/DockStyleTests.swift -o .build/dock-style-tests && .build/dock-style-tests",
    ),
    (
        "placement-tests",
        "xcrun swiftc -swift-version 5 -whole-module-optimization -Onone -parse-as-library -D METER_TESTS -module-cache-path .build/module-cache "
        "Sources/PanelPlacement.swift Tests/PanelPlacementTests.swift -o .build/placement-tests && .build/placement-tests",
    ),
    (
        "release-info-tests",
        "xcrun swiftc -swift-version 5 -whole-module-optimization -Onone -parse-as-library -D METER_TESTS -module-cache-path .build/module-cache "
        "Sources/ReleaseInfo.swift Tests/ReleaseInfoTests.swift -o .build/release-info-tests && .build/release-info-tests",
    ),
    (
        "release-checker-tests",
        "xcrun swiftc -swift-version 5 -whole-module-optimization -Onone -parse-as-library -D METER_TESTS -module-cache-path .build/module-cache "
        "Sources/ReleaseInfo.swift Sources/ReleaseChecker.swift Sources/SparkleInstaller.swift Tests/ReleaseCheckerTests.swift -o .build/release-checker-tests && .build/release-checker-tests",
    ),
    (
        "reset-feed-tests",
        "xcrun swiftc -swift-version 5 -whole-module-optimization -Onone -parse-as-library -D METER_TESTS -module-cache-path .build/module-cache "
        "Sources/ReleaseInfo.swift Sources/ResetAnnouncements.swift Tests/ResetFeedTests.swift -o .build/reset-feed-tests && .build/reset-feed-tests",
    ),
    (
        "reset-read-tests",
        "xcrun swiftc -swift-version 5 -whole-module-optimization -Onone -parse-as-library -D METER_TESTS -module-cache-path .build/module-cache "
        "Sources/ReleaseInfo.swift Sources/ResetAnnouncements.swift Tests/ResetReadStateTests.swift -o .build/reset-read-tests && .build/reset-read-tests",
    ),
    (
        "provider-tests",
        "(source scripts/test-core.sh && meter_compile_test .build/provider-tests Tests/SyntheticDayContext.swift Tests/ProviderTests.swift) && .build/provider-tests",
    ),
    ("test-strip-state.sh", "./scripts/test-strip-state.sh"),
    ("test-claude-cooldown.sh", "./scripts/test-claude-cooldown.sh"),
    ("test-provider-resilience.sh", "./scripts/test-provider-resilience.sh"),
    ("test-claude-switch.sh", "./scripts/test-claude-switch.sh"),
    ("test-cursor-identity.sh", "./scripts/test-cursor-identity.sh"),
    ("test-codex-identity.sh", "./scripts/test-codex-identity.sh"),
    ("test-codex-accounting.sh", "./scripts/test-codex-accounting.sh"),
    ("test-antigravity-headline.sh", "./scripts/test-antigravity-headline.sh"),
    ("test-antigravity-aggregate.sh", "./scripts/test-antigravity-aggregate.sh"),
    ("test-antigravity-calibration.sh", "./scripts/test-antigravity-calibration.sh"),
    ("test-antigravity-telemetry.sh", "./scripts/test-antigravity-telemetry.sh"),
    ("test-antigravity-log-scanner.sh", "./scripts/test-antigravity-log-scanner.sh"),
    ("test-plan-yield.sh", "./scripts/test-plan-yield.sh"),
    ("test-plan-telemetry.sh", "./scripts/test-plan-telemetry.sh"),
    ("test-plan-telemetry-setup.sh", "./scripts/test-plan-telemetry-setup.sh"),
    ("test-cursor-plan-calibration.sh", "./scripts/test-cursor-plan-calibration.sh"),
    ("test-plan-yield-integration.sh", "./scripts/test-plan-yield-integration.sh"),
    ("test-antigravity-accounts.sh", "./scripts/test-antigravity-accounts.sh"),
    ("test-peer-health-routing.sh", "./scripts/test-peer-health-routing.sh"),
    ("test-wire-calendar.sh", "./scripts/test-wire-calendar.sh"),
    ("test-activity-sparse-axis.sh", "./scripts/test-activity-sparse-axis.sh"),
    ("test-phone-sync.sh", "./scripts/test-phone-sync.sh"),
    ("test-phone-pairing.sh", "./scripts/test-phone-pairing.sh"),
    ("test-activity-replacement.sh", "./scripts/test-activity-replacement.sh"),
    ("test-activity-lifetime.sh", "./scripts/test-activity-lifetime.sh"),
    ("test-activity-clock.sh", "./scripts/test-activity-clock.sh"),
    ("test-day-provenance.sh", "./scripts/test-day-provenance.sh"),
    ("test-history-recovery.sh", "./scripts/test-history-recovery.sh"),
    ("test-checkpoint-reuse.sh", "./scripts/test-checkpoint-reuse.sh"),
    ("test-forecast-audit.sh", "./scripts/test-forecast-audit.sh"),
    ("test-burn-persistence.sh", "./scripts/test-burn-persistence.sh"),
    ("test-quota-archive.sh", "./scripts/test-quota-archive.sh"),
    ("test-quota-log-recovery.sh", "./scripts/test-quota-log-recovery.sh"),
    ("test-historical-quota-estimate.sh", "./scripts/test-historical-quota-estimate.sh"),
    ("test-burn-hydration.sh", "./scripts/test-burn-hydration.sh"),
    ("test-coverage-audit.sh", "./scripts/test-coverage-audit.sh"),
    ("test-trajectory-continuity.sh", "./scripts/test-trajectory-continuity.sh"),
    ("test-forecast-continuation.sh", "./scripts/test-forecast-continuation.sh"),
    ("test-attribution-reconciliation.sh", "./scripts/test-attribution-reconciliation.sh"),
    ("test-data-attribution.sh", "./scripts/test-data-attribution.sh"),
    ("test-pricing-provenance.sh", "./scripts/test-pricing-provenance.sh"),
    ("test-desktop-peer-headline.sh", "./scripts/test-desktop-peer-headline.sh"),
    ("test-desktop-plan-usage.sh", "./scripts/test-desktop-plan-usage.sh"),
    ("test-sign-in-setup.sh", "./scripts/test-sign-in-setup.sh"),
    ("test-activity-range.sh", "./scripts/test-activity-range.sh"),
    ("test-activity-ranking.sh", "./scripts/test-activity-ranking.sh"),
    ("test-activity-granularity.sh", "./scripts/test-activity-granularity.sh"),
    ("test-activity-timeline-cache.sh", "./scripts/test-activity-timeline-cache.sh"),
    ("test-project-categories.sh", "./scripts/test-project-categories.sh"),
    ("test-claude-roots.sh", "./scripts/test-claude-roots.sh"),
    ("test-visible-history.sh", "./scripts/test-visible-history.sh"),
    ("test-reset-timeline.sh", "./scripts/test-reset-timeline.sh"),
    ("test-reset-outlook.sh", "./scripts/test-reset-outlook.sh"),
    ("test-account-planning.sh", "./scripts/test-account-planning.sh"),
    ("test-retained-resets.sh", "./scripts/test-retained-resets.sh"),
    ("test-universal-reset.sh", "./scripts/test-universal-reset.sh"),
    ("test-chart-resets.sh", "./scripts/test-chart-resets.sh"),
    ("recover-retained-details.sh --test", "./scripts/recover-retained-details.sh --test"),
    ("test-snapshot-clock.sh", "bash ./scripts/test-snapshot-clock.sh"),
    ("test-snapshot-assembly.sh", "./scripts/test-snapshot-assembly.sh"),
    ("test-cursor-activity-ownership.sh", "./scripts/test-cursor-activity-ownership.sh"),
    ("test-usage-tracking.sh", "./scripts/test-usage-tracking.sh"),
    ("test-account-privacy.sh", "./scripts/test-account-privacy.sh"),
]

def run_task(item):
    name, cmd = item
    proc = subprocess.run(
        ["bash", "-euo", "pipefail", "-c", cmd],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
    )
    return name, proc.returncode, proc.stdout

jobs = env_jobs()
failures = []
with concurrent.futures.ThreadPoolExecutor(max_workers=jobs) as pool:
    results = list(pool.map(run_task, TASKS))

for name, rc, output in results:
    if output:
        sys.stdout.write(output)
        if not output.endswith("\n"):
            sys.stdout.write("\n")
    if rc != 0:
        failures.append((name, rc))

sys.stdout.flush()
if failures:
    for name, rc in failures:
        sys.stderr.write(f"FAILED ({rc}): {name}\n")
    sys.exit(1)
PY

# Run the timing-sensitive snapshot performance benchmark serially on an idle CPU.
./scripts/test-snapshot-performance.sh
