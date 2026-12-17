#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/test-core.sh
meter_compile_test .build/cursor-plan-calibration-tests Tests/CursorPlanCalibrationTests.swift
.build/cursor-plan-calibration-tests
