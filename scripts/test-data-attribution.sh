#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/test-core.sh
meter_compile_test .build/data-attribution-tests Tests/SyntheticDayContext.swift Tests/DataAttributionTests.swift
.build/data-attribution-tests
