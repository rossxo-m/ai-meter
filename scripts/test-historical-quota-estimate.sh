#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/test-core.sh
meter_compile_test .build/historical-quota-estimate-tests Tests/HistoricalQuotaEstimateTests.swift
.build/historical-quota-estimate-tests
