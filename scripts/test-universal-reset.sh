#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/test-core.sh
meter_compile_test .build/universal-reset-tests Tests/UniversalResetTests.swift
.build/universal-reset-tests
