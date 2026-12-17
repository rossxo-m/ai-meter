#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/module-cache
xcrun swiftc -whole-module-optimization -Onone -swift-version 5 -parse-as-library \
  -target arm64-apple-macosx13.0 -module-cache-path .build/module-cache \
  Sources/PhonePairingCode.swift Sources/PhonePairingSetup.swift Tests/PhonePairingTests.swift \
  -o .build/phone-pairing-tests
.build/phone-pairing-tests
