#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/test-core.sh
meter_compile_test .build/antigravity-headline-tests Tests/AntigravityHeadlineTests.swift
.build/antigravity-headline-tests "$@"
