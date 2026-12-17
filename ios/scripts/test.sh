#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

# Set IOS_SIMULATOR_UDID to use an explicitly selected test device locally.
# Otherwise create an isolated simulator, leaving existing devices untouched.
simulator_id=${IOS_SIMULATOR_UDID:-}
created_simulator=0
if [[ -z "$simulator_id" ]]; then
  selection=$(xcrun simctl list runtimes available -j | python3 -c '
import json, sys
runtimes = [r for r in json.load(sys.stdin)["runtimes"] if r.get("isAvailable") and r["identifier"].startswith("com.apple.CoreSimulator.SimRuntime.iOS-")]
if not runtimes: raise SystemExit("No available iOS Simulator runtime")
runtime = max(runtimes, key=lambda r: tuple(map(int, r["version"].split("."))))
phones = [d for d in runtime.get("supportedDeviceTypes", []) if d["name"].startswith("iPhone")]
if not phones: raise SystemExit("Selected iOS runtime has no compatible iPhone device type")
print(runtime["identifier"], phones[0]["identifier"])
')
  read -r runtime device_type <<< "$selection"
  simulator_id=$(xcrun simctl create "AI Meter CI ${GITHUB_RUN_ID:-local}-$$" "$device_type" "$runtime")
  created_simulator=1
fi
cleanup() {
  if [[ "$created_simulator" == 1 ]]; then
    xcrun simctl shutdown "$simulator_id" >/dev/null 2>&1 || true
    xcrun simctl delete "$simulator_id" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT
# A newly created simulator can report Booted before its first-boot services can
# launch the test host. Wait for readiness on our disposable device only.
if [[ "$created_simulator" == 1 ]]; then
  xcrun simctl bootstatus "$simulator_id" -b
fi
xcodegen generate
xcodebuild -project AIMeterPhone.xcodeproj -scheme AIMeterPhone \
  -destination "platform=iOS Simulator,id=$simulator_id" \
  -derivedDataPath ../.build/ios -resultBundlePath "../.build/ios-tests-$(date +%s).xcresult" \
  -jobs 2 -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=NO build test
