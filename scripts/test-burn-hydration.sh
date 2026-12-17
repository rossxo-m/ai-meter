#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
# Optimized like the shipped app.
meter_core_optimization=-O
source scripts/test-core.sh
meter_compile_test .build/burn-hydration-tests Tests/BurnHydrationTests.swift
.build/burn-hydration-tests
