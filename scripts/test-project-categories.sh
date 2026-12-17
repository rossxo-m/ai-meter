#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/module-cache
xcrun swiftc -whole-module-optimization -Onone -swift-version 5 -parse-as-library -D METER_TESTS \
  -target arm64-apple-macosx13.0 -module-cache-path .build/module-cache \
  Sources/UsageSnapshot.swift Sources/ProjectCategories.swift Sources/UserOverrides.swift Tests/ProjectCategoriesTests.swift \
  -o .build/project-categories-tests
.build/project-categories-tests
