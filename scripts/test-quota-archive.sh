#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/test-core.sh
meter_compile_test .build/quota-archive-tests Tests/QuotaArchiveTests.swift
.build/quota-archive-tests
