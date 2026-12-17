#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/test-core.sh
meter_compile_test .build/activity-timeline-cache-tests Tests/ActivityTimelineCacheTests.swift
.build/activity-timeline-cache-tests
