# Sourced by the offline test scripts that link the whole app. Sources/*.swift is
# compiled once into a static MeterCore library, rebuilt only when a source file,
# the flags, or the compiler change, so each script compiles just its own test files.
# The tests see MeterCore through an implicit @testable import, as if they were
# still compiled in the same module. Set meter_core_optimization=-O before sourcing
# for the measurements that run optimized like the shipped app.
meter_core_optimization=${meter_core_optimization:--Onone}
mkdir -p .build/module-cache
meter_core_dir=.build/test-core$meter_core_optimization
meter_test_flags=(-swift-version 5 -whole-module-optimization "$meter_core_optimization" -parse-as-library -D METER_TESTS
  -target arm64-apple-macosx13.0 -module-cache-path .build/module-cache)

meter_build_core() {
  mkdir -p "$meter_core_dir"
  local key
  key=$({ xcrun swiftc --version 2>&1; printf '%s\n' "${meter_test_flags[@]}"; shasum -a 256 Sources/*.swift; } | shasum -a 256)
  if [[ -f "$meter_core_dir/libMeterCore.a" && "$(cat "$meter_core_dir/key" 2>/dev/null)" == "$key" ]]; then
    return
  fi
  rm -f "$meter_core_dir/key"
  echo "Compiling MeterCore test library" >&2
  xcrun swiftc "${meter_test_flags[@]}" -enable-testing -module-name MeterCore \
    -emit-module -emit-module-path "$meter_core_dir/MeterCore.swiftmodule" \
    -emit-library -static -o "$meter_core_dir/libMeterCore.a" Sources/*.swift
  printf '%s\n' "$key" > "$meter_core_dir/key"
}

# meter_compile_test OUTPUT TEST_FILE... [extra swiftc flags]
meter_compile_test() {
  local output=$1
  shift
  meter_build_core
  xcrun swiftc "${meter_test_flags[@]}" -I "$meter_core_dir" -L "$meter_core_dir" -lMeterCore \
    -Xfrontend -testable-import-module -Xfrontend MeterCore "$@" -o "$output"
}
