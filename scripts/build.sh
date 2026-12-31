#!/bin/bash
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_DIR"
if [[ "${AI_METER_LOCAL_BUILD:-}" == 1 ]]; then
  python3 scripts/check-update-config.py --local-development
else
  python3 scripts/check-update-config.py
fi
./scripts/fetch-sparkle.sh
SPARKLE_DIR="$PROJECT_DIR/.build/sparkle-2.10.0"
VERSION=$(cat "$PROJECT_DIR/VERSION")
if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  printf '%s\n' 'VERSION must contain a version such as 0.3.1.' >&2
  exit 1
fi
# Record provenance outside the version number so local builds remain distinguishable.
SOURCE_COMMIT=$(git rev-parse --verify HEAD 2>/dev/null || true)
[[ "$SOURCE_COMMIT" =~ ^[0-9a-f]{40}$ ]] || SOURCE_COMMIT=unknown
SOURCE_DIRTY=unknown
if [[ "$SOURCE_COMMIT" != unknown ]]; then
  if [[ -z "$(git status --porcelain --untracked-files=no)" ]]; then SOURCE_DIRTY=false; else SOURCE_DIRTY=true; fi
fi
BUILD_TIMESTAMP=$(date -u +%Y-%m-%dT%H:%M:%SZ)
BUILD_DIR="$PROJECT_DIR/.build"
APP_DIR="$BUILD_DIR/AI Meter.app"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources" "$BUILD_DIR/module-cache"
xcrun swiftc -swift-version 5 -O -whole-module-optimization -parse-as-library -target arm64-apple-macosx13.0 \
  -module-cache-path "$BUILD_DIR/module-cache" \
  Sources/BuildInfo.swift Sources/UsageSnapshot.swift Sources/ActivityCoverage.swift Sources/Activity.swift Sources/ProjectCategories.swift Sources/UserOverrides.swift Sources/LocalLogScanner.swift Sources/AntigravityLogScanner.swift Sources/Provider.swift Sources/PlanYield.swift Sources/ClaudeClient.swift Sources/CursorClient.swift Sources/AntigravityClient.swift Sources/AntigravityAccounts.swift Sources/AntigravityAggregate.swift Sources/AntigravityCalibration.swift Sources/AntigravityTelemetry.swift Sources/AntigravityCalibrationSettings.swift Sources/PlanTelemetry.swift Sources/PlanTelemetryServer.swift Sources/PlanTelemetrySetup.swift Sources/PlanYieldView.swift Sources/CursorPlanCalibration.swift Sources/CodexAccounts.swift Sources/CursorAccounts.swift Sources/ActivityDailyAxis.swift Sources/ActivityStore.swift Sources/UsageTracking.swift Sources/AccountPrivacy.swift Sources/UsageTrackingView.swift Sources/SignInRenewal.swift Sources/HoverDetails.swift Sources/CapacityOverview.swift Sources/CapacityAggregate.swift Sources/AccountClassificationStore.swift Sources/AccountPlanningModel.swift Sources/AccountPlanningController.swift Sources/AccountPlanningView.swift Sources/AccountPlanningDetails.swift Sources/ActivityView.swift Sources/ActivityChart.swift Sources/ActivityVirtualHeatmap.swift Sources/PromoFeed.swift Sources/UniversalReset.swift Sources/OfficialUpdates.swift Sources/OfficialUpdatesView.swift Sources/Snapshot.swift Sources/TopDock.swift Sources/DockAccountsHover.swift Sources/DockStyle.swift Sources/Routing.swift Sources/Guidance.swift Sources/GuidanceView.swift Sources/PeerQuota.swift Sources/PeerQuotaView.swift Sources/Sync.swift Sources/PhonePairingCode.swift Sources/PhonePairingSetup.swift Sources/PhonePairingView.swift Sources/BurnHistory.swift Sources/QuotaArchive.swift Sources/QuotaArchiveView.swift Sources/QuotaLogRecovery.swift Sources/HistoricalQuotaEstimate.swift Sources/HistoricalQuotaView.swift Sources/CadenceForecast.swift Sources/QuotaResetTimeline.swift Sources/ChartResets.swift Sources/ResetOutlook.swift Sources/ResetViews.swift Sources/RetainedReset.swift Sources/BurnView.swift Sources/PlanValue.swift Sources/Alerts.swift Sources/ProviderGlyph.swift Sources/ComputeBudget.swift Sources/CodexClient.swift Sources/PanelPlacement.swift Sources/PanelDensity.swift Sources/StatusPanel.swift Sources/StatusIndicator.swift Sources/StripState.swift Sources/ReleaseInfo.swift Sources/ReleaseChecker.swift Sources/SparkleInstaller.swift Sources/LoginPreference.swift Sources/MeterSettings.swift Sources/ResetAnnouncements.swift Sources/PanelRender.swift Sources/App.swift \
  -F "$SPARKLE_DIR" -framework Sparkle -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
  -o "$APP_DIR/Contents/MacOS/AIMeter"
mkdir -p "$APP_DIR/Contents/Frameworks"
ditto "$SPARKLE_DIR/Sparkle.framework" "$APP_DIR/Contents/Frameworks/Sparkle.framework"
cp "$SPARKLE_DIR/LICENSE" "$APP_DIR/Contents/Resources/Sparkle-LICENSE"
xcrun swift -module-cache-path "$BUILD_DIR/module-cache" scripts/make-icon.swift "$BUILD_DIR/AppIcon.iconset"
iconutil -c icns "$BUILD_DIR/AppIcon.iconset" -o "$APP_DIR/Contents/Resources/AppIcon.icns"
sips -s format png -z 128 128 Resources/OpenAI.svg --out "$APP_DIR/Contents/Resources/OpenAI.png" >/dev/null
[[ -f docs/model-capabilities.json ]] && cp docs/model-capabilities.json "$APP_DIR/Contents/Resources/model-capabilities.json"
for baseline in docs/catalog-baselines/*.json; do
  cp "$baseline" "$APP_DIR/Contents/Resources/catalog-seed-$(basename "$baseline")"
done
cat > "$APP_DIR/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>AIMeter</string>
  <key>CFBundleIdentifier</key><string>io.github.rossxo-m.ai-meter</string>
  <key>CFBundleName</key><string>AI Meter</string>
  <key>CFBundleDisplayName</key><string>AI Meter</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleLocalizations</key><array><string>en</string></array>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>AIMeterSourceCommit</key><string>$SOURCE_COMMIT</string>
  <key>AIMeterSourceDirty</key><string>$SOURCE_DIRTY</string>
  <key>AIMeterBuiltAt</key><string>$BUILD_TIMESTAMP</string>
  <key>AIMeterBuildProfile</key><string>release</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>SUFeedURL</key><string>https://github.com/rossxo-m/ai-meter/releases/latest/download/appcast.xml</string>
  <key>SUPublicEDKey</key><string>$(cat Resources/Sparkle-public-key.txt)</string>
  <key>SURequireSignedFeed</key><true/>
  <key>SUVerifyUpdateBeforeExtraction</key><true/>
  <key>SUEnableAutomaticChecks</key><false/>
  <key>SUAutomaticallyUpdate</key><false/>
  <key>SUAllowsAutomaticUpdates</key><false/>
  <key>SUShowReleaseNotes</key><false/>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <!-- Authenticated peer snapshots travel inside the encrypted Tailscale network.
       macOS 14+ requires an explicit ATS exception for IP-address HTTP endpoints. -->
  <key>NSAppTransportSecurity</key><dict>
    <key>NSExceptionDomains</key><dict>
      <key>100.64.0.0/10</key><dict>
        <key>NSExceptionAllowsInsecureHTTPLoads</key><true/>
      </dict>
    </dict>
  </dict>
</dict></plist>
PLIST
codesign --force --sign - "$APP_DIR"
printf '%s\n' "$APP_DIR"
