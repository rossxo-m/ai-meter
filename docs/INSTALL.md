# Install AI Meter

AI Meter is a multi-provider derivative of [Codex Meter](https://github.com/emmepra/codex-meter). It monitors Codex, Claude, Cursor and Antigravity using each provider's own CLI or app sign-in. Published packages will be listed on the [releases page](https://github.com/rossxo-m/ai-meter/releases). There are none yet, so build the app from source. Local source builds may contain changes newer than the latest published version; compare their source commit and build date as well as the version number.

For a setup prompt you can paste into your own local Codex, see [CODEX-SETUP.md](CODEX-SETUP.md).

## macOS requirements

An Apple Silicon Mac running macOS 13 or later, Git, and Xcode Command Line Tools with Swift 5.9 or later are needed to build from source. Intel and older macOS releases have not been verified. Install and sign in to the provider tools you want to monitor: Codex CLI for Codex, Claude Code CLI for Claude, Cursor app for Cursor, and the running Antigravity app for Antigravity. Missing providers show unavailable readings rather than zero.

From a source checkout, run:

```sh
xcode-select --install  # only if Command Line Tools are missing
./scripts/install.sh
```

The installer builds, verifies and copies `AI Meter.app` to `~/Applications` by default. Quit any running copy of AI Meter first. For another writable Applications directory, add `--destination "/path/to/Applications"`.

The app is ad hoc signed and not notarized. macOS may block its first launch; use **System Settings → Privacy & Security → Open Anyway** only after checking the source and package you chose to trust. See [Apple's opening-app guidance](https://support.apple.com/en-us/102445).

## Claude Desktop accounts

AI Meter follows the account identifier Claude Desktop saves locally, checking for changes on its existing 15-second clock. Each Desktop account needs a matching Claude Code sign-in once; Desktop's own credentials and cookies are not copied. A new account without a matching sign-in shows unavailable usage and a setup action. An expired matching sign-in offers renewal. Earlier accounts remain in saved history and never supply the newly selected account's quota. Verified Claude readings use the account and organization pair, so two organizations can share the same display labels without sharing quota, planning history, or account categories. Earlier display-keyed readings remain historical evidence. On macOS, a peer can supply the Desktop headline when the cache has a verified peer reading and identifies a single organization for Desktop's account UUID. That reading retains the peer's time and source label.

## Data and sync

AI Meter stores local usage caches and writes `~/.claude/ai-meter.json`, which can contain account and usage metadata. It has no project backend or app analytics. The optional `--probe` command prints provider response structure with all string values redacted. Optional peer sync binds to a Tailscale IPv4 address and can also serve a loopback listener for Tailscale Serve. Both require the same 32-byte token encoded as exactly 64 hex digits in `~/.ai-meter/sync-token`; see [the snapshot schema and transport](SNAPSHOT.md). Claude sign-in opens the provider-owned `claude auth login` flow only when requested; AI Meter never starts a model turn or automatically renews credentials.

### Create the sync token

You need this only to share readings between your own devices. Run it once, on one Mac. It makes a random token in a file that only your user account can read, and it stops with an error if a token is already there:

```sh
mkdir -p ~/.ai-meter && chmod 700 ~/.ai-meter
(umask 077; set -C; openssl rand -hex 32 > ~/.ai-meter/sync-token)
```

Copy that file to the same place on your other computers. They must all use the same token, so do not make a second one. Treat it like a password. If your first computer is a PC, use the [Windows command](../windows/README.md#create-the-sync-token) instead.

The [read-only iPhone companion](../ios/README.md) requires a separate iOS development build and Tailscale HTTPS access to a Mac or PC running AI Meter. Its setup and device-signing requirements are in the companion guide.

## Update

Updates are manual for now. **Check for Updates** cannot find an update, and may show an error, until a version is released. To hear about changes, choose **Watch** on the GitHub page.

1. Quit AI Meter: open its **…** menu and choose **Quit AI Meter**.
2. In the folder you cloned, get the new source and install it over the old app:

   ```sh
   git pull --ff-only
   ./scripts/install.sh
   open "$HOME/Applications/AI Meter.app"
   ```

If you installed somewhere else, add the same `--destination` as before. If you downloaded a source ZIP, download the new one and run `./scripts/install.sh` from its folder. Your settings and history are kept. Update the [Windows](../windows/README.md#update) and [iPhone](../ios/README.md#update) apps separately.

## Uninstall

Follow this order. The first steps need the app, so do them before you remove it.

1. **Disconnect plan calibration.** Open **Settings → Providers → Plan calibration (advanced)** and choose **Disconnect** for every profile that says Connected. If you skip this, Claude Code and Codex keep trying to send usage counts to an app that is gone. If none says Connected, go on.
2. **Unpair the iPhone.** In the iPhone app, open **Devices** and swipe left on this Mac to delete it. Removing the last device also deletes the token from the phone.
3. **Turn off Tailscale Serve** if you set it up for the iPhone. Run `tailscale serve status`. If it shows `http://127.0.0.1:47823`, run `tailscale serve --https=443 off`. If the status lists anything else on port 443, that may be turned off too, so check first.
4. **Remove the app.** Turn off **Settings → General → Launch at login**. Quit AI Meter, then move `AI Meter.app` from `~/Applications` (or the folder you chose) to the Trash.

Your provider sign-ins are not touched. Neither is your saved data, so you can install again later and carry on.

### Delete the saved data too

This is optional. **It deletes your saved history for good.** Some of it cannot be rebuilt, because the original logs may be gone. Quit AI Meter first.

| What | Where |
| --- | --- |
| Usage history, limit history, project rules | `~/Library/Application Support/AI Meter` |
| Wait times between Claude reads | `~/Library/Caches/AI Meter` |
| Settings and saved accounts | Preferences named `io.github.rossxo-m.ai-meter` |
| Sync token, device ID, list of your devices, your own model ratings | `~/.ai-meter` |
| Snapshot for other tools | `~/.claude/ai-meter.json`, or in your `CLAUDE_CONFIG_DIR` folder if you use one |

```sh
rm -r ~/Library/Application\ Support/AI\ Meter ~/Library/Caches/AI\ Meter
defaults delete io.github.rossxo-m.ai-meter
rm -r ~/.ai-meter
rm ~/.claude/ai-meter.json
```

"No such file" means that part was never created. Do not delete `~/.claude` or `~/.codex` themselves. They belong to Claude Code and Codex.

If you already removed the app without step 1, install it again and disconnect. If you also deleted the data, remove the settings by hand. In `config.toml` in your Codex folder, delete everything from `# BEGIN AI METER LOCAL PLAN TELEMETRY v1` to the matching `# END` line. In `settings.json` in your Claude Code folder, delete the `env` lines that start with `OTEL_` and the `CLAUDE_CODE_ENABLE_TELEMETRY` line, unless you added them yourself. Then delete `settings.json.ai-meter-telemetry.json` beside it.

The build and release signing requirements are in [RELEASING.md](RELEASING.md). Windows instructions are in [windows/README.md](../windows/README.md).
