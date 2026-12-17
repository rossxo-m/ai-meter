#!/bin/bash
# Complete a CI-created draft using the signing key retained on the maintainer Mac.
set -euo pipefail
cd "$(dirname "$0")/.."
python3 scripts/check-update-config.py
VERSION=$(cat VERSION)
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
TAG="v$VERSION"
REPO="rossxo-m/ai-meter"
[[ -z "$(git status --porcelain)" ]]
[[ "$(git rev-parse HEAD)" == "$(git rev-parse "$TAG^{commit}")" ]]
[[ "$(gh release view "$TAG" --repo "$REPO" --json isDraft --jq .isDraft)" == true ]]
./scripts/fetch-sparkle.sh
STAGING=$(mktemp -d "$PWD/.build/publish-$VERSION.XXXXXX")
trap 'rm -rf "$STAGING"' EXIT
gh release download "$TAG" --repo "$REPO" --pattern '*.zip' --pattern SHA256SUMS.txt --dir "$STAGING"
(cd "$STAGING" && shasum -a 256 -c SHA256SUMS.txt)
ARCHIVE="$STAGING/AI-Meter-$VERSION-macos-arm64.zip"
ditto -x -k "$ARCHIVE" "$STAGING/unpacked"
APP="$STAGING/unpacked/AI Meter.app"
codesign --verify --deep --strict "$APP"
[[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP/Contents/Info.plist")" == "$VERSION" ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print SUPublicEDKey' "$APP/Contents/Info.plist")" == "$(cat Resources/Sparkle-public-key.txt)" ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print SUFeedURL' "$APP/Contents/Info.plist")" == "https://github.com/rossxo-m/ai-meter/releases/latest/download/appcast.xml" ]]
grep -Fx "Commit: $(git rev-parse HEAD)" "$STAGING/unpacked/BUILD-INFO.txt" >/dev/null
python3 scripts/create-appcast.py "$VERSION" "$ARCHIVE" "$STAGING/appcast.xml"
gh release upload "$TAG" "$STAGING/appcast.xml" --repo "$REPO" --clobber
# Only signed, complete releases become visible to users.
gh release edit "$TAG" --repo "$REPO" --draft=false --latest
gh release view "$TAG" --repo "$REPO" --json url --jq .url
