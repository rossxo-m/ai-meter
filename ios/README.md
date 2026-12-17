# AI Meter for iPhone

This read-only SwiftUI companion has three tabs: a compact Overview across accounts, Activity with 7/30/90-day token burn and Models/Projects breakdowns, every reported quota window in Accounts, with device pairing in a Devices sheet opened from Overview. Bars are split by provider; line mode uses separate smooth series and does not connect missing days. It keeps the last successful reading on the phone and labels offline or old source data as last known. Partial, missing, or historical local scans are shown beside observed token totals. Provider credentials are never included in the feed.

Overview shows the range of remaining 5-hour and weekly percentages across identified logins rather than summing percentages from different plans or reset windows. Its Work capacity board uses account-scoped hours with positive quota changes on at least two days. It estimates active-work hours until the next reset for each measured login, orders those logins by reset time, and caps the combined estimate to the time available before each reset. It shows the measured-account coverage because Windows and older Mac snapshots do not yet provide this field, and saved or stale readings cannot contribute. The estimate does not include unmeasured logins, switching time, or capacity after a reset.

## Build

The app targets iOS 17 or newer. Install Xcode, an iOS Simulator runtime, XcodeGen and Python 3. Run the unsigned simulator tests from the repository root.

```sh
./ios/scripts/test.sh
```

The script regenerates the Xcode project and creates and removes its own test simulator. Set `IOS_SIMULATOR_UDID` to use a dedicated existing simulator instead.

The checked-in project uses a sample bundle identifier and has no signing team. For a physical device, supply your own Apple development team and unique app identifier. See [signing and TestFlight preparation](TESTFLIGHT.md) for local build settings and archive instructions.

## Connect

1. Install Tailscale on the iPhone and each Mac or PC running AI Meter. Enable HTTPS certificates for the tailnet.
2. Run a version of AI Meter with the loopback listener on the source device. Configure the same 32-byte token encoded as exactly 64 hex digits in `~/.ai-meter/sync-token` on each source (`%USERPROFILE%\.ai-meter\sync-token` on Windows).
3. On each source, run `tailscale serve --bg 47823` and copy the full HTTPS device name reported by `tailscale serve status`. Use **Serve**, never Funnel, so the endpoint remains within the tailnet. See [Tailscale Serve](https://tailscale.com/docs/features/tailscale-serve) and [`../docs/SNAPSHOT.md`](../docs/SNAPSHOT.md#sync-transport).
4. On a Mac, open AI Meter's **Connect iPhone…** action (also in Settings → General), then choose **Show Pairing QR Code**. AI Meter discovers its HTTPS name and checks the existing sync token, connected Tailscale identity, private Serve route, and local listener. Missing setup is explained before a code is shown. The app does not enable Serve, change Tailscale, or generate/rotate your token.
5. In the iPhone app's **Devices** sheet, choose **Scan QR Code**, allow Camera access, and scan the Mac's code. Review the HTTPS name and choose **Connect**. Scanning never starts a network request. The app fetches a snapshot before saving the device, using the same flow as manual pairing.
6. When the camera is unavailable (including some iPhone Mirroring sessions), choose **Copy Private Pairing Code** on the Mac and paste it into the hidden field in **Scan QR Code**, then choose **Review Pairing Code** and **Connect**. While running, AI Meter clears its clipboard after one minute if nothing else has replaced it; clipboard managers and other devices may retain copies. **Enter details manually** remains available in Devices for Windows sources or other manual setup.

The QR code and copied pairing code contain the existing shared sync token. Show/copy them only when pairing your own iPhone; keep them out of screenshots and close the window afterward. Pairing codes use a strict versioned local format (`ai-meter://pair/v1`) with one canonical device HTTPS name and one 64-character hex token. Unknown versions, additional fields, escaped destinations, and malformed hosts or tokens are rejected. Camera access is used only while the scan view is active; denied/restricted access and unavailable cameras keep the paste/manual options available.

The app requests only HTTPS `GET /v1/snapshot` from a valid `.ts.net` device name, uses normal certificate validation, and rejects redirects. The token is stored in the iPhone Keychain with device-only, when-unlocked access. Saved snapshots use complete file protection and are excluded from backup. The app does not upload readings to a cloud service. Serve's TLS certificate domain may be visible in public certificate records; avoid putting private information in the device name.

Activity is summed once per distinct device ID. Provider limits use the newest reading for each identified login and workspace. A stale reading or one past its reset cannot claim current capacity. When sources are offline, the phone retains their last saved data and shows that it is historical.

## Freshness and synthetic verification

While active, the phone reevaluates its clock every 30 seconds and polls paired devices at most once every two minutes automatically. Manual refresh remains available. Foreground polling stops when the scene becomes inactive, and refreshes are single-flight. Readings older than ten minutes no longer contribute work capacity. Quota rows say `then` for historical evidence and explicitly show passed or unavailable resets; a missing reset keeps its percentage only while the reading is current.

Direct account evidence takes precedence over relayed copies of the same provider/login/type/workspace identity. A relay-only account names its origin and cannot contribute work capacity. Capacity rows show only the hours that fit in reset order, so their sum matches the headline.

`Tests/Fixtures/snapshot-contract.json` contains synthetic provider, identity, reset, capacity and coverage data for reuse by other platform parsers. Phone regression tests cover direct/relay ordering, identity separation, anonymous provider failures, the 600-second boundary, reset expiry, overlapping capacity and bounded refresh with a rejected token. Simulator checks do not establish physical iPhone signing, pairing, background behavior or accessibility acceptance.

Daily zero markers require every source for that provider to report complete daily scan bounds covering the whole day (through now for today). Missing, malformed, hourly-only or out-of-range bounds leave a gap. Partial sources cannot prove idle days. Historical scan evidence can still prove a past day inside its bounds, while the source remains labeled historical. The Activity coverage message is evaluated for the selected range.
