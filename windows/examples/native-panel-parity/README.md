# Native Windows panel parity fixture

Run the standalone example in a logged-in Windows desktop session with WebView2. Use a
private directory and a fresh receipt filename. The example is not included in the
normal app build or installation.

```powershell
cargo build --manifest-path windows/Cargo.toml --locked --release --example native-panel-parity
$receipt = Join-Path $env:TEMP ('ai-meter-panel-parity-' + [guid]::NewGuid() + '.json')
& .\windows\target\release\examples\native-panel-parity.exe $receipt
$fixtureExit = $LASTEXITCODE
Get-Content -LiteralPath $receipt
if ($fixtureExit -ne 0) { throw "Native panel parity failed ($fixtureExit)" }
```

If `CARGO_TARGET_DIR` is set, run the executable from that directory's
`release\examples` instead. An interactive scheduled task can launch this same
executable with the absolute receipt path. A passing run returns exit 0 and
`passed: true`; the receipt lists the checks, build source metadata, WebView2 version, viewport and scale.
Keep the fixture window visible until it closes. No manual input is needed.

The example loads production `panel.html`, CSS, and JavaScript, with synthetic
responses sent through Tauri commands and events. It uses its own application
identifier and temporary WebView2 profile. It does not start the app engine,
read provider credentials or history, run sync, or change the installed app.

The checks cover native DOM disclosures, the exact selected Antigravity model
and account across a passive update and focus loss, its numeric quota, and the
privacy setting while old and replacement activity requests are held in flight.
Selection and focus are driven through the DOM. This does not check a physical
mouse or keyboard, the open native picker surface, per-monitor DPI transitions,
production window chrome or the Rust projection of live provider data.
