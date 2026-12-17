#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/test-core.sh
meter_compile_test .build/account-planning-tests Tests/AccountPlanningTests.swift
.build/account-planning-tests
