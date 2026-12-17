#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/test-core.sh
# The glance state shared by the menu bar strip and the top dock pill, and the strip's ring geometry.
meter_compile_test .build/strip-state-tests Tests/StripStateTests.swift
.build/strip-state-tests
