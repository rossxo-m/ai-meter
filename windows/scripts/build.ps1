# Builds this checkout's Windows crate into %USERPROFILE%\AIMeter\target.
#   build.ps1            release build of both executables
#   build.ps1 -Test      runs the unit tests instead
param([switch]$Test, [switch]$Check, [switch]$Cli, [string[]]$Clean)
$ErrorActionPreference = "Continue"
$ProgressPreference = "SilentlyContinue"
$crateRoot = Split-Path -Parent $PSScriptRoot
$manifest = Join-Path $crateRoot "Cargo.toml"
if (-not (Test-Path -LiteralPath $manifest -PathType Leaf)) {
    throw "Windows Cargo.toml is missing beside this script's parent directory. Use a complete repository checkout."
}
# Builds use the committed lockfile so an installed executable maps to one source commit.
if (-not (Test-Path -LiteralPath (Join-Path $crateRoot "Cargo.lock") -PathType Leaf)) {
    throw "Windows Cargo.lock is missing beside Cargo.toml. Use a complete repository checkout."
}
$root = Join-Path $env:USERPROFILE "AIMeter"
New-Item -ItemType Directory -Path $root -Force -ErrorAction Stop | Out-Null
$env:CARGO_TARGET_DIR = Join-Path $root "target"
# Use the toolchain's binaries directly: rustup's proxies in .cargo\bin may be unusable
# (0-byte files after an interrupted rustup update).
$rustupHome = if ($env:RUSTUP_HOME) { $env:RUSTUP_HOME } else { Join-Path $env:USERPROFILE ".rustup" }
$toolchain = Get-ChildItem (Join-Path $rustupHome "toolchains") -Directory -Filter "stable-*-msvc" -ErrorAction SilentlyContinue | Select-Object -First 1
if ($toolchain) {
    $bin = Join-Path $toolchain.FullName "bin"
    $env:PATH = "$bin;$env:PATH"
    $env:RUSTC = Join-Path $bin "rustc.exe"
    $env:RUSTDOC = Join-Path $bin "rustdoc.exe"
    Set-Alias cargo (Join-Path $bin "cargo.exe")
}
Get-Command cargo -ErrorAction Stop | Out-Null
$log = Join-Path $root "build.log"
$started = Get-Date
# Retry compiler crashes with fewer parallel jobs. Report ordinary compile errors immediately.
$jobs = 12
foreach ($package in $Clean) {
    cargo clean --manifest-path $manifest --release -p $package 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
}
for ($attempt = 1; $attempt -le 3; $attempt++) {
    if ($Test) {
        cargo test --manifest-path $manifest --locked --release --lib --bins -j $jobs 2>&1 | Out-File -Encoding utf8 $log
    } elseif ($Cli) {
        cargo build --manifest-path $manifest --locked --release --bin ai-meter-cli -j $jobs 2>&1 | Out-File -Encoding utf8 $log
    } elseif ($Check) {
        cargo check --manifest-path $manifest --locked --release --all-targets -j $jobs 2>&1 | Out-File -Encoding utf8 $log
    } else {
        cargo build --manifest-path $manifest --locked --release --bins -j $jobs 2>&1 | Out-File -Encoding utf8 $log
    }
    $code = $LASTEXITCODE
    if ($code -eq 0) { break }
    $crashed = Select-String -Path $log -Pattern "compiler unexpectedly panicked|STATUS_HEAP_CORRUPTION|STATUS_ACCESS_VIOLATION|0xc0000005|0xc0000374|Invalid encoding" -Quiet
    if (-not $crashed) { break }
    # A crash can leave a truncated artifact behind; rebuild the crate that failed.
    $broken = Select-String -Path $log -Pattern "could not compile ``([^``]+)``" | ForEach-Object { $_.Matches[0].Groups[1].Value } | Select-Object -Unique
    foreach ($package in $broken) {
        cargo clean --manifest-path $manifest --release -p $package 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    }
    "rustc crashed (attempt $attempt); retrying"
    $jobs = [Math]::Max(4, [int]($jobs / 2))
}
$elapsed = [int]((Get-Date) - $started).TotalSeconds
# Errors and warnings first, then the tail.
$lines = Get-Content $log
$lines | Select-String -Pattern "^(error|warning)(\[|:)" -Context 0,12 | Select-Object -First 30 | ForEach-Object { $_.ToString() }
"..."
$lines | Select-Object -Last 25
"exit=$code seconds=$elapsed"
exit $code
