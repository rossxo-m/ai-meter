//! Command-line checks shared by `ai-meter.exe` and `ai-meter-cli.exe`:
//! `--check [provider …] [--verbose] [--redact]`, `--activity`, `--snapshot`, `--probe`.
//! Tokens, cookies, CSRF values and message text are never printed.

use crate::activity::{model_display_name, Ledger};
use crate::engine::Engine;
use crate::model::Provider;
use crate::scanner::{Scanner, Source};
use crate::util::{day_key_days_ago, mask_email, now_secs, reset_date, token_amount};
use serde_json::Value;
use std::io::Write;

pub fn is_cli(args: &[String]) -> bool {
    args.iter().any(|a| matches!(a.as_str(), "--recover-activity-days" | "--check" | "--activity" | "--snapshot" | "--probe" | "--help" | "--version"))
}

/// Runs a CLI command when one is present; returns its exit code.
pub fn run(args: &[String]) -> Option<i32> {
    let redact = args.iter().any(|a| a == "--redact");
    let code = if args.iter().any(|a| a == "--recover-activity-days") {
        recover_activity_days(args)
    } else if args.iter().any(|a| a == "--check") {
        check(args, redact)
    } else if args.iter().any(|a| a == "--activity") {
        activity()
    } else if args.iter().any(|a| a == "--snapshot") {
        snapshot(args.iter().any(|a| a == "--no-peers"))
    } else if args.iter().any(|a| a == "--probe") {
        probe()
    } else if args.iter().any(|a| a == "--version") {
        println!("AI Meter for Windows {}\n{}", crate::APP_VERSION, crate::build_info::summary());
        0
    } else if args.iter().any(|a| a == "--help") {
        println!("AI Meter for Windows {}\n\n  --check [codex|claude|cursor|antigravity …] [--verbose] [--redact]\n  --recover-activity-days --source=claude|codex --cache=PATH --output=NEW_DIR --time-zone=IANA --maximum-mib=N [--root=PATH …]\n                       offline candidate only; never publishes\n  --activity           scan local logs and print totals and timings\n  --snapshot [--no-peers]  refresh everything, write ai-meter.json and print it\n  --probe              response structure with strings redacted", crate::APP_VERSION);
        0
    } else {
        return None;
    };
    let _ = std::io::stdout().flush();
    Some(code)
}

fn email(text: &str, redact: bool) -> String {
    if redact && text.contains('@') {
        mask_email(text)
    } else {
        text.to_string()
    }
}

fn check(args: &[String], redact: bool) -> i32 {
    let engine = Engine::new();
    let named: Vec<Provider> = args.iter().filter_map(|a| Provider::from_id(a)).collect();
    let providers = if named.is_empty() { engine.lock().enabled() } else { named };
    let verbose = args.iter().any(|a| a == "--verbose");
    if verbose {
        if let Some(launch) = crate::codex::find() {
            println!("   codex CLI: {} ({})", launch.program.display(), launch.source);
        }
    }
    let mut failed = false;
    // Providers are read in parallel; results print in a fixed order.
    let results: Vec<_> = std::thread::scope(|scope| {
        let handles: Vec<_> = providers.iter().map(|p| {
            let engine = engine.clone();
            let provider = *p;
            scope.spawn(move || (provider, engine.read_provider(provider)))
        }).collect();
        handles.into_iter().map(|h| h.join().expect("reader thread")).collect()
    });
    for (provider, result) in results {
        match result {
            Ok(report) => {
                let Some(entry) = report.preferred_entry() else {
                    println!("ERROR · {} · No usage window is available.", provider.name());
                    failed = true;
                    continue;
                };
                let who: Vec<String> = [report.account.as_deref().map(|a| email(a, redact)), report.plan.clone()].into_iter().flatten().collect();
                let who = if who.is_empty() { String::new() } else { format!(" ({})", who.join(", ")) };
                println!(
                    "OK · {}{} · {} · {} · {} used · reset {}",
                    provider.name(), who, entry.bucket_name, entry.window.label(), percent(entry.window.used),
                    entry.window.resets_at.map(reset_date).unwrap_or_else(|| "unavailable".into())
                );
                if verbose {
                    for other in &report.entries {
                        println!("   {} · {} · {} used · reset {}", other.bucket_name, other.window.label(), percent(other.window.used), other.window.resets_at.map(reset_date).unwrap_or_else(|| "unavailable".into()));
                    }
                    for detail in &report.details {
                        println!("   {}: {}", detail.label, detail.value);
                    }
                    for promotion in &report.promotions {
                        println!("   {} · {}", promotion.title, promotion.value);
                    }
                }
            }
            Err(error) => {
                failed = true;
                println!("ERROR · {} · {}", provider.name(), error.message);
            }
        }
    }
    // Every Claude Code sign-in read for the Claude line; `*` marks the one shown.
    let state = engine.lock();
    if state.claude_logins.len() > 1 {
        if let Some(basis) = &state.claude_basis {
            println!("   Claude sign-in shown: {basis}");
        }
        for login in &state.claude_logins {
            let status = match &login.result {
                Ok(report) => report.preferred_entry().map(|e| format!("{} {} used", e.window.label(), percent(e.window.used))).unwrap_or_else(|| "no window".into()),
                Err(error) => error.message.clone(),
            };
            let who = login.identity.as_ref().map(|i| email(&i.email, redact)).unwrap_or_default();
            println!("   {} {} · {} · {}", if login.headline { "*" } else { " " }, login.login.name(), who, status);
        }
    }
    if failed {
        1
    } else {
        0
    }
}

fn percent(value: Option<f64>) -> String {
    value.map(|v| format!("{}%", v.round() as i64)).unwrap_or_else(|| "—".into())
}

fn show(name: &str, ledger: &Ledger) {
    let daily = ledger.daily_totals();
    let today = day_key_days_ago(0);
    let month = day_key_days_ago(29);
    let thirty: i64 = daily.range(month.clone()..).map(|(_, v)| v).sum();
    println!("OK · {name} · today {} · 30 days {} · {} active days", token_amount(*daily.get(&today).unwrap_or(&0) as f64), token_amount(thirty as f64), daily.len());
    let mut models: Vec<(String, crate::activity::Counts)> = Vec::new();
    for models_of_day in ledger.days.range(month..).map(|(_, m)| m) {
        for (model, counts) in models_of_day {
            match models.iter_mut().find(|(m, _)| m == model) {
                Some((_, sum)) => sum.add(counts),
                None => models.push((model.clone(), *counts)),
            }
        }
    }
    models.sort_by(|a, b| b.1.total().cmp(&a.1.total()));
    for (model, counts) in models.iter().take(4) {
        let cents = if counts.cents > 0.0 { format!(" · {}", crate::cursor::dollars(counts.cents)) } else { String::new() };
        println!("   {} · {}{}", model_display_name(model), token_amount(counts.total() as f64), cents);
    }
}

fn activity() -> i32 {
    let claude_dirs = crate::settings::Settings::load().claude_config_dirs;
    for source in [Source::Claude, Source::Codex] {
        let scanner = Scanner::new(source, false, &claude_dirs);
        let (ledger, stats) = scanner.scan();
        let name = if source == Source::Claude { "Claude logs" } else { "Codex logs" };
        println!(
            "   {name}: {:.1} s · {} files ({} read) · {:.2} GB on disk · {:.2} GB read{}",
            stats.seconds, stats.files, stats.files_read, stats.total_bytes as f64 / 1e9, stats.bytes_read as f64 / 1e9,
            if stats.rebuilt { " · full scan" } else { " · incremental" }
        );
        if let Some(error) = &stats.error {
            println!("   WARNING · {error}");
        }
        show(name, &ledger);
    }
    match crate::codex::read_token_usage() {
        Ok((usage, _, _)) => println!("OK · Codex account history · {} days · lifetime {}", usage.daily.len(), usage.lifetime_tokens.map(|v| token_amount(v as f64)).unwrap_or_else(|| "—".into())),
        Err(error) => println!("ERROR · Codex account history · {}", error.message),
    }
    match crate::cursor::read_activity(now_secs() - 7.0 * 86_400.0, 40) {
        Ok(ledger) => show("Cursor events (7 days)", &ledger),
        Err(error) => println!("ERROR · Cursor events · {}", error.message),
    }
    0
}

fn snapshot(no_peers: bool) -> i32 {
    let engine = Engine::new();
    engine.refresh_blocking(!no_peers);
    engine.write_snapshot_if_changed(true);
    let now = now_secs();
    let body = engine.lock().snapshot_body(now);
    let document = crate::snapshot::Document { body }.with_timestamp(now);
    println!("{}", serde_json::to_string_pretty(&document).unwrap_or_default());
    0
}

/// JSON shape for diagnostics; no provider response string value is printed.
pub fn redacted_shape(data: &[u8]) -> String {
    fn shape(value: &Value) -> Value {
        match value {
            Value::Object(map) => Value::Object(map.iter().map(|(k, v)| (k.clone(), shape(v))).collect()),
            Value::Array(items) => Value::Array(items.iter().take(3).map(shape).collect()),
            Value::String(_) => Value::String("<redacted>".into()),
            other => other.clone(),
        }
    }
    match serde_json::from_slice::<Value>(data) {
        Ok(value) => {
            let text = serde_json::to_string(&shape(&value)).unwrap_or_default();
            text.chars().take(4_000).collect()
        }
        Err(_) => format!("<{} bytes, not JSON>", data.len()),
    }
}

fn probe() -> i32 {
    match crate::claude::raw_usage() {
        Ok(body) => println!("claude usage: {}", redacted_shape(&body)),
        Err(error) => println!("ERROR · Claude · {}", error.message),
    }
    match crate::cursor::probe() {
        Ok(parts) => {
            for (name, status, body) in parts {
                println!("cursor {name} {status}: {}", redacted_shape(&body));
            }
        }
        Err(error) => println!("ERROR · Cursor · {}", error.message),
    }
    for method in ["account/rateLimits/read", "account/usage/read"] {
        match crate::codex::read(method, std::time::Duration::from_secs(30)) {
            Ok(value) => println!("codex {method}: {}", redacted_shape(value.to_string().as_bytes())),
            Err(error) => println!("ERROR · Codex {method} · {}", error.message),
        }
    }
    match crate::antigravity::probe() {
        Ok(body) => println!("antigravity: {}", redacted_shape(&body)),
        Err(error) => println!("ERROR · Antigravity · {}", error.message),
    }
    0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn recovery_dispatch_rejects_other_commands_before_any_provider_work() {
        let args = vec!["ai-meter-cli".into(),"--recover-activity-days".into(),"--check".into()];
        assert!(is_cli(&args)); assert_eq!(run(&args),Some(1));
        assert_eq!(run(&["ai-meter-cli".into(),"--recover-activity-days".into()]),Some(1));
    }

    #[test]
    fn redaction_hides_every_response_string() {
        let shape = redacted_shape(br#"{"email":"a@b.com","token":"0123456789012345678901234567890123456789xyz","model":"secret","date":"2026-09-28","list":["short",2,3,4],"n":3,"ok":true}"#);
        assert!(!shape.contains("a@b.com"));
        assert!(!shape.contains("0123456789"));
        assert!(!shape.contains("secret"));
        assert!(!shape.contains("2026-09-28"));
        assert!(!shape.contains("short"));
        assert!(shape.contains("\"n\":3"));
        assert!(shape.contains("\"ok\":true"));
        assert!(shape.contains("[\"<redacted>\",2,3]"));
    }
}

/// Strictly separate from Engine and Scanner::scan: no provider requests or canonical writes.
fn recover_activity_days(args: &[String]) -> i32 {
    let parse = || -> Result<crate::scanner::recovery::Options, &'static str> {
        let mut flags = std::collections::HashMap::new();
        let mut roots = Vec::new();
        for arg in args.iter().skip(1) {
            if arg == "--recover-activity-days" { continue; }
            let (name,value) = arg.split_once('=').ok_or("expected --name=value options")?;
            if value.is_empty() { return Err("empty option"); }
            if name == "--root" { roots.push(std::path::PathBuf::from(value)); continue; }
            if !["--source","--cache","--output","--time-zone","--maximum-mib"].contains(&name) { return Err("unknown recovery option"); }
            if flags.insert(name,value).is_some() { return Err("duplicate recovery option"); }
        }
        let get = |name| flags.get(name).copied().ok_or("missing required recovery option");
        let source = match get("--source")? { "claude" => Source::Claude, "codex" => Source::Codex, _ => return Err("unsupported recovery source") };
        let maximum_bytes = get("--maximum-mib")?.parse::<u64>().ok().and_then(|n| n.checked_mul(1 << 20))
            .filter(|n| *n > 0).ok_or("invalid recovery byte budget")?;
        Ok(crate::scanner::recovery::Options { source, cache:get("--cache")?.into(), output:get("--output")?.into(),
            time_zone:get("--time-zone")?.into(), maximum_bytes, roots })
    };
    match parse().and_then(|options| crate::scanner::recovery::prepare(&options)) {
        Ok(summary) => { println!("{}",serde_json::to_string_pretty(&summary).unwrap_or_default()); 0 }
        Err(reason) => { eprintln!("Offline recovery stopped: {reason}"); 1 }
    }
}
