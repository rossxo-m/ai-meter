#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/test-core.sh
meter_compile_test .build/retained-reset-tests Tests/RetainedResetTests.swift
.build/retained-reset-tests
