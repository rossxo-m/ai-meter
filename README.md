# AI Meter

See how much of your **Claude, Codex, Cursor and Antigravity** plans you have left, when each limit resets, and which projects used the most tokens. AI Meter runs in the macOS menu bar or Windows system tray. An optional iPhone companion shows readings from your desktop.

- **Check your limits.** Compare short and weekly windows across accounts. A saved reading shows when it was taken, so you can tell when a provider needs to reconnect.
- **Plan the next session.** See how your current pace compares with the time left before a reset. Label accounts Work or Personal to view them separately.
- **Explore usage.** Break down activity by day, model and project. Local logs and account-wide totals can overlap, so the app keeps them separate.

## Get started

Build from source using your own provider sign-ins. You can start with just one provider.

### macOS

On an Apple Silicon Mac running macOS 13 or newer, install the Xcode Command Line Tools and quit any running copy of AI Meter. The installer builds the app in the checkout and installs it in `~/Applications`. The first build downloads and verifies Sparkle.

```sh
git clone https://github.com/rossxo-m/ai-meter.git
cd ai-meter
./scripts/install.sh
open "$HOME/Applications/AI Meter.app"
```

Local builds are ad hoc signed and have no Apple notarization. See the [Mac installation guide](docs/INSTALL.md) for requirements and first launch.

### Windows and iPhone

- [Build the Windows app](windows/README.md) with Rust, Microsoft C++ Build Tools and WebView2.
- [Set up the read-only iPhone companion](ios/README.md) with Xcode and Tailscale HTTPS. The desktop app works independently.

## What the app reads

AI Meter uses your existing provider sign-ins to request usage information. It also reads usage metadata from local session logs. Some providers use undocumented endpoints that can change. A missing reading stays unknown.

**Keep your snapshot private.** The app writes a local snapshot to `~/.claude/ai-meter.json` by default. It can include account identifiers, project names and usage data. Hiding emails in the interface does not redact the file. [Peer sync](docs/SNAPSHOT.md) is optional.

[Features and data sources](docs/FEATURES.md) · [Usage coverage](docs/USAGE-SOURCES.md) · [Claude sign-in](docs/CLAUDE-USAGE.md) · [Setup with Codex](docs/CODEX-SETUP.md)

## Development

Run `./scripts/test.sh` for the offline Mac suite and `./scripts/build.sh` to build without installing. See [Contributing](CONTRIBUTING.md) for platform checks and [Releasing](docs/RELEASING.md) for package signing.

AI Meter builds on [Codex Meter](https://github.com/emmepra/codex-meter) by Matteo Prandi. See the [MIT license](LICENSE) and [asset notices](Resources/README.md).
