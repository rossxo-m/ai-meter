# AI Meter for Windows

A Tauri 2 app (Rust core, plain HTML/CSS/JS UI) that shows Codex, Claude, Cursor and Antigravity
plan limits in a pinnable dock you can place on any monitor, with a drop-down panel, a tray
icon and the same snapshot contract and tailnet sync as the macOS app (`docs/SNAPSHOT.md`).

## What it shows

**Usage sources** has separate Local, Cloud / remote agents and Account totals views, with provider/account/source filters and metadata-only JSON import. Explicit Cursor cloud-agent events are captured per account; unknown origin and unsupported feeds remain explicit. Sources overlap and are never summed across views or imported reports. See [coverage and report format](../docs/USAGE-SOURCES.md).

- **Dock**: frameless acrylic pill, top-centre of the primary monitor until you move it. Per
  provider: its mark, a ring of what is left in the headline window (its longest limit, such as
  the week) and the remaining percentage, with a shorter window (the five-hour session) as a thin
  bar beneath; a badge with claimable promotions; a pin. Meters fill by what is left, as on the
  iPhone: a used-up window is an empty track with a red stop mark, never a full red ring or bar.
  Any used-up main window, such as the five hours under a healthy week, puts the login at limit
  (stop mark on its ring, "at limit · back 14:20" in the tooltip, chip and tray); Cursor's included
  plan and a single Antigravity model never do, and Antigravity leads with the model that has the
  most room. Older readings draw gray, readings from another device are gray with a devices mark,
  and an unknown value is a dashed ring. Hover for window, use, reset countdown and runway. Drag it
  anywhere on any monitor: within 16 px of a work-area edge, corner or top/bottom centre it snaps
  flush (6 px margin), elsewhere it sits free. The place is kept as monitor + anchor + offsets, so
  a snapped dock stays snapped across resolution and DPI changes, and falls back to the primary
  monitor if its monitor is unplugged. A position saved by an older build is migrated to the
  top-centre of the primary monitor's work area, so it may shift slightly if the taskbar is at
  the top or side. It stays on top, and hides while a fullscreen app runs on
  the primary monitor. Right-click it for Dock style, Ring only (rings without percentages),
  Show only over AI apps, Panel density, Refresh now, Settings… and Hide dock.
- **Local Cursor and Antigravity quota accounts**: when current quota is unavailable, the dock and provider card can show the last verified local quota in gray, including after AI Meter restarts. The card and dock tooltip show when it was read. When the reported reset time passes, the saved number stays visible and current quota remains unknown until the next successful read. A known Cursor sign-in can show only that account’s saved reading. The quota account count opens current and saved logins, reported plans, model or plan limits, and original read times. The full, case-sensitive Cursor account ID is private metadata shared only through configured authenticated snapshots; the panel uses short, distinct labels that are masked with Hide account emails. Cursor checks the captured sign-in again before applying a quota response. Antigravity saves readings with a verified email in the same local user status. Anonymous Antigravity readings are available from the running provider session.
- **All plans**: Cursor joins observed account headroom where its billing window duration is known. Antigravity has a separate model selector for its exact variants, with last reported remaining quota, reset and observed history. An elapsed reset does not prove new capacity. Antigravity reports no window duration or shared allowance; the panel does not include it in an aggregate. Quota history and forecasts use quota points, not a learned token allowance. Forecasts require a known plan and covered samples for the same account, window and reported reset. Saved Cursor and Antigravity accounts do not route work. The separate **Account planning** disclosure supports explicit Work / Personal / Uncategorized labels, scope and grouping, measured-cadence and idle scenarios, account exhaustion composition, and independent model caps. Missing readings keep their share of the fixed denominator. Labels are local preferences, and only verified local account evidence trains scenarios.
- **Peer account readings**: Cursor and Antigravity snapshots carry typed account identities, exact quota windows, original observation times and source availability. Mac, Windows and iPhone display them separately from local accounts. A failed connection, failed provider, stale reading or passed reset makes current remaining quota unknown; the last reported value stays inspectable. These rows are not retained in the activity archive and do not train local planning, routing or calibration.
- **Local plan estimates**: Antigravity metadata and prospective Cursor included-plan events can learn token yield from normal use. Each window needs three accepted intervals spanning ten quota points. Claude Code and Codex CLI require explicit **Connect locally** for native telemetry; open new CLI sessions afterward. The authenticated listener is part of the GUI on loopback port 4319. Conflicting or detected managed telemetry configuration is preserved and refused. Pause, resume and restart are per provider. Disconnect removes only unchanged AI Meter settings from the selected profile and pauses that provider’s telemetry learning; it does not edit another profile. CLI diagnostics never write learned weights. Unknown, stale and incomplete evidence is not zero. The optional Antigravity combined headline weights every exact model by its learned full allowance and stays **Not calibrated** until all required evidence is current. It is a workload estimate, not a certified shared quota.
- **Retained hourly activity**: 90 days of UTC hourly metadata and 48 hours of fine detail. Upgrading replays bounded, verified transcript prefixes without changing daily/project totals or file identities. Missing and ambiguous prefixes stay unknown. Existing Cursor accounts extend their proven hourly coverage through normal incremental refreshes, without a forced historical provider fetch.
- **Saved quota history** (Burn in Standard and Expanded): browse readings by provider,
  saved account, plan and limit after sign-out. The separate local archive keeps up to 400
  days within 250,000 points and 64 MiB. **Recover older readings** scans bounded local
  Codex session metadata and Claude Desktop plan history, including archived Codex sessions.
  Recovered readings stay account unverified. Optional dashed guides use token progress
  only between compatible logged Codex receipts. Files with expired readings do not fill the
  recovery point budget, and copied sessions do not add duplicate guides.
- **Estimate earlier history from tokens** uses a saved main weekly plan with known
  ownership, stable resets and at least three verified hourly intervals covering ten
  quota points. Select one local or synced device. The daily and rolling seven-day
  charts show estimated demand and a sensitivity band, preserving missing dates.
  Earlier Claude readings with ambiguous organization identity stay available in the
  archive. The estimate cannot establish old balances or reset dates. Archive readings
  and estimates are independent of live quota, forecasting and sync.
- **Resets on the token chart**: the Burn section's token chart draws observed weekly resets and resets announced for everyone as rules in the provider's colour, and lists **Next resets** per provider with a countdown. A reset announced for everyone in the last six hours is also said under the overview; the next read confirms your own usage. Every chart control carries a label (Range, Detail, Stack, Style, Device, Source, Split, Limits).
- **What's new**: the newest official update per provider (Claude Code releases, Codex releases,
  Cursor changelog, Antigravity blog) under the overview in Standard and Expanded, marked NEW within
  a week (otherwise FEATURE or MODEL when the post says so); click one to open the post, or the
  refresh button to check now. Each feed is read at most every 6 hours (30 minutes after a failure),
  metadata only: titles, dates, links and short summaries, saved in `official-updates.json`.
- **Dock style** (right-click, tray or Settings): **Minimal** shows one ring, as the tray icon
  does: a current login at its limit first, else the current reading with the least left (older
  or relayed values only when nothing current is known); **Standard** (the default) shows every provider with the gift
  badge and pin; **Detailed** adds each provider's countdown to its headline reset and, for Codex,
  credits usable now, on a second line under the percentage.
- **Show dock only over AI apps** (Options or right-click): the dock appears after 250 ms with the
  mouse over an AI window, or pointing at the dock's own place (within 12 px), and fades out 1.5 s
  after it leaves them. AI windows are Claude Desktop (`claude.exe`), ChatGPT, Codex, Cursor,
  Antigravity and T3 Code; IDEs (VS Code and Insiders, VSCodium, Windsurf, Zed,
  Visual Studio, JetBrains `*64.exe`); and terminals (Windows Terminal, console windows, WezTerm,
  Alacritty, Hyper, mintty, Tabby) whose title contains "claude", "codex" or Claude Code's "✳".
  Browsers never count. The dock never hides while the panel is open, while you drag it or while
  the mouse is over the dock, panel or tooltip; a dock you hid stays hidden. Nothing is activated
  or focused, and the poll (every 150 ms, only while the option is on) reads only the window
  under the cursor, its process name and, for terminals, its title.
- **Pill visibility** (dock right-click or tray): **Manual position** preserves the saved position and the existing optional pointer behavior. **When a native AI window is visible** shows it at that saved position. **Attach to a visible native AI window** follows the top of a native Codex, Claude, ChatGPT, Cursor or Antigravity window, clamped to the physical display with the greatest visible intersection and its DPI. These new modes use executable identity, z-order, visibility and bounds only; they never read titles or screen contents and exclude browsers, terminals, minimized/cloaked windows and this app's own windows. Fully covered windows are excluded using a bounded union of higher opaque-window rectangles. Whole-window alpha and rectangular bounds cannot establish per-pixel transparency or window shape, so occlusion is best effort. The active eligible AI window wins, otherwise the prior visible target stays selected. No target hides the pill temporarily. An open/pinned panel, pin, hover or drag holds the current frame; Show dock off and the existing fullscreen preference still win. Switching back to Manual restores the saved position. Dragging switches to Manual and saves the new user-selected position; automatic attachment never overwrites it. Defaults remain Manual, with no new services or dependencies.
- **Panel** (click the dock): opens below the dock when the dock is in the upper half of its
  monitor, above it otherwise, centred on the dock within that monitor's work area. Density
  switch (Compact / Standard / Expanded), refresh, pin,
  settings. Each density is sized from that monitor's work area in logical pixels, so it follows
  DPI and the dock's monitor: **Expanded** is 95% of it on each side (less if the dock leaves less
  room), keeps account details and the full year calendar inline, and scrolls when needed;
  only secondary updates fold when space runs short. **Standard** is 70% a side; both place the
  cards in a column beside the charts when there
  is room and give spare height to the charts. **Compact** shows the best pick, credit balances and
  the provider cards only, sized to its content within 45% x 40% of the work area (under a fifth of
  it). Overview strip: runway per provider, burn today, "Best for …" routing picks from
  `model-capabilities.json`, promotions. Provider cards: plan, account, headline remaining, bar
  with even-pace marker, reset countdown, the 5-hour pace (points ahead of or under an even burn,
  in every density; the dock shows it as `+12` beside the ring and the tray tip as `5h +12`),
  runway, other windows, details; Expanded adds budget
  stats and other Codex/Claude logins (including those read on your other devices). In Standard
  and Compact, click Usage details/accounts to open an anchored popout. Standard also opens
  the year calendar this way. Close, Escape or an outside click dismisses the popout; keyboard
  dismissal returns focus to its trigger. The panel header stays visible while scrolling.
  **Burn** (Standard/Expanded): the chosen provider's limit window over time (every window: 5 h,
  week, model caps) with a dot per recorded reading, even pace, a forecast only where observed
  cadence covers the coming hours (otherwise an explicit learning or unavailable state, as on
  macOS) and hover readouts; and tokens per 5 min / 15 min / hour / day over 6H / 24H / 7D / 30D /
  90D, stacked by provider or model, as bars (with a smoothed rate line) or lines. Activity
  (Settings → Show activity): scope, This PC / All devices, year heatmap with per-day hover,
  totals, and daily bars and spread split by Models, Projects, Category or Work type, as on macOS.
  Category and Work type group each project folder by rules in
  `%LOCALAPPDATA%\AI Meter\overrides.json` (`projectRules`, the same format as macOS; scratch and
  home folders are grouped automatically, unmatched folders appear as Other projects / Unsorted),
  re-read on every refresh. With a project-based split, Standard and Expanded list a section per
  category (or work type) with its projects. Rules that cannot apply are skipped and reported by a
  warning in the panel header. Plan corrections (`planOverrides`) apply on macOS only.
  Chart choices are kept across launches, as on macOS. Esc or clicking elsewhere closes it unless pinned.
- **Settings**: Panel appearance, Dock & visibility, Providers, Privacy & sign-in, and Startup & sync.
  Background opacity runs from 65% to 100% (92% by default), previews while dragging, and
  saves when released. It changes the panel background only; text and detail popouts stay
  readable. Reduced-transparency preferences use a solid background where WebView2 supports them.
- **Tray**: Open panel, Show dock, Dock style, Density, Start at login, Refresh now, Quit.

### Ratings, value and retained history

**Refresh now** reloads model ratings. Included ratings follow app updates; customized legacy ratings and explicit `model-capabilities.override.json` files keep precedence. The panel shows the selected catalog date, warnings, estimated recommendations and models not yet rated. See [catalog selection](../docs/SNAPSHOT.md#model-capabilitiesjson).

Activity includes **All time**, covering every retained daily observation rather than a rolling one-year export. Recent fine and hourly buckets remain bounded. A full 53-week calendar is available at every panel width and scrolls horizontally when needed. Lines includes a total series as well as model/project series. Solid segments require interval coverage; dashed segments connect observations across incomplete coverage without inserting zero usage into missing days.

The first scan after upgrading the history cache rereads available logs with fresh deduplication so old hashes cannot suppress recoverable records. Previous cache bytes and retained totals are preserved. Where old deleted-file history overlaps the rescan without enough identity information to compute an exact union, the larger whole daily model row acts as a conservative floor; values are not added twice. Older coverage therefore remains explicitly partial, and records that no longer exist cannot be recreated.

**API value** is a standard base-rate equivalent computed from recorded input, output, cache-read and cache-write tokens. It is not a bill or plan savings. Missing prices remain explicitly unpriced; known Claude cache-write prices produce a range when logs do not retain whether the cache used five-minute or one-hour retention. Request context-length premiums, service tiers and regional modifiers cannot be recovered from daily aggregates. **Cursor reported cost** is shown separately in dollars converted from provider-reported cents and is not added to the API-equivalent estimate. The former generic **Value** tile covered only Cursor cost.

Cursor activity and Usage Sources show shortened account labels. **Hide account emails** replaces them with numbered labels. Each history still belongs to its original account, including when two labels share a suffix or a new account appears.

Weekly quota charts preserve observed usage across early refills and expand the percentage axis beyond 100%. A newly reported week after the prior scheduled deadline starts a new total; a revised future deadline alone does not erase history. Banked-reset counters plus a weekly usage drop identify a refill. Other drops may be a global reset or a provider correction, so their cumulative usage and allowance are labeled as estimates. Exact spending between polls is not reconstructed. New history records account identity; older unverified provider readings remain separately visible and do not train the cumulative total or forecast. Raw overage values are retained for charts while quota headroom remains bounded. Paid extra-usage and credit dollars stay separate from quota percentages.

## Build and install (on the PC)

Clone the repository into any writable folder. The build finds the `windows` crate relative to its script and uses the MSVC Rust toolchain. Install Microsoft C++ Build Tools and WebView2 as described in [Tauri's prerequisites](https://v2.tauri.app/start/prerequisites/#windows). See [the Codex setup guide](../docs/CODEX-SETUP.md) for a first launch with renewal and sync disabled.

Dependencies are pinned by the committed `windows/Cargo.lock`; the build wrapper and CI pass `--locked`, so a build that would change the lockfile fails instead of resolving new versions. Update dependencies deliberately with `cargo update` and commit the lockfile.

Windows blocks script files by default. Each command below allows the one script it runs and leaves
your settings alone. A computer managed by an employer or school may still block them.

```powershell
# From the repository root. Release build (retries rustc crashes):
powershell -NoProfile -ExecutionPolicy Bypass -File .\windows\scripts\build.ps1
# Unit tests:
powershell -NoProfile -ExecutionPolicy Bypass -File .\windows\scripts\build.ps1 -Test
# Offline build-wrapper regression tests:
powershell -NoProfile -ExecutionPolicy Bypass -File .\windows\tests\build-script.tests.ps1
# Optional, from elevated PowerShell after quitting AI Meter. Copy, task, firewall, start:
powershell -NoProfile -ExecutionPolicy Bypass -File .\windows\scripts\install.ps1
```

`install.ps1` copies `ai-meter.exe` and `ai-meter-cli.exe` to `%USERPROFILE%\AIMeter`, registers the
**AI Meter** Scheduled Task (at logon, interactive, no time limit), adds the inbound firewall rule
*AIMeter-Sync-Tailscale* (TCP 47823, remote 100.64.0.0/10, this executable only) and starts the app.
The task also fires every 15 minutes, so a crashed or quit app is relaunched within 15 minutes;
while the task's own copy is running, Task Scheduler ignores the repeat. Turning off **Start at
login** in the app disables the task, including the relaunch.

**Why it stopped:** `app.log` records each start (`start pid … v… <flags>`), each explicit quit with
its source (tray menu, panel Quit button, or `--quit` from another launch), each clean `exit pid …`,
any `panic on thread … at <file:line>`, and any `native crash on thread …: <fault> at <address>
(<module+offset> | not inside any loaded module)` written just before Windows Error Reporting takes
over. If a start has no matching exit, check Windows Event Viewer for an Application Error
and look for a local dump if Windows Error Reporting is configured to save one. Keep dumps private.
For the scheduled task, the last result reads `0x0` after a quit, `0x65` (101) after a panic and `0x41301` while it runs.

Build outputs stay in `%USERPROFILE%\AIMeter\target\release`, compatible with the installer. The build wrapper returns Cargo's exit code. You can run those built executables directly for local use without the elevated installer. The installer replaces a global scheduled task/firewall rule and stops running copies; multi-user/domain installation has not been verified.

## Update

Updates are manual, and the Windows app does not check for them. To hear about changes, choose
**Watch** on the GitHub page.

1. Quit AI Meter: right-click its tray icon and choose **Quit AI Meter**.
2. In the folder you cloned, get the new source and build it:

   ```powershell
   git pull --ff-only
   powershell -NoProfile -ExecutionPolicy Bypass -File .\windows\scripts\build.ps1
   ```

3. If you used `install.ps1` before, run it again from an elevated PowerShell in the same folder. It
   replaces the old copy and starts the new one. If you start the built program yourself, start it again.

   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File .\windows\scripts\install.ps1
   ```

If you downloaded a source ZIP, download the new one and do steps 2 and 3 from its folder, without
`git pull`. Your settings and history are kept.

## Uninstall

Follow this order. The first steps need the app, so do them before you remove it.

1. **Disconnect plan calibration.** Open **Settings → Tools → Local plan estimates** and choose
   **Disconnect this profile** for Claude and for Codex if they say Connected. If you skip this, Claude
   Code and Codex keep trying to send usage counts to an app that is gone. This disconnects only the
   sign-in shown there. If you connected another Claude profile earlier, remove its settings by hand as
   described in the last paragraph of [the Mac steps](../docs/INSTALL.md#delete-the-saved-data-too).
2. **Unpair the iPhone.** In the iPhone app, open **Devices** and swipe left on this PC to delete it.
   Removing the last device also deletes the token from the phone.
3. **Turn off Tailscale Serve** if you set it up for the iPhone. Run `tailscale serve status`. If it
   shows `http://127.0.0.1:47823`, run `tailscale serve --https=443 off`. If the status
   lists anything else on port 443, that may be turned off too, so check first.
4. **Quit AI Meter** from its tray icon.
5. **Remove the app.** Open an elevated PowerShell in the source folder. The first command only lists
   what would go. The second removes it.

   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File .\windows\scripts\uninstall.ps1 -WhatIf
   powershell -NoProfile -ExecutionPolicy Bypass -File .\windows\scripts\uninstall.ps1
   ```

   This removes the **AI Meter** scheduled task, the `AIMeter-Sync-Tailscale` firewall rule, and
   `ai-meter.exe` and `ai-meter-cli.exe` in `%USERPROFILE%\AIMeter`. If you never ran `install.ps1`,
   it removes the task that **Start at login** made, if there is one.

What stays: your provider sign-ins, your saved data, and the build files in `%USERPROFILE%\AIMeter`
(`target` and `build.log`), which you can delete by hand.

### Delete the saved data too

This is optional. **It deletes your saved history for good.** Some of it cannot be rebuilt, because the
original logs may be gone. Add `-RemoveUserData` to the uninstall command, with `-WhatIf` first to see
the list. It deletes:

| What | Where |
|---|---|
| Settings, usage history, limit history, saved accounts, logs | `%LOCALAPPDATA%\AI Meter` |
| Browser files for the app's windows | `%LOCALAPPDATA%\app.aimeter.windows` |
| Sync token, device ID, list of your devices, your own model ratings | `%USERPROFILE%\.ai-meter` |
| Snapshot for other tools | `%USERPROFILE%\.claude\ai-meter.json` |

The script stops without changing anything if it finds plan calibration still connected in a standard
profile folder. It does not check custom Claude or Codex folders in other places, so disconnect those
first. If you use `CLAUDE_CONFIG_DIR`, delete `ai-meter.json` in that folder yourself.

If the data is already gone and calibration is still connected, see the last paragraph of
[the Mac steps](../docs/INSTALL.md#delete-the-saved-data-too). The settings files are the same on Windows.

## Command line

`ai-meter-cli.exe` (console) and `ai-meter.exe` (GUI; attaches to the parent console) accept:

| Flag | |
|---|---|
| `--check [codex claude cursor antigravity] [--verbose] [--redact]` | read limits now |
| `--recover-activity-days` | prepare an offline civil-day candidate; see [guarded recovery](../docs/WINDOWS-HISTORY-RECOVERY.md) |
| `--activity` | scan local logs (timed), Codex account history, Cursor events |
| `--snapshot [--no-peers]` | refresh everything, write `ai-meter.json`, print it |
| `--probe` | response structure with strings redacted |

GUI launches require an interactive Windows desktop. SSH, session 0, noninteractive scheduled
jobs and launches whose desktop status cannot be determined exit with code 2 before creating
windows or starting the provider engine. GUI control forwarding is supported only within the
same Windows session; it does not control another desktop session. The console CLI remains
available for its explicit data commands.

A second launch of `ai-meter.exe` in that desktop session forwards `--panel`, `--close-panel`, `--density <d>`, `--dock-mode <m>`,
`--refresh`, `--tip <provider>` or `--quit` to the running instance. A second launch with no
arguments opens the panel; `--autostart` (passed by the Scheduled Task) does nothing.

## Where things live

| Path | |
|---|---|
| `%USERPROFILE%\.claude\ai-meter.json` | the snapshot, written atomically after refreshes |
| `%USERPROFILE%\.ai-meter\` | `device-id`, `sync-token` (shared secret), `peers.json`, `model-capabilities.json` |
| `%LOCALAPPDATA%\AI Meter\` | settings, log-scan caches (per-file offsets plus an archive of deleted transcripts), Cursor events, Codex and Claude accounts, `quota-accounts-v1.json` (local Cursor and Antigravity quota metadata), `burn-history.json` (35 days of limit readings), `app.log` |

## Sources

Codex: `codex app-server --listen stdio://` (the npm `codex.cmd` shim is resolved to the native
binary it wraps), for the default folder (`%USERPROFILE%\.codex`, or `CODEX_HOME`) and then for
each other `%USERPROFILE%\.codex-*` folder with an `auth.json`, with `CODEX_HOME` set for that
process only. The other folders update their saved accounts every 3 minutes; the headline stays on
the default folder's login. Claude: every Claude Code sign-in on the PC, read with the OAuth usage endpoint:
the default config folder (`%USERPROFILE%\.claude`, or `CLAUDE_CONFIG_DIR`), other
`%USERPROFILE%\.claude-*` folders with a saved `.credentials.json` and any folders listed in
`claude_config_dirs` in `settings.json`. Each sign-in is an account row with its own windows; an
expired one offers **Sign In…**, which opens `claude auth login` with that folder as
`CLAUDE_CONFIG_DIR`. The dock, tray and card headline show the sign-in for the account the Claude
desktop app last signed in with (the plain `lastKnownAccountUuid` in `%APPDATA%\Claude\config.json`;
Desktop's own sign-in is never read).
After a redeemed reset the usage endpoint can keep reporting the old window while Claude Desktop
already shows the new one. When Desktop's own samples for the sign-in's organization
(`%APPDATA%\Claude\plan-usage-history.json`, percentages only, written when its usage view opens)
drop inside the API's current week or 5 hours, that window shows Desktop's latest figure without
a reset time, labelled "From Claude Desktop". A single lower sample is not enough, since usage
normally grows after an older sample. Same rule as the Mac.
When Desktop names an account without a local Code sign-in, AI Meter can show a matching synced
reading with its original read time and source health. Without either, usage is unavailable and
the panel offers a one-time Code sign-in setup; another account's limits never fill that headline.
The pinned/default fallback applies only when Desktop's account identity is unavailable. Identity
metadata is checked on the existing 15-second scheduler, so switching accounts or linking a Code
sign-in requests a refresh without waiting for the normal five-minute usage interval. An old
in-flight read cannot restore the previous account's headline. Saved account history is retained.
Proven duplicate account/organization folders are tried sequentially only after authentication failure.
Sign-in opens a provider-owned console/browser flow on request; no model turn or automatic renewal runs.
HTTP 429 is shown as usage throttling, with a durable retry deadline shared by app and CLI reads on this computer. Cursor: the app's session in `state.vscdb`. Antigravity: its local language server
(found by process command line; loopback ports only). Local logs: `projects` in the default Claude
folder, `%USERPROFILE%\.claude` (Claude Desktop's Code tab writes there whichever account it uses)
and every other Claude Code sign-in folder above, and `sessions` + `archived_sessions` in every
Codex folder above, scanned incrementally on background threads with byte prefilters. A message
repeated in two Claude folders counts once. Claude activity covers the PC, not each account.

## Sync

The listener binds only to this PC's Tailscale IPv4 and to 127.0.0.1, on port 47823 and serves `/v1/snapshot` and
`/v1/health` with `Authorization: Bearer <sync-token>`; anything else gets 401/404. The token is
only ever sent to Tailscale IPv4 hosts in `peers.json` and to online tailnet devices owned by the same Tailscale
user (never to nodes shared in by others). Healthy peers are polled every 5 minutes. Failed peers retry independently after 30, 60, 120, then 300 seconds from attempt start, checked on a 15-second scheduler tick. A scheduler gap of at least 30 seconds requests a peer-only refresh without bypassing provider cooldowns. A peer's reading
fills in when this PC cannot read a provider, or replaces ours when it is fresher for the same
known account (shown as "Reading from …", with gray meters and "via <device>" in the chip, dock
and tray). A peer's reading counts as current only while its own read is at most 10 minutes old,
like this PC's; after that it is last known. An email-only login superseded by a newer reading of
the same email with a known type or workspace stays in the cache as history but is not listed,
counted or exported. The snapshot adds `claude_accounts`, `device` on
cached accounts, `activity.device_hours` (UTC hours, eight days) and `activity.device_fine` (UTC
5-minute buckets by model, 48 h). `ai-meter.json` is readable only by the signed-in user.

## Privacy

Tokens, cookies and CSRF values stay in memory for one bounded read and are never logged, stored or
put in the snapshot; message text is never read into the ledgers. "Hide account emails" masks
emails in the UI. Verification screenshots (`screenshots/`) are ignored by git.

## Create the sync token

You need this only to share readings between your own devices. If another computer already has a token,
copy its `.ai-meter\sync-token` file to the same place here instead. They must all use the same one.
Otherwise paste this into PowerShell. It makes a random token in a file that only your user account can
read, and it stops if a token is already there:

```powershell
& {
  $ErrorActionPreference = "Stop"
  $folder = Join-Path $env:USERPROFILE ".ai-meter"
  $file = Join-Path $folder "sync-token"
  if (Test-Path -LiteralPath $file) { throw "A sync token already exists: $file" }
  $bytes = New-Object byte[] 32
  [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
  New-Item -ItemType Directory -Path $folder -Force | Out-Null
  New-Item -ItemType File -Path $file | Out-Null
  icacls $file /inheritance:r /grant:r "${env:USERDOMAIN}\${env:USERNAME}:F" | Out-Null
  if ($LASTEXITCODE -ne 0) { Remove-Item -LiteralPath $file; throw "Could not limit access to $file" }
  [IO.File]::WriteAllText($file, -join ($bytes | ForEach-Object { $_.ToString("x2") }))
}
```

Treat the token like a password. For the iPhone, see [its guide](../ios/README.md#connect).

## Build identity

Settings and `--version` show the source commit and build profile alongside the
release version. `device.build` in the snapshot also includes the UTC build time
and whether tracked source was modified. Unknown provenance stays explicit;
matching version numbers alone do not prove two machines run the same source.
