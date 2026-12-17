#!/bin/bash
set -euo pipefail
meter_project_dir="$(cd "$(dirname "$0")/.." && pwd)"
cd "$meter_project_dir"
if [[ $# -gt 1 ]]; then
  echo 'Usage: scripts/test-ui.sh [--compile-only|--run-compiled]' >&2
  exit 2
fi
case "${1:-}" in
  '') meter_ui_phase=both ;;
  --compile-only) meter_ui_phase=compile ;;
  --run-compiled) meter_ui_phase=run ;;
  *) echo 'Usage: scripts/test-ui.sh [--compile-only|--run-compiled]' >&2; exit 2 ;;
esac
mkdir -p .build/module-cache
source scripts/test-core.sh
meter_inputs=$(mktemp .build/native-ui-inputs.XXXXXX)
meter_binaries=$(mktemp .build/native-ui-binaries.XXXXXX)
trap 'rm -f "$meter_inputs" "$meter_binaries"' EXIT
write_inputs() {
  xcrun swiftc --version
  shasum -a 256 Sources/*.swift Tests/*.swift scripts/test-ui.sh scripts/test-core.sh scripts/test-activity-chart-ui.sh \
    Resources/OpenAI.svg .build/OpenAI.png docs/model-capabilities.json
}
if [[ "$meter_ui_phase" != run ]]; then
  rm -f .build/native-ui-inputs.txt .build/native-ui-binaries.sha256
  # Standalone executables load this synthetic logo from .build.
  sips -s format png -z 128 128 Resources/OpenAI.svg --out .build/OpenAI.png >/dev/null
  write_inputs > "$meter_inputs"
fi
meter_ui_tests=()
compile_test() {
  local meter_name=$1
  shift
  meter_ui_tests+=("$meter_name")
  [[ "$meter_ui_phase" != run ]] || return 0
  xcrun swiftc -swift-version 5 -whole-module-optimization -Onone -parse-as-library \
    -target arm64-apple-macosx13.0 -module-cache-path .build/module-cache "$@" -o ".build/$meter_name"
}
compile_full_test() {
  local meter_name=$1
  shift
  meter_ui_tests+=("$meter_name")
  [[ "$meter_ui_phase" != run ]] || return 0
  meter_compile_test ".build/$meter_name" "$@"
}
compile_test status-panel-tests Sources/PanelPlacement.swift Sources/StatusPanel.swift Tests/StatusPanelTests.swift
compile_full_test meter-settings-tests Tests/MeterSettingsTests.swift
compile_full_test panel-density-tests Tests/SyntheticDayContext.swift Tests/PanelDensityTests.swift
compile_test hover-details-tests -D METER_TESTS Sources/HoverDetails.swift Tests/HoverDetailsTests.swift
compile_full_test meter-panel-tests Tests/SyntheticDayContext.swift Tests/MeterPanelTests.swift
compile_full_test quota-archive-ui-tests Tests/QuotaArchiveUITests.swift
compile_full_test historical-quota-ui-tests Tests/HistoricalQuotaUITests.swift
compile_full_test capacity-graphs-ui-tests Tests/CapacityGraphsUITests.swift
compile_full_test device-history-ui-tests Tests/DeviceHistoryUITests.swift
compile_full_test top-dock-hover-tests Tests/TopDockHoverTests.swift
compile_full_test activity-chart-ui-tests Tests/SyntheticDayContext.swift Tests/ActivityChartUITests.swift \
  Tests/ActivityInspectorUITests.swift Tests/ActivityHeatmapNativeUITests.swift
compile_full_test account-planning-ui-tests Tests/AccountPlanningUITests.swift
compile_full_test cursor-accounts-ui-tests Tests/CursorAccountsUITests.swift
compile_full_test usage-tracking-ui-tests Tests/UsageTrackingUITests.swift
compile_full_test antigravity-accounts-ui-tests Tests/AntigravityAccountsUITests.swift
compile_full_test retained-reset-ui-tests Tests/RetainedResetUITests.swift
compile_full_test burn-hydration-ui-tests Tests/BurnHydrationUITests.swift
if [[ "$meter_ui_phase" != run ]]; then
  write_inputs > "$meter_binaries"
  cmp -s "$meter_inputs" "$meter_binaries" || {
    echo 'Native test inputs changed during compilation; compile again.' >&2; exit 1;
  }
  for meter_test in "${meter_ui_tests[@]}"; do shasum -a 256 ".build/$meter_test"; done > "$meter_binaries"
  mv "$meter_inputs" .build/native-ui-inputs.txt
  mv "$meter_binaries" .build/native-ui-binaries.sha256
  if [[ "$meter_ui_phase" == compile ]]; then
    echo "Compiled ${#meter_ui_tests[@]} native test executables; UI tests have not run."
    exit 0
  fi
fi
# Reject stale or altered binaries before any native test opens a window.
if [[ ! -s .build/native-ui-inputs.txt || ! -s .build/native-ui-binaries.sha256 ]]; then
  echo 'Native tests are not compiled; run --compile-only first.' >&2
  exit 1
fi
write_inputs > "$meter_inputs"
for meter_test in "${meter_ui_tests[@]}"; do shasum -a 256 ".build/$meter_test"; done > "$meter_binaries"
if ! cmp -s "$meter_inputs" .build/native-ui-inputs.txt || \
   ! cmp -s "$meter_binaries" .build/native-ui-binaries.sha256; then
  echo 'Native test inputs or binaries changed; run --compile-only first.' >&2
  exit 1
fi
# Requires an unlocked macOS desktop; all windows and preferences are synthetic.
for meter_test in "${meter_ui_tests[@]}"; do ".build/$meter_test"; done
