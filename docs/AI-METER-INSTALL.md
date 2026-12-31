# Install AI Meter for macOS

This package contains AI Meter, a multi-provider derivative of [Codex Meter](https://github.com/emmepra/codex-meter). Source and changes live in [rossxo-m/ai-meter](https://github.com/rossxo-m/ai-meter).

Requires an Apple Silicon Mac running macOS 13 or later. Quit AI Meter, move `AI Meter.app` to `~/Applications`, then open it. The package is ad hoc signed and not notarized. Its version and exact source commit are in `BUILD-INFO.txt`.

Sign in through each provider's own CLI or app. AI Meter reads Codex CLI, Claude Code, Cursor and the running Antigravity app; it never asks you to paste credentials. Missing or stale readings are labeled. Claude sign-in opens the provider-owned `claude auth login` flow only when requested; AI Meter does not start model turns or automatically renew credentials.

Usage caches stay on your device. The app writes a usage snapshot to `~/.claude/ai-meter.json`. Configured Tailscale peers can exchange usage metadata with the shared sync token; see [snapshot and sync details](https://github.com/rossxo-m/ai-meter/blob/main/docs/SNAPSHOT.md).

Look for published builds on the [releases page](https://github.com/rossxo-m/ai-meter/releases). The in-app updater requires a signed feed and a signed update archive. Building a ZIP alone does not publish an update.

For source builds, run `./scripts/install.sh` from the repository after quitting AI Meter. To update or uninstall, follow [the installation guide](https://github.com/rossxo-m/ai-meter/blob/main/docs/INSTALL.md#update). Disconnect plan calibration in the app before you remove it.
