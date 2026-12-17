# Install AI Meter

AI Meter is a multi-provider derivative of [Codex Meter](https://github.com/emmepra/codex-meter). It monitors Codex, Claude, Cursor and Antigravity using each provider's own CLI or app sign-in. Published packages are listed on the [releases page](https://github.com/rossxo-m/ai-meter/releases). Local source builds may contain changes newer than the latest published version; compare their source commit and build date as well as the version number.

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

The [read-only iPhone companion](../ios/README.md) requires a separate iOS development build and Tailscale HTTPS access to a Mac or PC running AI Meter. Its setup and device-signing requirements are in the companion guide.

To uninstall, quit AI Meter and remove `AI Meter.app` from the installation folder. Provider sign-ins and local usage caches remain.

The build and release signing requirements are in [RELEASING.md](RELEASING.md). Windows instructions are in [windows/README.md](../windows/README.md).
