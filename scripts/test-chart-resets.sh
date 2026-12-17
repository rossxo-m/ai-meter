#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/test-core.sh
meter_compile_test .build/chart-resets-tests Tests/ChartResetsTests.swift
.build/chart-resets-tests
