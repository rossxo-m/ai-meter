# Releasing AI Meter

AI Meter releases come from reviewed commits in `rossxo-m/ai-meter`. A `v<version>` tag
matching `VERSION` runs tests and packages `AI-Meter-<version>-macos-arm64.zip` in a draft
GitHub release. The tag workflow does not publish a release or hold a private signing key.

## Signing prerequisite

Set `AI_METER_SIGNING_ACCOUNT` locally to the Keychain account holding the AI Meter
Sparkle Ed25519 signing key. This value is needed only to sign a release.
`Resources/Sparkle-public-key.txt` holds the corresponding public key.
Release builds, packaging, tag CI and publication reject the upstream
Codex Meter public key. For each signed AI Meter release, check the app bundle's
`SUPublicEDKey` and `SUFeedURL`.
The feed must be `https://github.com/rossxo-m/ai-meter/releases/latest/download/appcast.xml`.
Keep the private key out of Git, GitHub Actions, and release assets. `scripts/create-appcast.py` refuses to sign when the
Keychain public key differs from the embedded public key. Keep a secure backup
of the private key outside the build machine.

`AI_METER_LOCAL_BUILD=1` (used by PR CI) still permits the upstream key for a local preview;
it cannot bypass release packaging or tag CI.
Run `python3 scripts/check-update-config.py` to check release configuration.

The historical `0.5.3` notes in `docs/releases/` describe upstream Codex Meter. For each new AI Meter
release, write matching notes and increment `VERSION` before tagging. `docs/AI-METER-INSTALL.md` is the
installation text included in AI Meter packages.

## Release sequence

1. Prepare a version bump and `docs/releases/<version>.md` in a PR. Run
   `./scripts/test.sh`, `./scripts/test-ui.sh` in a desktop session, and
   `./scripts/package-release.sh`. Inspect the built app and ZIP; local checks do not prove a
   published installation.
2. After review, merge the PR and run the build workflow manually on `main`. From the verified
   clean commit, create and push `v<version>` to `rossxo-m/ai-meter`.
3. Confirm the tag workflow created a draft with the ZIP and `SHA256SUMS.txt`. On the maintainer
   Mac holding the dedicated signing key, run `./scripts/publish-release.sh` from the same tagged
   commit. It verifies the archive, bundle version, source commit and embedded public key,
   signs the archive and appcast, then publishes the release.
4. Download the published ZIP, verify `shasum -a 256 -c SHA256SUMS.txt`, install it on a Mac,
   and check the signed update flow from an earlier AI Meter build. Windows installation has a
   separate build and validation path in `windows/README.md`.

The macOS package is ad hoc signed and not notarized. Sparkle signatures protect updates but do
not replace Apple Developer ID signing or notarization. If any source or asset changes after a
tag, use a new version and tag; do not move a published tag or replace its ZIP.
