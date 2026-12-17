// Standalone WebView2 regression fixture. No production GUI, engine or single-instance plugin.
#[cfg(windows)]
fn main() -> std::process::ExitCode {
    fixture::main()
}

#[cfg(not(windows))]
fn main() -> std::process::ExitCode {
    eprintln!("The native panel parity fixture requires Windows and WebView2.");
    std::process::ExitCode::FAILURE
}

#[cfg(windows)]
mod fixture {
    use serde_json::{json, Value};
    use std::borrow::Cow;
    use std::fs::{self, OpenOptions};
    use std::io::Write;
    use std::path::{Path, PathBuf};
    use std::process::ExitCode;
    use std::sync::{mpsc, Arc, Mutex};
    use std::time::Duration;
    use tauri::utils::assets::{AssetKey, AssetsIter, CspHash};
    use tauri::utils::config::AppDirectoriesOverride;
    use tauri::{AppHandle, Assets, Emitter, State, WebviewUrl, WebviewWindowBuilder, Wry};

    struct PanelAssets(String);

    impl Assets<Wry> for PanelAssets {
        fn get(&self, key: &AssetKey) -> Option<Cow<'_, [u8]>> {
            Some(Cow::Borrowed(match key.as_ref() {
                "/panel.html" => self.0.as_bytes(),
                "/app.css" => include_bytes!("../../ui/app.css"),
                "/common.js" => include_bytes!("../../ui/common.js"),
                "/plan-calibration.js" => include_bytes!("../../ui/plan-calibration.js"),
                "/peer-quota.js" => include_bytes!("../../ui/peer-quota.js"),
                "/quota-history.js" => include_bytes!("../../ui/quota-history.js"),
                "/panel.js" => include_bytes!("../../ui/panel.js"),
                "/native-parity.js" => include_bytes!("native-parity.js"),
                "/planning-checks.js" => include_bytes!("planning-checks.js"),
                _ => return None,
            }))
        }
        fn iter(&self) -> Box<AssetsIter<'_>> {
            Box::new(std::iter::empty())
        }
        fn csp_hashes(&self, _: &AssetKey) -> Box<dyn Iterator<Item = CspHash<'_>> + '_> {
            Box::new(std::iter::empty())
        }
    }

    #[derive(Default)]
    struct Fixture {
        view: Value,
        activity: Value,
        pause_next: bool,
        parked: Option<mpsc::Sender<()>>,
        reads: usize,
        ui_errors: usize,
        report: Option<Value>,
    }

    type Shared = Arc<Mutex<Fixture>>;

    #[tauri::command]
    fn fixture_update(
        app: AppHandle,
        state: State<'_, Shared>,
        view: Option<Value>,
        activity: Option<Value>,
        pause_next: bool,
        publish: bool,
    ) -> Result<(), String> {
        let payload = {
            let mut state = state.lock().unwrap();
            if let Some(view) = view {
                state.view = view;
            }
            if let Some(activity) = activity {
                state.activity = activity;
            }
            state.pause_next = pause_next;
            publish.then(|| state.view.clone())
        };
        if let Some(payload) = payload {
            app.emit("state", payload).map_err(|err| err.to_string())?;
        }
        Ok(())
    }

    #[tauri::command]
    fn get_view(state: State<'_, Shared>) -> Value {
        state.lock().unwrap().view.clone()
    }

    #[tauri::command]
    async fn get_activity(state: State<'_, Shared>) -> Result<Value, String> {
        let (snapshot, waiter) = {
            let mut state = state.lock().unwrap();
            state.reads += 1;
            let waiter = if std::mem::take(&mut state.pause_next) {
                if state.parked.is_some() {
                    return Err("A fixture read is already parked".into());
                }
                let (send, recv) = mpsc::channel();
                state.parked = Some(send);
                Some(recv)
            } else {
                None
            };
            (state.activity.clone(), waiter)
        };
        if let Some(waiter) = waiter {
            tauri::async_runtime::spawn_blocking(move || {
                waiter.recv_timeout(Duration::from_secs(15))
            })
            .await
            .map_err(|err| err.to_string())?
            .map_err(|err| err.to_string())?;
        }
        Ok(snapshot)
    }

    #[tauri::command]
    fn quota_history(request: Value) -> Value {
        let now = aimeter::util::now_secs().floor();
        let estimate = request["estimate"] == true;
        let recovered = request["recoverMib"] == 64;
        let days: Vec<_> = [6.0, 5.0, 3.0, 2.0].into_iter().map(|offset| {
            let date = aimeter::util::iso(now - offset * 86400.0);
            let label = &date[..10];
            json!({"date":date,"label":label,"tokens":2000,"daily":{"points":21,"low":12,"high":29},
                "rolling":null})
        }).collect();
        json!({
            "rows":[{"id":"weekly","title":"Fixture reference · Week","provenance":"Saved original account",
                "minutes":10080,"canEstimate":false,"canHistoricalEstimate":true}],
            "selectedId":"weekly","points":[{"time":now-86400.0,"used":20,"reset":now+86400.0},
                {"time":now-120.0,"used":37,"reset":now+86400.0}],
            "guides":[],"observedCount":2,"estimateCount":0,"status":null,
            "recoveryStatus":recovered.then_some("Fixture local recovery completed"),
            "devices":[{"id":"fixture-pc","name":"This PC"}],"deviceId":"fixture-pc",
            "historical":estimate.then(|| json!({"timeZone":"UTC","calibration":{"intervals":3,
                "quotaPoints":12,"from":aimeter::util::iso(now-20000.0),"through":aimeter::util::iso(now-200.0),
                "rate":{"points":0.01,"low":0.005,"high":0.015}},"days":days}))
        })
    }

    #[tauri::command]
    fn fixture_reads(state: State<'_, Shared>) -> Value {
        let state = state.lock().unwrap();
        json!({"count": state.reads, "parked": state.parked.is_some()})
    }

    #[tauri::command]
    fn fixture_release(state: State<'_, Shared>) -> Result<(), String> {
        state
            .lock()
            .unwrap()
            .parked
            .take()
            .ok_or("No fixture read is parked")?
            .send(())
            .map_err(|err| err.to_string())
    }

    #[tauri::command]
    fn set_setting(
        app: AppHandle,
        state: State<'_, Shared>,
        key: String,
        value: Value,
    ) -> Result<(), String> {
        let chart = key == "chart" && value.get("key").and_then(Value::as_str).zip(value.get("value").and_then(Value::as_str))
            .is_some_and(|(key, value)| key.starts_with("planning_") && aimeter::settings::Settings::chart_pref_valid(key, value));
        if !chart && (key != "hide_emails" || value != true) {
            return Err("Unexpected setting in the fixture".into());
        }
        let payload = {
            let mut state = state.lock().unwrap();
            if chart {
                state.view["settings"]["charts"][value["key"].as_str().unwrap()] = value["value"].clone();
                return app.emit("state", state.view.clone()).map_err(|err| err.to_string());
            }
            state.view["settings"]["hide_emails"] = value;
            if let Some(accounts) = state.view["burn"]["accounts"].as_array_mut() {
                for (index, account) in accounts.iter_mut().enumerate() {
                    account["account"] = json!(format!("Antigravity account {}", index + 1));
                }
            }
            state.view.clone()
        };
        app.emit("state", payload).map_err(|err| err.to_string())
    }

    #[tauri::command]
    fn set_account_category(app: AppHandle, state: State<'_, Shared>, token: String, category: String) -> Result<(), String> {
        if !["work", "personal", "uncategorized"].contains(&category.as_str()) { return Err("Invalid fixture category".into()); }
        let view = {
            let mut state = state.lock().unwrap();
            let row = state.view["burn"]["planning"]["rows"].as_array_mut().and_then(|rows|
                rows.iter_mut().find(|row| row["action"].as_str() == Some(&token))).ok_or("Unknown fixture action")?;
            row["category"] = json!(category);
            state.view.clone()
        };
        app.emit("state", view).map_err(|err| err.to_string())
    }

    #[tauri::command]
    fn calibration_action(app: AppHandle, state: State<'_, Shared>, provider: String, action: String, target: Option<String>) -> Result<(), String> {
        let view = {
            let mut state = state.lock().unwrap();
            let row = state.view["plan_calibration"]["providers"].as_array_mut().and_then(|rows|
                rows.iter_mut().find(|row| row["id"] == provider)).ok_or("Unknown fixture provider")?;
            match action.as_str() {
                "pause" => row["paused"] = json!(true),
                "resume" => row["paused"] = json!(false),
                "connect" if row["target"].as_str() == target.as_deref() => row["fixture_connected"] = json!(true),
                _ => return Err("Unknown fixture calibration action".into()),
            }
            state.view.clone()
        };
        app.emit("state", view).map_err(|err| err.to_string())
    }

    #[tauri::command]
    fn fit(width: u32, height: u32) {
        let _ = (width, height);
    }

    #[tauri::command]
    fn ui_log(state: State<'_, Shared>, message: String) {
        // Count failures without copying the page's messages into the receipt.
        let _ = message;
        state.lock().unwrap().ui_errors += 1;
    }

    #[tauri::command]
    fn fixture_finish(app: AppHandle, state: State<'_, Shared>, report: Value) {
        state.lock().unwrap().report = Some(report);
        app.exit(0);
    }

    fn run(state: Shared, scratch: &Path) -> Result<i32, Box<dyn std::error::Error>> {
        let mut context = tauri::generate_context!();
        context.config_mut().identifier = "app.aimeter.native-panel-parity".into();
        context.config_mut().product_name = Some("AI Meter Native Panel Fixture".into());
        context.config_mut().app.app_directories_override =
            Some(AppDirectoriesOverride::Root(scratch.into()));
        // Preserve the production panel markup and stylesheet. The fixture seeds IPC before
        // loading the two original scripts as-is, so neither can run against an empty fixture.
        let html = include_str!("../../ui/panel.html")
            .replace("<script src=\"common.js\"></script>", "")
            .replace(
                "<script src=\"panel.js\"></script>",
                "<script src=\"native-parity.js\"></script>",
            );
        context.set_assets(Box::new(PanelAssets(html)));
        let profile = scratch.join("webview");
        // The runtime honors this environment variable in preference to its builder argument.
        // Set it for this process before Tauri starts any threads.
        std::env::set_var("WEBVIEW2_USER_DATA_FOLDER", &profile);
        std::env::remove_var("WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS");
        let app = tauri::Builder::default()
            .manage(state)
            .invoke_handler(tauri::generate_handler![
                fixture_update,
                get_view,
                get_activity,
                quota_history,
                fixture_reads,
                fixture_release,
                set_setting,
                set_account_category,
                calibration_action,
                fit,
                ui_log,
                fixture_finish
            ])
            .setup(move |app| {
                WebviewWindowBuilder::new(app, "panel", WebviewUrl::App("panel.html".into()))
                    .title("AI Meter Native Panel Fixture")
                    .inner_size(980.0, 700.0)
                    .data_directory(profile)
                    .on_navigation(|url| url.as_str() == "http://tauri.localhost/panel.html")
                    .on_new_window(|_, _| tauri::webview::NewWindowResponse::Deny)
                    .devtools(false)
                    .focused(true)
                    .build()?;
                let handle = app.handle().clone();
                std::thread::spawn(move || {
                    std::thread::sleep(Duration::from_secs(45));
                    handle.exit(2);
                });
                Ok(())
            })
            .build(context)?;
        Ok(app.run_return(|_, _| {}))
    }

    pub fn main() -> ExitCode {
        let mut args = std::env::args_os().skip(1);
        let Some(output) = args.next().map(PathBuf::from).filter(|p| p.is_absolute()) else {
            eprintln!("Pass an absolute path to a new JSON receipt in a private folder.");
            return ExitCode::FAILURE;
        };
        if args.next().is_some() {
            eprintln!("Pass exactly one argument: the JSON receipt path.");
            return ExitCode::FAILURE;
        }
        // A receipt must be new. A stale success can never stand in for this run.
        let Ok(mut receipt) = OpenOptions::new().create_new(true).write(true).open(output) else {
            eprintln!("The receipt must be a new file in an existing private folder.");
            return ExitCode::FAILURE;
        };
        let scratch =
            std::env::temp_dir().join(format!("ai-meter-native-panel-{}", uuid::Uuid::new_v4()));
        let state = Shared::default();
        let webview_version = tauri::webview_version().ok();
        let result = match fs::create_dir(&scratch) {
            Ok(()) => {
                let result = std::panic::catch_unwind(|| run(state.clone(), &scratch));
                // WebView2 may still be closing files in its own profile.
                let _ = fs::remove_dir_all(&scratch);
                result.unwrap_or_else(|_| Err("WebView2 fixture startup panicked".into()))
            }
            Err(err) => Err(err.into()),
        };
        let mut state = state.lock().unwrap();
        let report = state.report.take();
        let passed = matches!(result, Ok(0))
            && state.ui_errors == 0
            && report.as_ref().is_some_and(|r| r["passed"] == true);
        let result = match result {
            Ok(code) => json!({"exit_code": code}),
            Err(_) => json!({"startup_error": true}),
        };
        let receipt_data = json!({"passed": passed, "runtime": "WebView2", "webview_version": webview_version,
            "source_commit": env!("AI_METER_SOURCE_COMMIT"), "source_dirty": env!("AI_METER_SOURCE_DIRTY"),
            "ui_errors": state.ui_errors, "result": result, "assertions": report});
        match serde_json::to_vec_pretty(&receipt_data)
            .ok()
            .and_then(|bytes| receipt.write_all(&bytes).ok())
        {
            Some(()) if passed => ExitCode::SUCCESS,
            _ => ExitCode::FAILURE,
        }
    }
}
