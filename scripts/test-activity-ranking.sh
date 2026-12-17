#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/test-core.sh
meter_compile_test .build/activity-ranking-tests Tests/ActivityRankingTests.swift
.build/activity-ranking-tests
