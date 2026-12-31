# Set up AI Meter in your own Codex

AI Meter runs on your computer and reads your own provider sign-ins. Local use requires no sync setup or shared credentials. Codex can help build and install the app, then read its local snapshot when you ask about usage; cloning the repository alone does not connect an always-running Codex tool.

## Platform support

Clone [rossxo-m/ai-meter](https://github.com/rossxo-m/ai-meter) or download and extract the source archive. With a source archive, skip the Git commands and record the version from `VERSION` instead.

| Platform | Setup available here |
| --- | --- |
| Apple Silicon Mac, macOS 13+ | Native menu bar app; source build with Xcode Command Line Tools and Swift 5.9+ |
| Windows | Separate native Tauri app; Rust MSVC, Microsoft C++ Build Tools and WebView2 |
| iPhone | Optional read-only companion; see [iPhone setup](../ios/README.md); physical signing and pairing are separate steps |
| Intel Mac, Linux, browser/cloud-only environment | No verified installation recipe in this project |

## Paste into a local Codex chat

```text
Set up AI Meter for me from the main branch of
https://github.com/rossxo-m/ai-meter or an extracted source archive I provide.

Read AGENTS.md, README.md, docs/CODEX-SETUP.md and the platform install guide.
Check my OS, architecture, and build prerequisites. Use a fresh
checkout in a writable folder; preserve existing repositories, app settings,
usage history, and running Codex/Claude sessions. Record the source SHA if available.

Use only my own existing provider sign-ins. Begin with Codex only. Verify that
the Codex CLI or desktop-bundled CLI is available and signed into my ChatGPT
account; if sign-in is needed, let me complete the provider's normal sign-in.
Do not print credentials, raw account responses, emails or usage snapshots.
Do not copy another person's .codex, .claude, .ai-meter or app cache folders.
Claude sign-in is an explicit provider-owned browser handoff. Do not use
doctor --fix or run a model prompt as a test.

On Apple Silicon macOS, run the offline tests and build/install with
scripts/install.sh. Launch the explicit installed app. On Windows, run the wrapper regression tests, engine tests and the
Windows build script. Use the built executable directly for initial setup;
prepare first-run settings before launching so sync is disabled.
Do not force-stop any running app or invoke the elevated Windows installer
during initial setup.

Verify a read-only Codex limit read and distinguish missing/stale/unknown data
from zero. Keep diagnostic account output local and summarize only success or
the sanitized error. Account-wide totals may lack model/project detail;
do not invent it or claim cloud and other-device history is complete.

Confirm the local ai-meter.snapshot/1 file is valid. Resolve its path from my
CLAUDE_CONFIG_DIR, otherwise my own ~/.claude (Windows: USERPROFILE\.claude).
If I ask Codex about my usage later, read this file locally and report its age,
provider status and coverage. Keep unknown/stale readings explicit; do not
upload the snapshot or register a background monitor as part of setup.

Report my source SHA, tested checks, installed/built app path, live Codex-read
result and remaining limitations. Do not tag, release, merge or publish.
```

## macOS commands

From a new folder, clone the repository and build the app.

```sh
git clone https://github.com/rossxo-m/ai-meter.git
cd ai-meter
git rev-parse HEAD
xcrun swiftc --version
./scripts/test.sh
./scripts/install.sh
open "$HOME/Applications/AI Meter.app"
"$HOME/Applications/AI Meter.app/Contents/MacOS/AIMeter" --check codex
```

The installer requires an already-running AI Meter to be quit first. The build downloads the verified Sparkle dependency, so a fresh installation needs network access. The final check prints local account/usage information; keep that output local. In Options, select only the providers you use. Sign-in is never started automatically.

Codex plan limits require a ChatGPT sign-in, rather than an API-key-only login. The app finds a standalone CLI in common install locations or PATH, or the CLI bundled with the Codex desktop app. If an older standalone CLI shadows the desktop CLI, update it and retry. `codex login status` can check a standalone CLI; sign in through Codex when needed. The app's Codex reads do not start model turns.

The macOS build is ad hoc signed and not notarized. See [the installation guide](INSTALL.md) for requirements and first-launch guidance.

## Windows commands

Install the prerequisites from [Tauri's official Windows guide](https://v2.tauri.app/start/prerequisites/#windows): Rust's MSVC toolchain, the **Desktop development with C++** build tools, and WebView2. This app's plain frontend needs no npm build; Node is used by the panel test.

From a fresh clone, in PowerShell. Windows blocks script files by default, so each command allows the one script it runs and leaves your settings alone. A computer managed by an employer or school may still block them.

```powershell
git clone https://github.com/rossxo-m/ai-meter.git
Set-Location ai-meter
git rev-parse HEAD
powershell -NoProfile -ExecutionPolicy Bypass -File .\windows\tests\build-script.tests.ps1
if ($LASTEXITCODE -ne 0) { throw "AI Meter build script tests failed" }
powershell -NoProfile -ExecutionPolicy Bypass -File .\windows\scripts\build.ps1 -Test
if ($LASTEXITCODE -ne 0) { throw "AI Meter tests failed" }
powershell -NoProfile -ExecutionPolicy Bypass -File .\windows\scripts\build.ps1
if ($LASTEXITCODE -ne 0) { throw "AI Meter build failed" }
```

The wrapper builds the `windows` crate from this checkout, wherever the clone is located, and writes binaries to `%USERPROFILE%\AIMeter\target\release`. A compile failure returns a nonzero exit code.

For a **fresh installation with no existing settings**, enable Codex only and disable sync before the first launch:

```powershell
$settingsDirectory = Join-Path $env:LOCALAPPDATA "AI Meter"
$settingsFile = Join-Path $settingsDirectory "settings.json"
if (Test-Path -LiteralPath $settingsFile) { throw "Existing settings: preserve them and edit only the intended options before launching" }
New-Item -ItemType Directory -Path $settingsDirectory -Force | Out-Null
[IO.File]::WriteAllText($settingsFile, '{"enabled":["codex"],"sync_enabled":false}', (New-Object Text.UTF8Encoding($false)))
& "$env:USERPROFILE\AIMeter\target\release\ai-meter-cli.exe" --check codex --redact
& "$env:USERPROFILE\AIMeter\target\release\ai-meter.exe"
```

If settings already exist, quit AI Meter normally and preserve all other values when changing enabled providers and `sync_enabled`. The legacy automatic-renewal setting is retained for compatibility but ignored; a Claude check never starts sign-in. Add other providers later through Settings, using each provider's own app/CLI sign-in.

For optional installation and start-at-login, see [the Windows guide](../windows/README.md). Its elevated installer replaces the global AI Meter task and can stop running copies, so it has not been verified as a multi-user/domain installation workflow. Initial use of the built executable needs neither that task nor a new firewall rule.

## Local snapshot and custom provider folders

The default snapshot is `~/.claude/ai-meter.json` on macOS or `%USERPROFILE%\.claude\ai-meter.json` on Windows. If `CLAUDE_CONFIG_DIR` is set in AI Meter's process environment, the snapshot is written there instead. Consumers should check `schema == "ai-meter.snapshot/1"`, `generated_at`, each provider's status and activity coverage before using values. Unknown or old limits do not imply available capacity. See [the snapshot contract](SNAPSHOT.md).

`CODEX_HOME` and `CLAUDE_CONFIG_DIR` also select custom provider folders. They must be inherited by AI Meter itself; a shell-only export is not automatically inherited by Finder or a login task. Use an explicit launch from the same configured shell for custom folders. For Claude limits, AI Meter also reads every `~/.claude-*` folder that holds a Claude Code sign-in, plus folders listed in its settings, and shows each sign-in as its own account; Codex limits and activity are also read from every `~/.codex-*` folder that has an `auth.json`, and Claude activity from every `~/.claude*` folder. See the [provider guide](FEATURES.md) for details. The snapshot is refreshed by the app; a stopped app can leave an old file behind.

Keep the snapshot private: it can contain account emails, workspace/device names, project labels and usage metadata. Share source and sanitized diagnostic summaries with teammates. Each teammate signs into their own accounts and collects their own history. Optional sync should use a newly generated token for that person's own devices; it is not needed to set up local Codex usage.
