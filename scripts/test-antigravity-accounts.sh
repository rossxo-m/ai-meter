#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/test-core.sh
meter_compile_test .build/antigravity-accounts-tests Tests/AntigravityAccountsTests.swift
.build/antigravity-accounts-tests
if [[ "${1:-}" == "--render" ]]; then
  meter_compile_test .build/antigravity-accounts-ui-tests Tests/AntigravityAccountsUITests.swift
  .build/antigravity-accounts-ui-tests
fi
