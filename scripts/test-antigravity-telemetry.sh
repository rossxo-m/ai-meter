#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/test-core.sh
meter_compile_test .build/antigravity-telemetry-tests Tests/AntigravityTelemetryTests.swift
.build/antigravity-telemetry-tests
