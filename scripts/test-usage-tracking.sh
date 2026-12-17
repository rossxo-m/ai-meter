#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/test-core.sh
meter_compile_test .build/usage-tracking-tests Tests/UsageTrackingTests.swift
.build/usage-tracking-tests
