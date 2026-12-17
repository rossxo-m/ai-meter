# Offline build-wrapper regression tests. No compiler, provider sign-in or app is used.
$ErrorActionPreference = "Stop"
$fixtureRoot = Join-Path ([IO.Path]::GetTempPath()) ("AI Meter build tests " + [guid]::NewGuid())
$sourceScript = Join-Path (Split-Path -Parent $PSScriptRoot) "scripts\build.ps1"
$shell = (Get-Process -Id $PID).Path
New-Item -ItemType Directory -Path $fixtureRoot | Out-Null
try {
    foreach ($scenario in "build", "test", "check", "cli", "clean", "failure", "clean-failure", "retry", "missing-manifest", "missing-lockfile", "missing-cargo") {
        $caseRoot = Join-Path $fixtureRoot $scenario
        $crate = Join-Path $caseRoot "a checkout with spaces\windows"
        $scripts = Join-Path $crate "scripts"
        New-Item -ItemType Directory -Path $scripts -Force | Out-Null
        Copy-Item $sourceScript (Join-Path $scripts "build.ps1")
        if ($scenario -ne "missing-manifest") { Set-Content (Join-Path $crate "Cargo.toml") "# fixture only" }
        if ($scenario -ne "missing-lockfile") { Set-Content (Join-Path $crate "Cargo.lock") "# fixture only" }
        $runner = Join-Path $caseRoot "runner.ps1"
        @'
param([string]$CaseRoot, [string]$Scenario)
$env:USERPROFILE = Join-Path $CaseRoot "another person's profile"
$env:RUSTUP_HOME = Join-Path $CaseRoot "empty rustup"
New-Item -ItemType Directory -Path (Join-Path $env:RUSTUP_HOME "toolchains") -Force | Out-Null
$script:callCount = 0
function global:cargo {
    $script:callCount++
    $arguments = @($args)
    $manifestIndex = [Array]::IndexOf($arguments, "--manifest-path")
    if ($manifestIndex -lt 0 -or $arguments[$manifestIndex + 1] -ne (Join-Path $CaseRoot "a checkout with spaces\windows\Cargo.toml")) { throw "Wrong crate selected" }
    if ($env:CARGO_TARGET_DIR -ne (Join-Path $env:USERPROFILE "AIMeter\target")) { throw "Installer output path changed" }
    Add-Content (Join-Path $CaseRoot "calls.txt") ($arguments -join "|")
    $global:LASTEXITCODE = 0
    if ($Scenario -eq "failure") { $global:LASTEXITCODE = 17; "error: fixture compile failure" }
    elseif ($Scenario -eq "clean-failure" -and $arguments[0] -eq "clean") { $global:LASTEXITCODE = 19 }
    elseif ($Scenario -eq "retry" -and $script:callCount -eq 1) {
        $global:LASTEXITCODE = 23
        "compiler unexpectedly panicked"
        'error: could not compile `fixture-crate`'
    } else { "fixture success" }
}
if ($Scenario -eq "missing-cargo") {
    Remove-Item Function:\cargo
    $env:PATH = ""
}
$options = @{}
switch ($Scenario) {
    "test" { $options.Test = $true }
    "check" { $options.Check = $true }
    "cli" { $options.Cli = $true }
    "clean" { $options.Clean = @("fixture-crate") }
    "clean-failure" { $options.Clean = @("fixture-crate") }
}
try {
    & (Join-Path $CaseRoot "a checkout with spaces\windows\scripts\build.ps1") @options
    exit $LASTEXITCODE
} catch {
    Write-Output $_.Exception.Message
    exit 1
}
'@ | Set-Content -Encoding UTF8 $runner
        $originalLocation = (Get-Location).Path
        $ErrorActionPreference = "Continue" # Windows PowerShell 5.1 turns native stderr into error records.
        $output = & $shell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $runner $caseRoot $scenario 2>&1
        $status = $LASTEXITCODE
        $ErrorActionPreference = "Stop"
        if ((Get-Location).Path -ne $originalLocation) { throw "Caller location changed" }
        $expected = switch ($scenario) { "failure" { 17 } "clean-failure" { 19 } "missing-manifest" { 1 } "missing-lockfile" { 1 } "missing-cargo" { 1 } default { 0 } }
        if ($status -ne $expected) { throw "$scenario returned $status instead of $expected`: $output" }
        $callsFile = Join-Path $caseRoot "calls.txt"
        if ($scenario -like "missing-*") {
            if (Test-Path $callsFile) { throw "$scenario unexpectedly ran Cargo" }
        } else {
            $calls = @(Get-Content $callsFile)
            $expectedCalls = switch ($scenario) { "clean" { 2 } "retry" { 3 } default { 1 } }
            if ($calls.Count -ne $expectedCalls) { throw "$scenario made $($calls.Count) calls instead of $expectedCalls" }
            $last = $calls[-1]
            foreach ($call in $calls) {
                if ($call -notlike "clean|*" -and $call -notlike "*|--locked|*") { throw "$scenario compiled without the committed lockfile: $call" }
            }
            if ($scenario -eq "test" -and $last -notlike "test|*|--lib|--bins|*") { throw "Test arguments missing" }
            if ($scenario -eq "check" -and $last -notlike "check|*|--all-targets|*") { throw "Check arguments missing" }
            if ($scenario -eq "cli" -and $last -notlike "build|*|--bin|ai-meter-cli|*") { throw "CLI arguments missing" }
            if ($scenario -eq "retry" -and $last -notlike "*|-j|6") { throw "Crash retry did not lower parallelism" }
        }
        Write-Output "PASS Windows build wrapper: $scenario"
    }
} finally {
    Remove-Item -LiteralPath $fixtureRoot -Recurse -Force
}

# Scenarios above deliberately leave a non-zero $LASTEXITCODE; any real failure has already thrown.
exit 0
