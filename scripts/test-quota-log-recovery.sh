#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/module-cache
xcrun swiftc -swift-version 5 -whole-module-optimization -Onone -parse-as-library \
    -module-cache-path .build/module-cache Sources/QuotaLogRecovery.swift Tests/QuotaLogRecoveryTests.swift \
    -o .build/quota-log-recovery-tests
.build/quota-log-recovery-tests
