# Contributing to AI Meter

Bug reports, small fixes, documentation improvements and usability feedback are
welcome. Use English for the app, documentation, issues and pull requests.

## Choose a change

Search existing [issues](https://github.com/rossxo-m/ai-meter/issues) first.
Use the [bug report or feature proposal forms](https://github.com/rossxo-m/ai-meter/issues/new/choose)
to describe a problem. For a larger feature or architectural change, discuss the
scope in an issue before investing in implementation. A small fix or typo can go
directly to a pull request; no separate issue is required.

Good starting points include reproducing an open bug, improving setup instructions
and reporting UI behavior on a macOS version or display setup you can test.

## Fork, implement, test

You do not need write access to this repository. Fork it on GitHub, then clone
your fork and create a branch (replace `YOUR-GITHUB-USERNAME` below):

```sh
git clone https://github.com/YOUR-GITHUB-USERNAME/ai-meter.git
cd ai-meter
git remote add upstream https://github.com/rossxo-m/ai-meter.git
git switch -c describe-your-change
```

See [installation](docs/INSTALL.md) for build requirements. Keep each change
focused and keep documentation consistent with implemented behavior. Preserve
unknown and stale quota states, and keep the app small and native.

For code changes, run:

```sh
./scripts/test.sh
./scripts/build.sh
```

The tests run offline. The first build downloads Sparkle and verifies its checksum and signature. No provider login is required. For UI changes, also run
`./scripts/test-ui.sh` on a logged-in macOS desktop and inspect the changed UI.
To reduce the time an unlocked desktop is needed, run `./scripts/test-ui.sh --compile-only`
first, then `./scripts/test-ui.sh --run-compiled` after unlocking. The execution phase
checks the compiler version, source/resource files and every binary against the compiled
manifest before opening a window. Compilation alone does not run the UI tests.

State what you actually verified, including missing hardware or macOS coverage.
Tests and screenshots should use synthetic data. Never attach credentials,
raw account responses, personal paths, or real usage snapshots to a public report.

## Open a pull request

Commit your change and push its branch to your fork:

```sh
git push -u origin HEAD
```

Open a pull request against `rossxo-m/ai-meter:main`. The template asks for the
problem, resulting behavior, verification and any limitations. Link a related
issue if there is one. Use a draft PR if you want feedback before it is ready.
Do not bump `VERSION`, create release tags or upload app binaries for an ordinary
contribution; the maintainer handles release preparation.

GitHub Actions runs offline tests and builds the app on hosted runners. Packaging runs on release tags. A
first-time contributor's workflow may wait for maintainer approval before it
runs. PR jobs use read-only repository access and have no Codex login. Workflow
changes receive review before the maintainer approves their execution.

## Review, merge and release

The maintainer, [@rossxo-m](https://github.com/rossxo-m), reviews scope, behavior and
verification, and may request changes on the same PR. `CODEOWNERS` routes review
requests to the maintainer. Keep discussion concrete and respectful.

Changes should pass the **build** check and have review conversations resolved
before merge. Repository branch rules may add further requirements.

After merge, the maintainer prepares a version and release notes in a separate
PR when needed, then follows the [release guide](docs/RELEASING.md). A merged PR
does not automatically create a downloadable release. Releases preserve the
source commit and MIT license in their downloadable package.
