# AI Meter (fork of Codex Meter)

Read `README.md` for product behavior, `docs/INSTALL.md` for setup, and `CONTRIBUTING.md` for changes.

For setting up another user's own installation through Codex, follow `docs/CODEX-SETUP.md`. Preserve their existing checkouts, app settings and provider history; use their own sign-ins and keep setup diagnostics local. Platform support and release-signing limits must remain explicit.

- Use English for app text, documentation, issues and pull requests.
- Submit changes through a pull request and check the GitHub Actions `build` result. Follow `docs/RELEASING.md` for versions and tags.

- Keep the app small and native. Do not add dependencies or background services without a concrete need.
- Keep usage unknown/stale states explicit. Budget calculations use quota points, not tokens or a measured usage history.
- Authentication belongs to each provider's own CLI or app. Claude and Cursor tokens are held only in memory for one bounded read, which can take several requests: never refresh, store or log them. Never log raw account responses, start model turns, or redeem reset credits.
- Cached Codex accounts may store only email, plan and the plan class derived from it (personal or workspace), quota windows, reset-credit count, reported usage-credit state/balance, token history and read time.
- The log scanner keeps only usage metadata (timestamps, models, token counts, hashed message IDs); never store message text.
- Claude sign-in renewal must go through the `claude` CLI itself; never refresh or write Claude Code's credentials directly.
- Run `./scripts/test.sh` and `./scripts/build.sh` for code changes. Verify UI changes on macOS when available; distinguish compilation from visual verification.
- Keep public documentation, examples, screenshots and fixtures free of personal paths, account details and real usage snapshots.
