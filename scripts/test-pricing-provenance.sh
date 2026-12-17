#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/test-core.sh
meter_compile_test .build/pricing-provenance-tests Tests/PricingProvenanceTests.swift
.build/pricing-provenance-tests
node windows/ui/pricing.test.cjs
