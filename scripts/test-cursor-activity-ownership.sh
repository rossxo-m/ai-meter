#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/test-core.sh
meter_compile_test .build/cursor-activity-ownership-tests Tests/CursorActivityOwnershipTests.swift
.build/cursor-activity-ownership-tests
