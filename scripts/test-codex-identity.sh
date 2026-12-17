#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/test-core.sh
meter_compile_test .build/codex-identity-tests Tests/CodexIdentityTests.swift
.build/codex-identity-tests
