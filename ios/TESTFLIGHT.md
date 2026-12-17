# iPhone signing and TestFlight preparation

## Unsigned archive

Install Xcode and XcodeGen. From the repository root, run the following command to check compilation and asset packaging without a developer account.

```sh
./ios/scripts/archive.sh --version 0.1 --build-number 1 --unsigned
```

This produces an unsigned archive for inspection only. For simulator tests, use `./ios/scripts/test.sh`.

## Local signing settings

Choose your own Apple Developer team and registered bundle identifier. For an upgrade, keep the same team and bundle identifier so the app can continue accessing its saved data and pairing token. The Keychain service uses the app bundle identifier.

For a device build, use the Xcode build settings `DEVELOPMENT_TEAM` and `AIMETER_IOS_BUNDLE_ID`. The test target adds `.tests` to the app identifier. You can supply both settings on the `xcodebuild` command line or in a local configuration file outside the repository via `-xcconfig`. Keep personal signing settings out of `project.yml` and the generated project.

For a signed export, make your signing certificates, private keys and provisioning profiles available to Xcode. Confirm your App Store Connect app record matches the bundle identifier. Replace both placeholders below and use a version and build number appropriate for your app.

```sh
AIMETER_IOS_TEAM_ID='<your-team-id>' \
AIMETER_IOS_BUNDLE_ID='<your-bundle-id>' \
  ./ios/scripts/archive.sh --version 0.1 --build-number 1
```

The script generates a separate project, applies the version and build number to a copy of `Info.plist`, and adds the team ID to a copy of `ExportOptions.plist`. It exports an IPA locally using the `app-store-connect` method. It never requests provisioning updates or uploads the build.

The default output for this example is `.build/ios-testflight/0.1-1-signed/`. Use `--output` to choose a new directory. Existing directories are preserved. Keep the archive, signing configuration and logs private. The output also records the Xcode version, Git commit and whether the checkout had uncommitted changes.

## App icon

`Sources/Assets.xcassets/AppIcon.appiconset` contains a 1024 × 1024 opaque PNG based on the existing native gauge in `scripts/make-icon.swift`. Xcode generates the smaller iPhone/iPad assets. Regenerate the source image with:

```sh
mkdir -p .build/module-cache
xcrun swift -module-cache-path .build/module-cache ios/scripts/make-app-icon.swift \
  ios/Sources/Assets.xcassets/AppIcon.appiconset/AppIcon.png
```

## Delivery

Before uploading, review the encryption declaration for your build. The companion uses system HTTPS, Keychain and file protection. Tailscale runs separately. See [Apple’s encryption guidance](https://developer.apple.com/documentation/security/complying-with-encryption-export-regulations).

Use Xcode Organizer or Transporter to [upload a build](https://developer.apple.com/help/app-store-connect/manage-builds/upload-builds). After processing, complete the required information in App Store Connect and select a [TestFlight group](https://help.apple.com/xcode/mac/current/en.lproj/dev2539d985f.html).

On a physical iPhone, follow the [connection instructions](README.md#connect) and check pairing, refresh, offline and stale readings, reset expiry, account isolation and the app icon.
