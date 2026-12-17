#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
# Optimized like the shipped app.
meter_core_optimization=-O
source scripts/test-core.sh
meter_compile_test .build/snapshot-performance-tests Tests/SnapshotPerformanceTests.swift
.build/snapshot-performance-tests
