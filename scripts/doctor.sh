#!/bin/bash
# Checks everything AI Meter reads and prints a fix for each problem.
#   ./scripts/doctor.sh          check only
#   ./scripts/doctor.sh --fix    also open Claude Code sign-in and Cursor/Antigravity when needed
# Never prints credentials: only versions, sign-in state and usage summaries.
set -uo pipefail

FIX=0
[[ "${1:-}" == "--fix" ]] && FIX=1
PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
problems=0
ok()   { printf '  \033[32m✓\033[0m %s\n' "$1"; }
bad()  { printf '  \033[31m✗\033[0m %s\n' "$1"; [[ -n "${2:-}" ]] && printf '      → %s\n' "$2"; problems=$((problems + 1)); }
note() { printf '  · %s\n' "$1"; }
redact() { sed -E 's/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+/<email>/g'; }

APP=""
for candidate in "$HOME/Applications/AI Meter.app" "/Applications/AI Meter.app" "$PROJECT_DIR/.build/AI Meter.app"; do
  [[ -x "$candidate/Contents/MacOS/AIMeter" ]] && { APP="$candidate"; break; }
done
BIN="${APP:+$APP/Contents/MacOS/AIMeter}"

echo "AI Meter"
if [[ -n "$APP" ]]; then
  ok "Installed: $APP ($(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist" 2>/dev/null))"
  if pgrep -x AIMeter >/dev/null; then ok "Running"; else note "Not running — open it with: open \"$APP\""; fi
else
  bad "Not installed" "Run ./scripts/install.sh"
fi

echo "Codex"
CODEX=$(command -v codex || true)
[[ -z "$CODEX" && -x /Applications/ChatGPT.app/Contents/Resources/codex ]] && CODEX=/Applications/ChatGPT.app/Contents/Resources/codex
if [[ -n "$CODEX" ]]; then
  ok "CLI: $("$CODEX" --version 2>/dev/null | head -1)"
  if "$CODEX" login status >/dev/null 2>&1; then ok "Signed in"; else bad "Not signed in" "Run: codex login"; fi
else
  bad "Codex CLI not found" "brew install --cask codex   (or npm install -g @openai/codex)"
fi
[[ -d "${CODEX_HOME:-$HOME/.codex}/sessions" ]] && note "Session logs: $(du -sh "${CODEX_HOME:-$HOME/.codex}/sessions" 2>/dev/null | cut -f1)"

echo "Claude Code"
CLAUDE=$(command -v claude || zsh -lic 'command -v claude' 2>/dev/null | tail -1 || true)
if [[ -n "$CLAUDE" && -x "$CLAUDE" ]]; then
  ok "CLI: $("$CLAUDE" --version 2>/dev/null | head -1)"
  if "$CLAUDE" auth status --text 2>/dev/null | grep -qi "logged in\|claude.ai\|email"; then ok "Signed in (Claude account)"
  else bad "Not signed in with a Claude account" "Run: claude auth login"; fi
else
  bad "Claude Code CLI not found" "npm install -g @anthropic-ai/claude-code"
fi
[[ -d "$HOME/.claude/projects" ]] && note "Transcripts: $(du -sh "$HOME/.claude/projects" 2>/dev/null | cut -f1)"

echo "Cursor"
if [[ -d /Applications/Cursor.app || -d "$HOME/Applications/Cursor.app" ]]; then ok "App installed"; else bad "Cursor app not installed" "Usage is read with the Cursor app's sign-in"; fi

echo "Antigravity"
if [[ -d /Applications/Antigravity.app || -d "$HOME/Applications/Antigravity.app" ]]; then
  ok "App installed"
  if pgrep -f "Antigravity.app/Contents/Resources/bin/language_server" >/dev/null; then ok "Quota service running"
  else note "Not running — quota is only readable while Antigravity is open"; fi
else
  note "Not installed (optional)"
fi

if [[ -n "$BIN" ]]; then
  echo "Live reads"
  output=$("$BIN" --check codex claude cursor antigravity 2>&1 | redact)
  printf '%s\n' "$output" | sed 's/^/  /'
  if [[ $FIX == 1 ]]; then
    if grep -q "ERROR · Claude.*expired" <<<"$output"; then
      echo "  Opening Claude Code sign-in; finish in Terminal and the browser…"
      "$BIN" --renew-claude 2>&1 | redact | sed 's/^/  /'
    fi
    grep -q "ERROR · Cursor" <<<"$output" && open -g -a Cursor 2>/dev/null && note "Opened Cursor; refresh AI Meter in a few seconds"
    grep -q "ERROR · Antigravity.*Open Antigravity" <<<"$output" && open -g -a Antigravity 2>/dev/null && note "Opened Antigravity; refresh AI Meter in a few seconds"
  else
    grep -q "ERROR · Claude.*expired" <<<"$output" && note "Claude sign-in expired: run ./scripts/doctor.sh --fix, or use Options → Sign In to Claude Code…"
  fi
  grep -q "^ERROR\|ERROR ·" <<<"$output" && problems=$((problems + $(grep -c "ERROR ·" <<<"$output")))
  echo "Activity"
  "$BIN" --activity 2>&1 | redact | grep -E "^(OK|ERROR)" | sed 's/^/  /'
fi

echo
if [[ $problems == 0 ]]; then echo "Everything looks good."; else echo "$problems problem(s) found."; fi
exit $(( problems > 0 ))
