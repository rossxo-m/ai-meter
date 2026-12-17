#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/test-core.sh
meter_compile_test .build/provider-resilience-tests Tests/ProviderResilienceTests.swift
.build/provider-resilience-tests
