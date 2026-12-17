#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/test-core.sh
meter_compile_test .build/day-provenance-tests Tests/ActivityDayProvenanceTests.swift
.build/day-provenance-tests
