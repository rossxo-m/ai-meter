#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/test-core.sh
meter_compile_test .build/activity-granularity-tests Tests/ActivityGranularityTests.swift
.build/activity-granularity-tests
