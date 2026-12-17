#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/test-core.sh
meter_compile_test .build/cursor-identity-tests Tests/CursorIdentityTests.swift
.build/cursor-identity-tests
