#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/test-core.sh
meter_compile_test .build/codex-accounting-tests Tests/CodexAccountingTests.swift
.build/codex-accounting-tests
