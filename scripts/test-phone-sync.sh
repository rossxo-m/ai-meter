#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/module-cache
xcrun swiftc -whole-module-optimization -Onone -swift-version 5 -parse-as-library \
  -target arm64-apple-macosx14.0 -module-cache-path .build/module-cache \
  Sources/PhonePairingCode.swift Sources/PeerQuota.swift ios/Sources/MeterSnapshot.swift ios/Sources/DailyBurnCoverage.swift ios/Sources/PeerStore.swift \
  Tests/TypedPeerQuotaFixtures.swift ios/Tests/ClaudeIdentityCases.swift Tests/PhoneSyncTests.swift -o .build/phone-sync-tests
.build/phone-sync-tests "$@"
