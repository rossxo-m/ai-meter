#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/test-core.sh
meter_compile_test .build/peer-health-routing-tests Tests/PeerHealthRoutingTests.swift
.build/peer-health-routing-tests
