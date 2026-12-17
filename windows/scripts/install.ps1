# Installs AI Meter for Windows for the current user (run from an elevated PowerShell):
#   - copies ai-meter.exe and ai-meter-cli.exe to %USERPROFILE%\AIMeter
#   - registers the "AI Meter" Scheduled Task (at logon and every 15 minutes, interactive, no time limit)
#   - adds an inbound firewall rule: TCP 47823 from Tailscale addresses (100.64.0.0/10) only
#   - starts the app in the signed-in desktop session
# Everything machine-specific is read at run time; nothing is hard-coded.
param([switch]$NoFirewall, [switch]$NoStart)
$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"

# Install for the user signed in at the console, even when this runs elevated under another
# account (an admin shell or SSH session): their profile, their logon task.
$interactive = (Get-CimInstance Win32_ComputerSystem).UserName
if (-not $interactive) { $interactive = "$env:USERDOMAIN\$env:USERNAME" }
$userName = $interactive.Split("\")[-1]
$sid = (New-Object System.Security.Principal.NTAccount($interactive)).Translate([System.Security.Principal.SecurityIdentifier]).Value
$profileDir = (Get-CimInstance Win32_UserProfile -Filter "SID='$sid'").LocalPath
if (-not $profileDir) { throw "No profile found for $interactive." }
$root = Join-Path $profileDir "AIMeter"
$build = Join-Path $root "target\release"
$exe = Join-Path $root "ai-meter.exe"
$cli = Join-Path $root "ai-meter-cli.exe"

foreach ($name in "ai-meter.exe", "ai-meter-cli.exe") {
    if (-not (Test-Path (Join-Path $build $name))) { throw "Build first: $build\$name is missing (scripts\build.ps1)." }
}

# Replace a running copy (the app saves its state atomically, so stopping it is safe).
Get-Process -Name "ai-meter" -ErrorAction SilentlyContinue | Stop-Process -Force
Start-Sleep -Milliseconds 400
Copy-Item (Join-Path $build "ai-meter.exe") $exe -Force
Copy-Item (Join-Path $build "ai-meter-cli.exe") $cli -Force
"installed: $exe"

# Start at login: an interactive Scheduled Task for this user (no password stored).
# (ScheduledTasks cmdlets ignore $ErrorActionPreference, so each call says -ErrorAction Stop.)
# The restart settings only cover a failed launch, not a crash later on, so a second trigger
# relaunches every 15 minutes. While the task's own copy runs, IgnoreNew drops the relaunch;
# otherwise single-instance hands it to the running copy, and --autostart keeps the panel shut.
$action = New-ScheduledTaskAction -Execute $exe -Argument "--autostart" -WorkingDirectory $root -ErrorAction Stop
$trigger = @(
    (New-ScheduledTaskTrigger -AtLogOn -User $userName -ErrorAction Stop),
    # No -RepetitionDuration: the registered trigger has no <Duration>, so it repeats indefinitely.
    (New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval (New-TimeSpan -Minutes 15) -ErrorAction Stop)
)
$principal = New-ScheduledTaskPrincipal -UserId $userName -LogonType Interactive -RunLevel Limited -ErrorAction Stop
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
    -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew `
    -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) -ErrorAction Stop
Register-ScheduledTask -TaskName "AI Meter" -Description "AI Meter: AI usage dock (starts at logon, relaunches within 15 minutes if stopped)" `
    -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force -ErrorAction Stop | Out-Null
"scheduled task: AI Meter (at logon, relaunch every 15 minutes)"

if (-not $NoFirewall) {
    $ruleName = "AIMeter-Sync-Tailscale"
    Get-NetFirewallRule -Name $ruleName -ErrorAction SilentlyContinue | Remove-NetFirewallRule
    New-NetFirewallRule -Name $ruleName -DisplayName "AI Meter sync (Tailscale only)" `
        -Description "AI Meter snapshot sync: TCP 47823 from Tailscale addresses (100.64.0.0/10), bearer token required." `
        -Direction Inbound -Action Allow -Protocol TCP -LocalPort 47823 -RemoteAddress "100.64.0.0/10" `
        -Program $exe -Profile Any -ErrorAction Stop | Out-Null
    "firewall rule: $ruleName (TCP 47823 from 100.64.0.0/10)"
}

# The device id and shared capability table are created by the app on first run.
if (-not $NoStart) {
    schtasks /Run /TN "AI Meter" | Out-Null
    "started"
}
