#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/test-core.sh
meter_compile_test .build/antigravity-log-scanner-tests Tests/AntigravityLogScannerTests.swift
.build/antigravity-log-scanner-tests
