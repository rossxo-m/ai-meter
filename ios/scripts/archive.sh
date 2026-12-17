#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'HELP'
Usage: ios/scripts/archive.sh --version VERSION --build-number NUMBER [--unsigned] [--output DIRECTORY]

Create a Release iOS archive and export an App Store Connect IPA locally.
Signed exports require AIMETER_IOS_TEAM_ID and AIMETER_IOS_BUNDLE_ID in the
environment, plus existing signing certificates and provisioning profiles.
No upload, provisioning updates, certificate creation, or device registration.

--unsigned  Compile a generic iOS archive without signing or exporting an IPA.
--output    New output directory; defaults to .build/ios-testflight/VERSION-NUMBER-MODE.
HELP
}

fail() { printf '%s\n' "$*" >&2; exit 1; }
ios_dir="$(cd "$(dirname "$0")/.." && pwd)"
repo_dir="$(cd "$ios_dir/.." && pwd)"
version=""
build_number=""
output=""
mode="signed"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --version|--build-number|--output)
      [[ $# -ge 2 && -n "$2" ]] || fail "Missing value for $1"
      case "$1" in
        --version) version="$2" ;;
        --build-number) build_number="$2" ;;
        --output) output="$2" ;;
      esac
      shift 2 ;;
    --unsigned) mode="unsigned"; shift ;;
    --help|-h) usage; exit 0 ;;
    *) usage >&2; fail "Unknown argument: $1" ;;
  esac
done
[[ "$version" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || fail "Provide --version as MAJOR.MINOR or MAJOR.MINOR.PATCH."
[[ "$build_number" =~ ^[1-9][0-9]*$ ]] || fail "Provide --build-number as a positive integer."
if [[ "$mode" == signed ]]; then
  [[ "${AIMETER_IOS_TEAM_ID:-}" =~ ^[A-Z0-9]{10}$ ]] || fail "Set AIMETER_IOS_TEAM_ID to your 10-character Apple Developer team ID."
  [[ "${AIMETER_IOS_BUNDLE_ID:-}" =~ ^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$ ]] || fail "Set AIMETER_IOS_BUNDLE_ID to your registered bundle identifier."
fi
command -v xcodegen >/dev/null || fail "Install XcodeGen before creating the archive."
xcodebuild -version >/dev/null
/usr/bin/plutil -lint "$ios_dir/ExportOptions.plist" >/dev/null
[[ "$(/usr/libexec/PlistBuddy -c 'Print :destination' "$ios_dir/ExportOptions.plist")" == export ]] || fail "Export destination must remain local."
[[ "$(/usr/libexec/PlistBuddy -c 'Print :method' "$ios_dir/ExportOptions.plist")" == app-store-connect ]] || fail "Export method must be app-store-connect."

output="${output:-$repo_dir/.build/ios-testflight/$version-$build_number-$mode}"
[[ ! -e "$output" ]] || fail "Output already exists: $output. Choose a new --output directory."
mkdir -p "$output"
output="$(cd "$output" && pwd)"
mkdir -p "$output/project"
# Generate in the output directory so this command never rewrites the checked-in project.
xcodegen generate --spec "$ios_dir/project.yml" --project-root "$ios_dir" --project "$output/project"
cp "$ios_dir/Sources/Info.plist" "$output/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $version" "$output/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $build_number" "$output/Info.plist"
xcodebuild -version > "$output/xcode-version.txt"
git -C "$repo_dir" rev-parse HEAD > "$output/source-commit.txt"
if [[ -n "$(git -C "$repo_dir" status --porcelain)" ]]; then
  printf 'dirty\n' > "$output/source-state.txt"
else
  printf 'clean\n' > "$output/source-state.txt"
fi

if [[ "$mode" == unsigned ]]; then
  signing=(CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY=)
else
  cp "$ios_dir/ExportOptions.plist" "$output/ExportOptions.plist"
  /usr/libexec/PlistBuddy -c "Add :teamID string $AIMETER_IOS_TEAM_ID" "$output/ExportOptions.plist"
  signing=(CODE_SIGN_STYLE=Automatic "DEVELOPMENT_TEAM=$AIMETER_IOS_TEAM_ID" "AIMETER_IOS_BUNDLE_ID=$AIMETER_IOS_BUNDLE_ID")
fi
xcodebuild -project "$output/project/AIMeterPhone.xcodeproj" -scheme AIMeterPhone \
  -configuration Release -destination 'generic/platform=iOS' -jobs 2 \
  -derivedDataPath "$output/DerivedData" -archivePath "$output/AIMeterPhone.xcarchive" \
  "INFOPLIST_FILE=$output/Info.plist" "MARKETING_VERSION=$version" "CURRENT_PROJECT_VERSION=$build_number" \
  ASSETCATALOG_COMPILER_APPICON_NAME=AppIcon "${signing[@]}" archive 2>&1 | tee "$output/archive.log"

if [[ "$mode" == unsigned ]]; then
  printf 'Unsigned compile check complete: %s\nThis archive cannot be installed or distributed through TestFlight.\n' "$output/AIMeterPhone.xcarchive"
  exit 0
fi
xcodebuild -exportArchive -archivePath "$output/AIMeterPhone.xcarchive" \
  -exportOptionsPlist "$output/ExportOptions.plist" -exportPath "$output/export" 2>&1 | tee "$output/export.log"
printf 'Signed archive and local export complete: %s\nUpload and TestFlight distribution remain separate steps.\n' "$output"
