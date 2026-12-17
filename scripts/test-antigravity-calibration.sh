#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/test-core.sh
meter_compile_test .build/antigravity-calibration-tests Tests/AntigravityCalibrationTests.swift
.build/antigravity-calibration-tests "$@"
