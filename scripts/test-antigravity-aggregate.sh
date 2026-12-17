#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/test-core.sh
meter_compile_test .build/antigravity-aggregate-tests Tests/AntigravityAggregateTests.swift
.build/antigravity-aggregate-tests "$@"
