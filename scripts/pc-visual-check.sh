#!/bin/bash
# Capture the running Windows panel from its unlocked desktop. Keep the PNGs private.
# Usage: scripts/pc-visual-check.sh OUT_DIR ssh-target
# AIMETER_VISUAL_EXE can select a separate Windows test build.
set -euo pipefail
umask 077
out=${1:?Usage: scripts/pc-visual-check.sh OUT_DIR ssh-target}
target=${2:?Pass a Windows SSH destination as the second argument}
if [[ "$target" == -* || "$target" == *[[:space:]]* ]]; then
  printf '%s\n' 'Use a single SSH host or user@host.' >&2
  exit 2
fi
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
id="$(uuidgen | tr '[:upper:]' '[:lower:]')"
remote_dir=".aimeter-visual-check-$id"
task="AIMeterVisualCheck-$id"
mkdir -p -- "$out"
out="$(cd -- "$out" && pwd)"
stage="$(mktemp -d "$out/.visual-check.XXXXXXXX")"

ssh_opts=(-o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=5 -o ServerAliveCountMax=2)
ps_run() {
  local encoded
  encoded="$(printf '%s\n' "\$ErrorActionPreference = 'Stop'; \$ProgressPreference = 'SilentlyContinue'" "$1" | iconv -f UTF-8 -t UTF-16LE | base64 | tr -d '\r\n')"
  ssh -n "${ssh_opts[@]}" "$target" "powershell.exe -NonInteractive -NoProfile -EncodedCommand $encoded"
}

ps_literal() {
  local value=${1//\'/\'\'}
  printf "'%s'" "$value"
}

remote_out="\$dir = Join-Path \$env:USERPROFILE '$remote_dir'"
cleanup() {
  local status=$?
  trap - EXIT
  rm -rf -- "$stage"
  if ! ps_run "$remote_out
    \$job = Get-ScheduledTask -TaskName '$task' -ErrorAction SilentlyContinue
    if (\$job -and \$job.State -eq 'Running' -and -not (Test-Path (Join-Path \$dir 'done.txt'))) {
      New-Item -Path (Join-Path \$dir 'cancel.txt') -ItemType File -Force | Out-Null
      for (\$i = 0; \$i -lt 20 -and -not (Test-Path (Join-Path \$dir 'done.txt')); \$i++) {
        Start-Sleep -Seconds 1
      }
      if (-not (Test-Path (Join-Path \$dir 'done.txt'))) {
        Unregister-ScheduledTask -TaskName '$task' -Confirm:\$false
        throw 'The capture task did not confirm that it restored settings.'
      }
    }
    if (\$job) { Unregister-ScheduledTask -TaskName '$task' -Confirm:\$false }
    if (Test-Path -LiteralPath \$dir) { Remove-Item -LiteralPath \$dir -Recurse -Force }" >/dev/null; then
    echo "Could not confirm Windows visual check cleanup for task $task." >&2
    status=1
  fi
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

ps_run "$remote_out; New-Item -Path \$dir -ItemType Directory | Out-Null"
scp -q "${ssh_opts[@]}" "$project_dir/windows/scripts/visual-check.ps1" "$target:$remote_dir/visual-check.ps1"
exe="$(ps_literal "${AIMETER_VISUAL_EXE:-}")"
ps_run "$remote_out
  \$script = Join-Path \$dir 'visual-check.ps1'
  \$options = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File \"{0}\" -OutDir \"{1}\"' -f \$script, \$dir
  if ($exe) { \$options += ' -Exe \"{0}\"' -f $exe }
  \$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument \$options
  \$user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
  \$principal = New-ScheduledTaskPrincipal -UserId \$user -LogonType Interactive -RunLevel Limited
  \$options = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes 5)
  Register-ScheduledTask -TaskName '$task' -Action \$action -Principal \$principal -Settings \$options | Out-Null
  Start-ScheduledTask -TaskName '$task'"

status=""
for ((attempt = 0; attempt < 60; attempt++)); do
  status="$(ps_run "$remote_out
    \$done = Join-Path \$dir 'done.txt'
    if (Test-Path -LiteralPath \$done) { Get-Content -LiteralPath \$done }" | tr -d '\r')" || break
  if [[ -n "$status" ]]; then break; fi
  sleep 2
done

if scp -q "${ssh_opts[@]}" "$target:$remote_dir/visual-check.log" "$stage/visual-check.log"; then
  mv -- "$stage/visual-check.log" "$out/visual-check.log"
fi
if [[ "$status" != ok ]]; then
  echo "Windows visual check failed or timed out. See $out/visual-check.log if available." >&2
  exit 1
fi
for density in compact standard expanded; do
  scp -q "${ssh_opts[@]}" "$target:$remote_dir/$density.png" "$stage/$density.png"
  [[ -s "$stage/$density.png" ]]
done
for density in compact standard expanded; do
  mv -- "$stage/$density.png" "$out/$density.png"
done
printf 'Captured Compact, Standard and Expanded in %s\n' "$out"
