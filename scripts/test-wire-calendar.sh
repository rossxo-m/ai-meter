#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/module-cache
optimization=-Onone
if [[ "${1:-}" == "--benchmark" ]]; then optimization=-O; fi
xcrun swiftc -whole-module-optimization "$optimization" -swift-version 5 -parse-as-library \
  -target arm64-apple-macosx14.0 -module-cache-path .build/module-cache \
  Sources/PhonePairingCode.swift Sources/PeerQuota.swift ios/Sources/MeterSnapshot.swift ios/Sources/DailyBurnCoverage.swift ios/Sources/PeerStore.swift \
  Tests/WireCalendarTests.swift -o .build/wire-calendar-tests
.build/wire-calendar-tests "$@"
