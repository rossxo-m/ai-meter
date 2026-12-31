# Removes what install.ps1 set up for the current user (run from an elevated PowerShell):
#   - the "AI Meter" Scheduled Task
#   - the inbound firewall rule AIMeter-Sync-Tailscale
#   - ai-meter.exe and ai-meter-cli.exe in %USERPROFILE%\AIMeter
# Settings and saved history stay unless -RemoveUserData is given. That deletes them for good.
#   uninstall.ps1 -WhatIf            lists what would be removed and changes nothing
#   uninstall.ps1 -RemoveUserData    also deletes settings, saved history, the snapshot and the sync token
# Disconnect plan calibration in the app first (windows\README.md, Uninstall).
[CmdletBinding(SupportsShouldProcess)]
param([switch]$RemoveUserData)
$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"

# The same user and folder as install.ps1: whoever is signed in at the console.
$interactive = (Get-CimInstance Win32_ComputerSystem).UserName
if (-not $interactive) { $interactive = "$env:USERDOMAIN\$env:USERNAME" }
$sid = (New-Object System.Security.Principal.NTAccount($interactive)).Translate([System.Security.Principal.SecurityIdentifier]).Value
$profileDir = (Get-CimInstance Win32_UserProfile -Filter "SID='$sid'").LocalPath
if (-not $profileDir) { throw "No profile found for $interactive." }
$root = Join-Path $profileDir "AIMeter"

function Test-InRoot([string]$Path) {
    $Path.Trim('"').StartsWith("$root\", [StringComparison]::OrdinalIgnoreCase)
}

if (-not $WhatIfPreference) {
    $identity = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    if (-not $identity.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw "Run this from an elevated PowerShell (Run as administrator). Nothing was changed."
    }
}

# Only the app can undo plan calibration, and only while its saved token exists.
$connected = @(
    Get-ChildItem -LiteralPath $profileDir -Directory -Force -Filter ".claude*" |
        ForEach-Object { Join-Path $_.FullName "settings.json.ai-meter-telemetry.json" } |
        Where-Object { Test-Path -LiteralPath $_ }
    Get-ChildItem -LiteralPath $profileDir -Directory -Force -Filter ".codex*" |
        ForEach-Object { Join-Path $_.FullName "config.toml" } |
        Where-Object { (Test-Path -LiteralPath $_) -and (Select-String -LiteralPath $_ -SimpleMatch "# BEGIN AI METER LOCAL PLAN TELEMETRY" -Quiet) }
)
if ($connected) {
    $advice = "Plan calibration is still connected: $($connected -join ', '). Open AI Meter and choose Disconnect this profile first."
    if ($RemoveUserData -and -not $WhatIfPreference) { throw "$advice Nothing was changed." }
    Write-Warning $advice
}

# Data must not go while a copy this script will not stop could still use it.
if ($RemoveUserData) {
    $others = @(Get-Process -Name "ai-meter", "ai-meter-cli" -ErrorAction SilentlyContinue | Where-Object { -not (Test-InRoot "$($_.Path)") })
    $otherTask = @((Get-ScheduledTask -TaskName "AI Meter" -TaskPath "\" -ErrorAction SilentlyContinue).Actions | Where-Object { $_ -and -not (Test-InRoot "$($_.Execute)") })
    if ($others -or $otherTask) {
        $advice = "AI Meter also runs, or is set to start, from outside $root. Quit that copy and remove its AI Meter task first."
        if (-not $WhatIfPreference) { throw "$advice Nothing was changed." }
        Write-Warning $advice
    }
}

# The task goes first, because it starts the app again every 15 minutes.
$task = Get-ScheduledTask -TaskName "AI Meter" -TaskPath "\" -ErrorAction SilentlyContinue
if ($task) {
    if (@($task.Actions | Where-Object { -not (Test-InRoot "$($_.Execute)") })) {
        Write-Warning "The AI Meter task starts a program outside $root, so it was left alone."
    } elseif ($PSCmdlet.ShouldProcess("AI Meter", "Remove scheduled task")) {
        Unregister-ScheduledTask -TaskName "AI Meter" -TaskPath "\" -Confirm:$false -ErrorAction Stop
        "removed scheduled task: AI Meter"
    }
}

$running = @(Get-Process -Name "ai-meter", "ai-meter-cli" -ErrorAction SilentlyContinue | Where-Object { Test-InRoot "$($_.Path)" })
foreach ($process in $running) {
    if ($PSCmdlet.ShouldProcess("$($process.Path) (pid $($process.Id))", "Stop running copy")) {
        Stop-Process -InputObject $process -Force
        $process.WaitForExit(5000) | Out-Null
    }
}

$ruleName = "AIMeter-Sync-Tailscale"
if (Get-NetFirewallRule -Name $ruleName -ErrorAction SilentlyContinue) {
    if ($PSCmdlet.ShouldProcess($ruleName, "Remove firewall rule")) {
        Remove-NetFirewallRule -Name $ruleName -Confirm:$false -ErrorAction Stop
        "removed firewall rule: $ruleName"
    }
}

foreach ($name in "ai-meter.exe", "ai-meter-cli.exe") {
    $file = Join-Path $root $name
    if ((Test-Path -LiteralPath $file -PathType Leaf) -and $PSCmdlet.ShouldProcess($file, "Delete program")) {
        Remove-Item -LiteralPath $file -Force -Confirm:$false
        "deleted: $file"
    }
}

$data = @(
    (Join-Path $profileDir "AppData\Local\AI Meter"),            # settings, saved history, logs
    (Join-Path $profileDir "AppData\Local\app.aimeter.windows"), # WebView2 files for the app's windows
    (Join-Path $profileDir ".ai-meter"),                         # device id, sync token, peer list, model ratings
    (Join-Path $profileDir ".claude\ai-meter.json")              # snapshot for other tools
)
foreach ($path in $data) {
    if (-not (Test-Path -LiteralPath $path)) { continue }
    if (-not $RemoveUserData) { "kept: $path"; continue }
    if ((Get-Item -LiteralPath $path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {
        Write-Warning "$path is a link, so it was left alone."
    } elseif ($PSCmdlet.ShouldProcess($path, "Delete user data")) {
        Remove-Item -LiteralPath $path -Recurse -Force -Confirm:$false
        "deleted: $path"
    }
}
