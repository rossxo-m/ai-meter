#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/test-core.sh
meter_compile_test .build/activity-sparse-axis-tests Tests/SyntheticDayContext.swift Tests/ActivitySparseAxisTests.swift
.build/activity-sparse-axis-tests
