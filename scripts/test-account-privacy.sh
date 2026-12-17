#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/test-core.sh
# Hide account emails: masking, workspace hiding and numbered Cursor labels shared with the Windows panel.
meter_compile_test .build/account-privacy-tests Tests/AccountPrivacyTests.swift
.build/account-privacy-tests
