#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/test-core.sh
meter_compile_test .build/snapshot-clock-tests Tests/SnapshotClockTests.swift
.build/snapshot-clock-tests
