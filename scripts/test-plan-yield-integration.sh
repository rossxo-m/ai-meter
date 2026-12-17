#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/test-core.sh
meter_compile_test .build/plan-yield-integration-tests Tests/PlanYieldIntegrationTests.swift
.build/plan-yield-integration-tests "$@"
