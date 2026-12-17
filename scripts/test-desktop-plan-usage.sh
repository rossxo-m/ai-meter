#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/test-core.sh
meter_compile_test .build/desktop-plan-usage-tests Tests/DesktopPlanUsageTests.swift
.build/desktop-plan-usage-tests
