# Security and privacy

AI Meter runs on your own computer, next to your AI provider sign-ins. This page says what it reads, what it sends and where, what it saves, and what it trusts. It was checked against the code on 31 December 2026, version 0.6.0.

## Report a security problem

Report it privately on GitHub: [open a private report](https://github.com/rossxo-m/ai-meter/security/advisories/new). You need a GitHub account. Only you and the maintainers can see the report.

Please do not put details of a security problem in a public issue. If the private form is not available, open an issue that says only that you have a security report, and wait for a private way to send it.

Say which version and platform you use, what happens, and how to repeat it. Never send tokens, sign-in files, account emails or real usage snapshots. Made-up examples are enough.

## The short version

- There is no AI Meter server, account or analytics. The app talks to your providers, to a few public feeds, and to your own devices if you set that up.
- It uses the sign-ins your provider tools already have. It never asks for a provider password or key, and it does not renew provider tokens itself.
- It does not write provider tokens to its own files, its log or the data it shares between your devices.
- It never starts a model turn and never redeems a reset credit.
- It reads usage details from local logs, such as times, models and token counts. It does not save your prompts or the replies.

## Provider sign-ins

| Provider | What AI Meter reads | Where the sign-in is sent |
| --- | --- | --- |
| Claude | Claude Code's saved sign-in: `.credentials.json` in `~/.claude` and `~/.claude-*` folders, any extra folders you set, and on a Mac the `Claude Code-credentials` Keychain items | Only to `api.anthropic.com`, to check whose sign-in it is and to read usage |
| Cursor | The Cursor app's sign-in, read-only, from its `state.vscdb` database. On a Mac, also from the Keychain if you allow it | Only to `cursor.com`, to read usage and usage events |
| Codex | AI Meter starts the Codex program already on your computer and asks it for account, limit and usage details | AI Meter sends nothing itself. The Codex program uses its own sign-in |
| Antigravity | A temporary key that the running Antigravity app gives its local service | Only to `127.0.0.1`, which is your own computer |

- **How long tokens are kept.** Claude and Cursor tokens stay in memory for one bounded read. One read can take several requests, for example when Cursor history has many pages. The Cursor Keychain setting below is an exception.
- **How they are sent.** Requests to Claude and Cursor use HTTPS and refuse redirects, so a token is not passed on to another site.
- **Claude sign-in.** If you choose to sign in, AI Meter opens Claude Code's own `claude auth login`. Claude Code saves the result, not AI Meter. To tell accounts apart, AI Meter reads the account name and IDs in Claude Code's settings and one account ID in Claude Desktop's settings. It also reads the usage percentages Claude Desktop saves, and usage details such as times, models and token counts from the logs of Claude Desktop's local agent sessions. It does not save the messages in those logs. It does not read Claude Desktop's sign-in.
- **Claude account check on a Mac.** To avoid asking Claude every time, the Mac app saves the account's email, IDs and plan with a one-way fingerprint (SHA-256) of the token. The token cannot be read back from it.
- **Cursor Keychain access on a Mac.** Some Cursor versions encrypt their sign-in with a key in the Keychain. AI Meter asks for it only after you turn on **Read Cursor sign-in from Keychain** or choose **Try Again**. The key stays in memory until AI Meter quits or you turn the setting off. If the key does not work, AI Meter looks for a Cursor sign-in saved in the Keychain and keeps that in memory for up to 10 minutes.
- **Codex folders.** AI Meter regularly runs Codex for the default folder and for the `~/.codex-*` folders that have an `auth.json`. It may read an extra folder less often than the default one. The Codex program may renew that folder's sign-in while it runs. On a Mac, AI Meter also opens `auth.json` to match saved history to an account. It keeps the account ID and email from it, not the tokens.
- **Antigravity's local service** uses a certificate it made itself. AI Meter accepts that only for `127.0.0.1`.

AI Meter trusts the provider programs it finds on your computer. It does not check who published them.

## Files on your computer

AI Meter saves settings, usage history and limit readings in your user folder. They can include account emails, plan names, project folder names, model names and token counts. The [Mac](INSTALL.md#uninstall) and [Windows](../windows/README.md#uninstall) guides list the exact places.

- The snapshot, `ai-meter.json` in your Claude Code folder, is saved so that only your user account can read it. On Windows this is set just after the file is written and can fail. Other programs you run can read the file.
- **Hide account emails** changes what is shown on screen. It does not change the saved files or what your devices share.
- These files are not encrypted by AI Meter. Someone who can use your computer account can read them.

## Sharing between your devices

Sharing is off until you create a sync token. It works through your own Tailscale network. See [the sync details](SNAPSHOT.md#sync-transport).

- The app listens on port 47823, on this computer's Tailscale address and on `127.0.0.1`. It does not listen on your Wi-Fi or public address.
- Every request for data needs the token. Without the right token, no usage data is returned.
- What is shared is the snapshot. It includes usage, limits, plans, credit balances and reported costs, account emails and IDs, workspace names, project folder names, model names, the times you were active and the device name. Provider sign-in tokens are never in it.
- All your devices use the same token. Treat it like a password: anyone who has it and can reach your device can read the snapshot.
- Mac and Windows computers send the token and the snapshot to each other over plain HTTP and rely on Tailscale to encrypt it. Keep Tailscale connected while sharing is set up.
- A Mac contacts only the addresses in `~/.ai-meter/peers.json`. Windows also contacts other online devices that belong to the same Tailscale user, but not devices other people shared with you. It sends them the sync token even if they do not run AI Meter, so set up sharing only if you trust every device on your Tailscale account.
- Limits read on another device are labelled with its name. Combined activity totals add your devices together. AI Meter trusts devices that have the token to report honestly.

### iPhone

- The iPhone app is read-only. It connects only over HTTPS to a `.ts.net` name, checks the certificate as usual and refuses redirects. Use Tailscale Serve for this, never Funnel, which would open it to the internet.
- The pairing code contains the sync token. Do not share it or leave it in a screenshot. If you copy it, the Mac app clears it from the clipboard after one minute, if AI Meter is still running and nothing else was copied.
- The token is kept in the iPhone's Keychain, on that phone only, and can be read only while the phone is unlocked. Saved readings are encrypted while the phone is locked and are left out of backups.

## Plan calibration

AI Meter estimates how many tokens each limit allows. For Cursor and Antigravity it learns from usage details it can already read. This is on from the start, and you can pause it in the settings.

For Claude Code and Codex, sending usage counts is off until you choose **Connect locally**. AI Meter then adds settings to that profile, so the tool sends usage counts to AI Meter on your own computer.

- AI Meter starts listening when a profile is connected, on `127.0.0.1:4319` only. On a Mac it stops when you quit AI Meter, even if you disconnect earlier. On Windows it stops when you quit, or when no profile is connected. Every message needs a separate random token that AI Meter made for this. It is not a provider sign-in.
- That token is saved in AI Meter's own data and in the settings of each profile you connect.
- Claude Code sends usage numbers with labels such as the model, session, account ID and email. Codex can also send details about tool use. AI Meter turns off sending prompts and replies in the Codex settings it adds. It keeps token counts, model names, times and one-way hashes of IDs, and drops the rest.
- If you already have telemetry settings that conflict, AI Meter leaves them alone and does not connect.
- **Disconnect** (on Windows, **Disconnect this profile**) removes only what AI Meter added.

## Public feeds

These requests carry no sign-in. As with any website, the site can see your internet address.

| Site | Why | Usually |
| --- | --- | --- |
| `claude-resets.com` | News of limit resets. It is read whichever providers you show, and there is no setting to turn it off | Every 10 minutes |
| `x.noodl3.net` (Mac only) | Codex reset posts. Turn it off in Settings → Providers → **Codex reset announcements**. Do that before you hide Codex, because the requests go on while it is hidden | Every 30 minutes |
| `raw.githubusercontent.com`, `github.com`, `cursor.com`, `antigravity.google` | What's new, for the providers you have turned on | On Windows, every 6 hours, or 30 minutes after a failure. On a Mac, only when you open **What's new**, with the same minimum gaps, or when you press its refresh button |
| `api.github.com` (Mac only) | Checks for a new AI Meter version. If you choose to update, the files come from `github.com`. Turn the check off in Settings → General → **Automatically check for updates** | Every 6 hours |

Some feeds are also read when you start AI Meter or refresh.

The first two sites are run by third parties, not by the providers. AI Meter rejects replies that are too large and shows the content as text. A post can have a link, which opens in your browser only if you click it. AI Meter cannot check that a post is true. When `claude-resets.com` reports a reset for everyone, AI Meter shows those limits as reset until it reads the provider again. Treat reset news as a notice, not proof.

## Updates and builds

- **Build from source.** No version has been released here yet. When you build AI Meter yourself, you are trusting the source code you download.
- **Mac:** an update installs only after you click. The included updater, Sparkle, requires a valid Ed25519 signature on both the update list and the download. The app has an ad hoc signature. It is not signed with an Apple Developer ID or notarized, so macOS cannot tell you who made it.
- **Windows:** there is no update check. The programs are not signed.
- The build downloads other people's code: Sparkle on a Mac, checked against a fixed checksum, and Rust packages on Windows, fixed by `windows/Cargo.lock`.

## Windows

- `install.ps1` needs administrator rights. It adds a scheduled task that runs AI Meter as you, without administrator rights, and a firewall rule for port 47823. The rule applies only to AI Meter and to Tailscale addresses. The task starts AI Meter when you sign in and again within 15 minutes if it is not running. Turn off **Start at login** to stop that.
- The panel shows pages that are part of the app. Its content rules block scripts and connections from websites. Links open in your browser.
- Cursor and Claude sign-ins come from the files listed above. AI Meter does not use the Windows Credential Manager.

## What this does not protect against

- Someone, or a program, already running as you on your computer. They can read the same files AI Meter can.
- A provider tool, Tailscale, macOS, iOS or Windows that has been tampered with.
- A provider changing what it reports. AI Meter shows what it is given.

This page describes how the app is meant to work and what was checked in the source. It is not a penetration test and does not promise that there are no flaws.

## Older reviews of Codex Meter

AI Meter is a fork of [Codex Meter](https://github.com/emmepra/codex-meter). The two notes below are about that app, before this fork added Claude, Cursor, Antigravity, sync, the iPhone app and Windows. They are kept as history and do not cover AI Meter.

### Focused review of Codex Meter 0.5.1, 26 September 2026

Reviewed the RSS parser and fetcher, release checker, CLI discovery and process handling, installation/packaging scripts, and release workflow against the 0.5.1 source. Actions are pinned by commit; publishing is isolated from pull-request jobs. The reviewed 0.5.1 version had no third-party runtime library. Version 0.5.3 introduces Sparkle 2.10.0, pinned by distribution checksum; it is a new runtime trust dependency.

One resource-exhaustion hardening gap was found: the update response's 2 MiB limit was checked only after `URLSession.data(for:)` had buffered the full body. The follow-up implementation reads a byte stream, rejects oversized declared lengths, and stops when the actual body exceeds 2 MiB, including responses without a content length. **This hardening is included from 0.5.2; it is absent from 0.5.1 and earlier.** Regression checks cover the exact limit and early rejection without draining an oversized stream.

The offline regression suite passed. A scan of tracked working-tree files found no matches for selected common private-key, GitHub-token and API-key formats; this was not a complete historical secret audit. No direct remote code-execution path was identified in the reviewed code. This is a bounded source review, not a penetration test or a guarantee that no vulnerabilities exist; upstream CLI/macOS vulnerabilities and compromised local installations were not audited.

### In-app updater check of Codex Meter 0.5.3

An isolated app copy with a separate bundle identifier was updated from fixture version 0.5.2 to 0.5.3 using the production Sparkle integration and a localhost feed signed with the project key. The native Install Update and Install and Relaunch flow completed; the replaced bundle version and relaunched process were checked. Changing the signed feed's title without re-signing produced Sparkle's invalid-signature error and cancelled the update. The localhost URL and transport exception exist only in the ignored test fixture, never in the production bundle. Installation requiring administrator authorization and a translocated/read-only app were not exercised.
