#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/test-core.sh
meter_compile_test .build/activity-clock-tests Tests/ActivityClockTests.swift Tests/PeerClockTests.swift
.build/activity-clock-tests
