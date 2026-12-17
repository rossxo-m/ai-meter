#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/test-core.sh
meter_compile_test .build/claude-cooldown-tests Tests/ClaudeCooldownTests.swift
.build/claude-cooldown-tests
