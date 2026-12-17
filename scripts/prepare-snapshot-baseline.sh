#!/bin/bash
# Source preparation only by default; compilation requires an explicit --compile flag.
set -euo pipefail
cd "$(dirname "$0")/.."
baseline_ref=${1:?Pass the pre-worker commit ref}
output_dir=${2:?Pass a private scratch directory}
mkdir -p "$output_dir"
for filename in Snapshot App Sync; do
  git show "$baseline_ref:Sources/$filename.swift" > "$output_dir/$filename.swift"
done
if [[ "${3:-}" != --compile ]]; then
  printf '%s\n' 'Old snapshot source prepared; no compilation or execution requested.'
  exit 0
fi
mkdir -p .build/module-cache
sources=()
for source in Sources/*.swift; do
  case "$source" in Sources/Snapshot.swift|Sources/App.swift|Sources/Sync.swift) ;; *) sources+=("$source");; esac
done
xcrun swiftc -swift-version 5 -whole-module-optimization -O -parse-as-library -D METER_TESTS \
  -target arm64-apple-macosx13.0 -module-cache-path .build/module-cache \
  "${sources[@]}" "$output_dir/Snapshot.swift" "$output_dir/App.swift" "$output_dir/Sync.swift" \
  Tests/SnapshotAssemblyBaselineExporter.swift -o "$output_dir/snapshot-baseline-exporter"
"$output_dir/snapshot-baseline-exporter" "$output_dir/snapshot-assembly-golden.json"
