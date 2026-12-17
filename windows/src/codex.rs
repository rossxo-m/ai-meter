//! Codex limits through a short-lived `codex app-server --listen stdio://` (JSON-RPC over stdio).
//! No model turns are started. Diagnostics (stderr) are discarded: they can contain account details.

use crate::activity::CodexTokenUsage;
use crate::model::{plan_label, CodexCredits, Entry, PromoKind, Promotion, Provider, ReadError, UsageReport, Window};
use crate::util::{hidden_command, json_number, parse_timestamp, which};
use serde_json::{json, Map, Value};
use std::io::{BufRead, BufReader, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, Stdio};
use std::sync::mpsc;
use std::time::{Duration, Instant};

/// How to start Codex CLI: a native executable, or Node with the npm package's script.
#[derive(Clone, Debug, PartialEq)]
pub struct Launch {
    pub program: PathBuf,
    pub prefix: Vec<String>,
    pub source: &'static str,
}

/// Candidates in preference order: what PATH resolves first (as in a terminal), then the
/// desktop app's CLI, then the npm global install. npm's `codex.cmd` shim is resolved to the
/// native binary the package ships, so no `cmd.exe` is involved.
pub fn candidates() -> Vec<Launch> {
    let mut found: Vec<Launch> = Vec::new();
    if let Some(path) = std::env::var_os("AI_METER_CODEX") {
        let path = PathBuf::from(path);
        if path.is_file() {
            found.push(Launch { program: path, prefix: vec![], source: "AI_METER_CODEX" });
        }
    }
    for hit in which("codex", &[".exe", ".cmd"]) {
        let is_cmd = hit.extension().map(|e| e.eq_ignore_ascii_case("cmd")).unwrap_or(false);
        if is_cmd {
            if let Some(dir) = hit.parent() {
                found.extend(resolve_npm_shim(dir));
            }
        } else {
            found.push(Launch { program: hit, prefix: vec![], source: "PATH" });
        }
    }
    let local = crate::util::local_app_data().join("Programs").join("OpenAI").join("Codex").join("bin").join("codex.exe");
    if local.is_file() {
        found.push(Launch { program: local, prefix: vec![], source: "Codex app" });
    }
    found.extend(resolve_npm_shim(&crate::util::roaming_app_data().join("npm")));
    let mut unique: Vec<Launch> = Vec::new();
    for launch in found {
        if !unique.iter().any(|u| u.program == launch.program && u.prefix == launch.prefix) {
            unique.push(launch);
        }
    }
    unique
}

/// `%APPDATA%\npm\codex.cmd` runs `node node_modules\@openai\codex\bin\codex.js`, which starts a
/// platform binary from an optional dependency. Prefer that binary; fall back to Node.
pub fn resolve_npm_shim(npm_dir: &Path) -> Option<Launch> {
    let package = npm_dir.join("node_modules").join("@openai").join("codex");
    if !package.is_dir() {
        return None;
    }
    let mut binaries = Vec::new();
    for (platform_pkg, triple) in [("codex-win32-x64", "x86_64-pc-windows-msvc"), ("codex-win32-arm64", "aarch64-pc-windows-msvc")] {
        let vendor = package.join("node_modules").join("@openai").join(platform_pkg).join("vendor").join(triple);
        binaries.push(vendor.join("bin").join("codex.exe"));
        binaries.push(vendor.join("codex").join("codex.exe"));
        let legacy = package.join("vendor").join(triple);
        binaries.push(legacy.join("bin").join("codex.exe"));
        binaries.push(legacy.join("codex").join("codex.exe"));
    }
    if let Some(binary) = binaries.into_iter().find(|p| p.is_file()) {
        return Some(Launch { program: binary, prefix: vec![], source: "npm" });
    }
    let script = package.join("bin").join("codex.js");
    if !script.is_file() {
        return None;
    }
    let node = Some(npm_dir.join("node.exe")).filter(|p| p.is_file()).or_else(|| which("node", &[".exe"]).into_iter().next())?;
    Some(Launch { program: node, prefix: vec![script.to_string_lossy().into_owned()], source: "npm (node)" })
}

pub fn find() -> Option<Launch> {
    candidates().into_iter().next()
}

fn not_found() -> ReadError {
    ReadError::new("Codex CLI not found. Install Codex (npm i -g @openai/codex or the Codex app), then refresh.")
}

/// Runs one read-only method after `initialize` and `account/read`, returning its result with the
/// account's email and plan attached as `meterAccount`.
pub fn read(method: &str, timeout: Duration) -> Result<Value, ReadError> {
    let launch = find().ok_or_else(not_found)?;
    read_with(&launch, method, timeout)
}

pub fn read_with(launch: &Launch, method: &str, timeout: Duration) -> Result<Value, ReadError> {
    read_in(launch, None, method, timeout)
}

/// As `read_with`, with `CODEX_HOME` set for this one child when `home` is given, so the CLI uses
/// that folder's own sign-in. AI Meter never opens the folder's credentials itself.
fn read_in(launch: &Launch, home: Option<&Path>, method: &str, timeout: Duration) -> Result<Value, ReadError> {
    let mut command = hidden_command(&launch.program);
    if let Some(home) = home { command.env("CODEX_HOME", home); }
    command
        .args(&launch.prefix)
        .args(["app-server", "--listen", "stdio://"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .current_dir(std::env::temp_dir());
    let mut child = command.spawn().map_err(|_| ReadError::new("Could not start Codex CLI. Check that `codex` works in a terminal."))?;
    let result = converse(&mut child, method, timeout);
    finish(child);
    result
}

fn converse(child: &mut Child, method: &str, timeout: Duration) -> Result<Value, ReadError> {
    let deadline = Instant::now() + timeout;
    let mut stdin = child.stdin.take().ok_or_else(disconnected)?;
    let stdout = child.stdout.take().ok_or_else(disconnected)?;
    let (tx, rx) = mpsc::channel::<Vec<u8>>();
    std::thread::spawn(move || {
        let mut reader = BufReader::new(stdout);
        loop {
            let mut line = Vec::new();
            match reader.read_until(b'\n', &mut line) {
                Ok(0) | Err(_) => break,
                Ok(_) => {
                    if tx.send(line).is_err() {
                        break;
                    }
                }
            }
        }
    });
    send(&mut stdin, &json!({"id": 1, "method": "initialize",
        "params": {"clientInfo": {"name": "ai_meter", "title": "AI Meter", "version": crate::APP_VERSION}}}))?;
    let mut expected = 1;
    let mut account: Option<Map<String, Value>> = None;
    loop {
        let remaining = deadline.saturating_duration_since(Instant::now());
        if remaining.is_zero() {
            return Err(ReadError::new("Codex did not respond in time."));
        }
        let line = match rx.recv_timeout(remaining) {
            Ok(line) => line,
            Err(mpsc::RecvTimeoutError::Timeout) => return Err(ReadError::new("Codex did not respond in time.")),
            Err(mpsc::RecvTimeoutError::Disconnected) => return Err(disconnected()),
        };
        if line.len() > 4 * 1024 * 1024 {
            return Err(ReadError::invalid("Codex"));
        }
        let trimmed = trim_ascii(&line);
        if trimmed.is_empty() {
            continue;
        }
        let message: Value = serde_json::from_slice(trimmed).map_err(|_| ReadError::invalid("Codex"))?;
        // Ignore notifications and unrelated responses.
        if message.get("id").and_then(Value::as_i64) != Some(expected) {
            continue;
        }
        if expected == 2 && message.get("error").is_some() {
            // Older CLIs may not support `account/read`; the account is optional.
            send(&mut stdin, &json!({"id": 3, "method": method}))?;
            expected = 3;
            continue;
        }
        if let Some(error) = message.get("error") {
            let reason = error.get("message").and_then(Value::as_str).unwrap_or("").to_lowercase();
            if reason.contains("not authenticated") || reason.contains("not logged in") || reason.contains("requires chatgpt") {
                return Err(ReadError::new("Sign in to Codex CLI with your ChatGPT account (`codex login`) to read usage limits."));
            }
            return Err(ReadError::new("Could not read Codex usage. Check your connection and Codex sign-in."));
        }
        let result = message.get("result").and_then(Value::as_object).ok_or_else(|| ReadError::invalid("Codex"))?;
        match expected {
            1 => {
                send(&mut stdin, &json!({"method": "initialized", "params": {}}))?;
                send(&mut stdin, &json!({"id": 2, "method": "account/read", "params": {"refreshToken": false}}))?;
                expected = 2;
            }
            2 => {
                // Only the email and plan are kept, to tell cached accounts apart.
                if let Some(details) = result.get("account").and_then(Value::as_object) {
                    account = Some(details.iter().filter(|(k, _)| *k == "email" || *k == "planType").map(|(k, v)| (k.clone(), v.clone())).collect());
                }
                send(&mut stdin, &json!({"id": 3, "method": method}))?;
                expected = 3;
            }
            _ => {
                let mut merged = result.clone();
                if let Some(account) = account {
                    merged.insert("meterAccount".into(), Value::Object(account));
                }
                return Ok(Value::Object(merged));
            }
        }
    }
}

fn trim_ascii(bytes: &[u8]) -> &[u8] {
    let start = bytes.iter().position(|b| !b.is_ascii_whitespace()).unwrap_or(bytes.len());
    let end = bytes.iter().rposition(|b| !b.is_ascii_whitespace()).map(|i| i + 1).unwrap_or(start);
    &bytes[start..end.max(start)]
}

fn disconnected() -> ReadError {
    ReadError::new("The connection to Codex closed before a response arrived.")
}

fn send(stdin: &mut std::process::ChildStdin, message: &Value) -> Result<(), ReadError> {
    let mut bytes = serde_json::to_vec(message).map_err(|_| disconnected())?;
    bytes.push(b'\n');
    stdin.write_all(&bytes).and_then(|_| stdin.flush()).map_err(|_| disconnected())
}

/// EOF normally ends app-server at once; bounded fallbacks prevent orphan processes.
fn finish(mut child: Child) {
    drop(child.stdin.take());
    let deadline = Instant::now() + Duration::from_millis(400);
    while Instant::now() < deadline {
        if let Ok(Some(_)) = child.try_wait() {
            return;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    let _ = child.kill();
    let _ = child.wait();
}

pub fn read_limits() -> Result<UsageReport, ReadError> {
    parse_limits(&read("account/rateLimits/read", Duration::from_secs(25))?)
}

/// The history, the account email attached by `read` and that login's plan class.
pub fn read_token_usage() -> Result<(CodexTokenUsage, Option<String>, Option<String>), ReadError> {
    CodexTokenUsage::parse(&read("account/usage/read", Duration::from_secs(30))?)
}

/// Extra Codex sign-in folders: `%USERPROFILE%\.codex-*` folders holding a file-based sign-in
/// (`auth.json`), besides the default folder. Only file names are checked; nothing is read.
pub fn extra_homes() -> Vec<PathBuf> {
    extra_homes_in(&crate::util::home(), &crate::util::codex_home())
}

pub fn extra_homes_in(home: &Path, default: &Path) -> Vec<PathBuf> {
    let canonical = |path: &Path| std::fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf());
    let default = canonical(default);
    let mut folders: Vec<PathBuf> = std::fs::read_dir(home).into_iter().flatten().flatten()
        .filter(|entry| entry.file_name().to_string_lossy().to_lowercase().starts_with(".codex-"))
        .map(|entry| entry.path())
        .filter(|path| path.is_dir() && path.join("auth.json").is_file() && canonical(path) != default)
        .collect();
    folders.sort();
    folders
}

/// Limits for every extra sign-in folder, one CLI process at a time. A folder that fails is
/// skipped; its saved account keeps its last reading.
pub fn read_extra_limits() -> Vec<UsageReport> {
    let (homes, Some(launch)) = (extra_homes(), find()) else { return vec![] };
    homes.iter().filter_map(|home| {
        read_in(&launch, Some(home), "account/rateLimits/read", Duration::from_secs(25)).ok()
            .and_then(|value| parse_limits(&value).ok())
    }).collect()
}

/// Account history for every extra sign-in folder that reports its account.
pub fn read_extra_token_usage() -> Vec<(CodexTokenUsage, String, Option<String>)> {
    let (homes, Some(launch)) = (extra_homes(), find()) else { return vec![] };
    homes.iter().filter_map(|home| {
        let value = read_in(&launch, Some(home), "account/usage/read", Duration::from_secs(30)).ok()?;
        match CodexTokenUsage::parse(&value).ok()? {
            (usage, Some(email), kind) if !email.trim().is_empty() => Some((usage, email, kind)),
            _ => None,
        }
    }).collect()
}

/// `rateLimitsByLimitId` (authoritative when present, even empty) or legacy `rateLimits`, plus
/// the banked-reset count and the account attached by `read`.
pub fn parse_limits(root: &Value) -> Result<UsageReport, ReadError> {
    let payload = root.get("result").unwrap_or(root);
    let map = payload.get("rateLimitsByLimitId").and_then(Value::as_object);
    let legacy = payload.get("rateLimits").filter(|v| v.is_object());
    if map.is_none() && legacy.is_none() {
        return Err(ReadError::invalid("Codex"));
    }
    let mut buckets: Vec<(String, &Value)> = Vec::new();
    if let Some(map) = map {
        let mut keys: Vec<&String> = map.keys().collect();
        keys.sort_by(|a, b| match (a.as_str() == "codex", b.as_str() == "codex") {
            (true, false) => std::cmp::Ordering::Less,
            (false, true) => std::cmp::Ordering::Greater,
            _ => a.cmp(b),
        });
        for key in keys {
            buckets.push((key.clone(), &map[key]));
        }
    } else if let Some(legacy) = legacy {
        let id = legacy.get("limitId").and_then(Value::as_str).unwrap_or("codex").to_string();
        buckets.push((id, legacy));
    }
    let mut entries = Vec::new();
    let mut first_plan: Option<String> = None;
    for (id, bucket) in &buckets {
        let name = bucket.get("limitName").and_then(Value::as_str).filter(|s| !s.is_empty()).map(str::to_string)
            .unwrap_or_else(|| if id == "codex" { "Codex".into() } else { id.clone() });
        if first_plan.is_none() {
            first_plan = bucket.get("planType").and_then(Value::as_str).map(str::to_string);
        }
        for slot in ["primary", "secondary"] {
            if let Some(window) = bucket.get(slot).filter(|w| w.is_object()) {
                entries.push(Entry {
                    id: format!("{id}/{slot}"),
                    bucket_id: id.clone(),
                    bucket_name: name.clone(),
                    window: Window::new(
                        window.get("usedPercent").and_then(json_number),
                        window.get("windowDurationMins").and_then(json_number).map(|v| v as i64),
                        window.get("resetsAt").and_then(parse_timestamp),
                        None,
                    ),
                });
            }
        }
    }
    // Select one account's main bucket; credits in other scoped buckets are never summed.
    let credits_bucket = buckets.iter().find(|(id, _)| id == "codex");
    let codex_credits = credits_bucket.and_then(|(_, bucket)| bucket.get("credits")).and_then(CodexCredits::from_json)
        .map(|mut credits| { credits.stale = false; credits });
    let resets = payload
        .get("rateLimitResetCredits")
        .and_then(|c| c.get("availableCount"))
        .and_then(json_number)
        .map(|v| v as i64)
        .filter(|v| *v >= 0);
    // The quota response supplies the ID of its backend owner. account/read's display
    // email and plan cannot distinguish two workspaces on the same sign-in.
    let native_account_id = payload.get("accountId").and_then(Value::as_str).map(str::trim)
        .filter(|id| !id.is_empty() && id.len() <= 256
            && !id.chars().any(|character| character.is_control() || character.is_whitespace()))
        .map(str::to_owned);
    let account = payload.get("meterAccount");
    let email = account.and_then(|a| a.get("email")).and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty()).map(str::to_string);
    let plan_raw = account.and_then(|a| a.get("planType")).and_then(Value::as_str).map(str::to_string).or(first_plan);
    let mut promotions = Vec::new();
    if let Some(credits) = codex_credits.as_ref().filter(|c| c.actionable()) {
        promotions.push(Promotion {
            id: "codex/credits".into(), provider: Provider::Codex, kind: PromoKind::Credit,
            title: "Codex credits".into(), value: credits.label(), expires: None, date: None,
            url: Some("https://chatgpt.com/codex/settings/usage".into()), actionable: true,
        });
    }
    if let Some(count) = resets.filter(|c| *c > 0) {
        promotions.push(Promotion {
            id: "codex/banked-resets".into(),
            provider: Provider::Codex,
            kind: PromoKind::Reset,
            title: "Banked resets".into(),
            value: format!("{count} available"),
            expires: None,
            date: None,
            url: Some("https://chatgpt.com/codex/settings/usage".into()),
            actionable: true,
        });
    }
    Ok(UsageReport {
        entries,
        plan: plan_label(plan_raw.as_deref()),
        account_type: crate::model::codex_account_kind(plan_raw.as_deref()).map(str::to_string),
        workspace: None,
        available_reset_count: resets,
        codex_credits,
        account: email,
        native_account_id,
        details: vec![],
        promotions,
        ..Default::default()
    })
}

fn usage_integer(value: &Value) -> Option<i64> {
    let number = value.as_i64().or_else(|| value.as_str()?.parse::<i64>().ok())
        .or_else(|| value.as_f64().filter(|v| v.is_finite() && v.fract() == 0.0 && *v >= 0.0 && *v < i64::MAX as f64).map(|v| v as i64))?;
    (number >= 0).then_some(number)
}

fn usage_day(start: &str) -> Option<&str> {
    let day = start.get(..10)?;
    if !day.bytes().enumerate().all(|(index, byte)| match index {
        4 | 7 => byte == b'-', _ => byte.is_ascii_digit(),
    }) { return None; }
    chrono::NaiveDate::parse_from_str(day, "%Y-%m-%d").ok()?;
    Some(day)
}

impl CodexTokenUsage {
    /// `account/usage/read`: a malformed response must not replace the saved account history.
    /// Explicit [] and null are valid empty buckets, as on the macOS client. Also returns the attached email
    /// and plan class, so history attaches to the same login as its limits.
    pub fn parse(root: &Value) -> Result<(CodexTokenUsage, Option<String>, Option<String>), ReadError> {
        let root = root.get("result").unwrap_or(root);
        let invalid = || ReadError::invalid("Codex");
        let buckets = match root.get("dailyUsageBuckets") {
            Some(Value::Array(buckets)) => buckets.as_slice(),
            Some(Value::Null) => &[],
            _ => return Err(invalid()),
        };
        let mut usage = CodexTokenUsage::default();
        for bucket in buckets {
            let day = bucket.get("startDate").and_then(Value::as_str).and_then(usage_day).ok_or_else(invalid)?;
            let tokens = bucket.get("tokens").and_then(usage_integer).ok_or_else(invalid)?;
            let total = usage.daily.entry(day.to_string()).or_insert(0);
            *total = total.checked_add(tokens).ok_or_else(invalid)?;
        }
        let summary = root.get("summary").unwrap_or(&Value::Null);
        if !summary.is_null() && !summary.is_object() { return Err(invalid()); }
        let int = |key: &str| match summary.get(key) {
            None | Some(Value::Null) => Ok(None),
            Some(value) => usage_integer(value).map(Some).ok_or_else(invalid),
        };
        usage.lifetime_tokens = int("lifetimeTokens")?;
        usage.peak_daily_tokens = int("peakDailyTokens")?;
        usage.current_streak_days = int("currentStreakDays")?;
        usage.longest_streak_days = int("longestStreakDays")?;
        usage.longest_turn_seconds = int("longestRunningTurnSec")?;
        let account = root.get("meterAccount");
        let email = account.and_then(|a| a.get("email")).and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty()).map(str::to_string);
        let kind = crate::model::codex_account_kind(account.and_then(|a| a.get("planType")).and_then(Value::as_str));
        Ok((usage, email, kind.map(str::to_string)))
    }
}

#[cfg(test)]
mod tests {

    #[test]
    fn extra_homes_need_a_file_sign_in_and_skip_the_default() {
        let base = std::env::temp_dir().join(format!("ai-meter-codex-homes-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&base);
        for name in [".codex", ".codex-work", ".codex-empty", ".codex-team", ".codexold"] {
            std::fs::create_dir_all(base.join(name)).unwrap();
        }
        for name in [".codex", ".codex-work", ".codex-team", ".codexold"] {
            std::fs::write(base.join(name).join("auth.json"), "{}").unwrap();
        }
        std::fs::write(base.join(".codex-file"), "").unwrap();
        assert_eq!(super::extra_homes_in(&base, &base.join(".codex")), vec![base.join(".codex-team"), base.join(".codex-work")]);
        // A custom default folder named like an extra one is not read twice.
        assert_eq!(super::extra_homes_in(&base, &base.join(".codex-work")), vec![base.join(".codex-team")]);
        let _ = std::fs::remove_dir_all(&base);
    }
    use super::*;

    const LIMITS: &str = include_str!("../fixtures/codex-rate-limits.json");
    const USAGE: &str = include_str!("../fixtures/codex-usage.json");

    #[test]
    fn native_calibration_owner_comes_from_the_quota_payload_and_stays_local() {
        let mut quota = json!({
            "accountId": "outer-decoy",
            "result": {
                "accountId": "workspace-b",
                "meterAccount": {"email": "reader@example.test", "accountId": "nested-decoy"},
                "rateLimits": {"primary": {"usedPercent": 10}}
            }
        });
        let report = parse_limits(&quota).unwrap();
        assert_eq!(report.native_account_id.as_deref(), Some("workspace-b"));
        assert_eq!(report.account.as_deref(), Some("reader@example.test"));
        let mut wire = serde_json::to_value(&report).unwrap();
        assert!(wire.get("native_account_id").is_none());
        wire["native_account_id"] = json!("peer-decoy");
        assert!(serde_json::from_value::<UsageReport>(wire).unwrap().native_account_id.is_none());
        for invalid in [Value::Null, json!(17), json!(" "), json!("a b"), json!("a\nb"), json!("a".repeat(257))] {
            quota["result"]["accountId"] = invalid;
            let report = parse_limits(&quota).unwrap();
            assert!(report.native_account_id.is_none());
            assert_eq!(report.entries.len(), 1);
        }
    }

    #[test]
    fn parses_rate_limits_by_limit_id() {
        let report = parse_limits(&serde_json::from_str(LIMITS).unwrap()).unwrap();
        assert_eq!(report.entries[0].id, "codex/primary");
        assert_eq!(report.entries[0].window.duration_min, Some(300));
        assert_eq!(report.entries[1].id, "codex/secondary");
        assert!(report.entries.iter().any(|e| e.bucket_id != "codex"));
        assert_eq!(report.plan.as_deref(), Some("Pro"));
        assert_eq!(report.account.as_deref(), Some("someone@example.com"));
        assert_eq!(report.available_reset_count, Some(2));
        assert_eq!(report.promotions.len(), 1);
        assert_eq!(report.preferred_entry().unwrap().id, "codex/secondary");
    }

    #[test]
    fn plan_class_separates_personal_and_workspace_logins() {
        let report = parse_limits(&serde_json::from_str(LIMITS).unwrap()).unwrap();
        assert_eq!(report.account_type.as_deref(), Some("personal"));
        let with_plan = |plan: &str| parse_limits(&json!({"rateLimits": {"primary": {"usedPercent": 1}},
            "meterAccount": {"email": "same@example.com", "planType": plan}})).unwrap().account_type;
        for plan in ["team", "business", "self_serve_business_usage_based", "enterprise", "enterprise_cbp_usage_based", "ent26", "edu"] {
            assert_eq!(with_plan(plan).as_deref(), Some("workspace"), "{plan}");
        }
        for plan in ["free", "go", "plus", "pro", "prolite", "promax"] {
            assert_eq!(with_plan(plan).as_deref(), Some("personal"), "{plan}");
        }
        assert_eq!(with_plan("unknown"), None, "an unrecognized plan stays unclassified");
        assert_eq!(with_plan("free_trial"), None);
        let (_, email, kind) = CodexTokenUsage::parse(&json!({"dailyUsageBuckets": [],
            "meterAccount": {"email": "same@example.com", "planType": "team"}})).unwrap();
        assert_eq!((email.as_deref(), kind.as_deref()), (Some("same@example.com"), Some("workspace")));
        let workspace = UsageReport { account: Some("same@example.com".into()), account_type: with_plan("team"), ..Default::default() };
        let personal = UsageReport { account: Some("same@example.com".into()), account_type: with_plan("plus"), ..Default::default() };
        assert_ne!(crate::activity::account_id("same@example.com", workspace.account_type.as_deref(), None),
            crate::activity::account_id("same@example.com", personal.account_type.as_deref(), None));
    }

    #[test]
    fn legacy_rate_limits_and_missing_limits() {
        let legacy = json!({"rateLimits": {"primary": {"usedPercent": 12.5, "windowDurationMins": 300, "resetsAt": 1790000000}}});
        let report = parse_limits(&legacy).unwrap();
        assert_eq!(report.entries.len(), 1);
        assert_eq!(report.entries[0].window.used, Some(12.5));
        assert!(parse_limits(&json!({"something": 1})).is_err());
        // An empty map is authoritative: no windows, but not an error.
        assert!(parse_limits(&json!({"rateLimitsByLimitId": {}})).unwrap().entries.is_empty());
    }

    #[test]
    fn account_credits_are_distinct_from_resets_and_keep_exact_balance() {
        let report = parse_limits(&json!({"rateLimits": {
            "primary": {"usedPercent": 125, "windowDurationMins": 300},
            "credits": {"hasCredits": true, "unlimited": false, "balance": "125.5000000000"}},
            "rateLimitResetCredits": {"availableCount": 0}})).unwrap();
        assert_eq!(report.entries[0].window.used, Some(100.0));
        assert_eq!(report.entries[0].window.reported_used, Some(125.0));
        assert_eq!(report.available_reset_count, Some(0));
        let credits = report.codex_credits.unwrap();
        assert_eq!(credits.balance.as_deref(), Some("125.5000000000"));
        assert!(!credits.stale, "a successful API observation is fresh");
        assert_eq!(credits.label(), "125.5 credits");
        assert_eq!(report.promotions[0].id, "codex/credits");
    }

    #[test]
    fn zero_unknown_unlimited_and_malformed_credits_keep_quota() {
        for (credits, label, actionable) in [
            (json!({"hasCredits": false, "unlimited": false, "balance": "0"}), Some("No credits"), false),
            (json!({"hasCredits": true, "unlimited": false, "balance": "0"}), Some("0 credits"), false),
            (json!({"hasCredits": true, "unlimited": false, "balance": null}), Some("Available · balance unknown"), false),
            (json!({"hasCredits": false, "unlimited": true, "balance": null}), Some("Unlimited"), true),
            (json!({"hasCredits": "true", "unlimited": false, "balance": "125.5"}), None, false),
            (json!({"hasCredits": true, "unlimited": false, "balance": 125.5}), None, false),
            (json!({"hasCredits": true, "unlimited": false, "balance": "NaN"}), Some("Available · balance unknown"), false),
            (json!({"hasCredits": true, "unlimited": false, "balance": "Infinity"}), Some("Available · balance unknown"), false),
            (json!({"hasCredits": true, "unlimited": false, "balance": "-5"}), Some("Available · balance unknown"), false),
            (json!({"hasCredits": true, "unlimited": false, "balance": "1e3"}), Some("Available · balance unknown"), false),
            (json!({"hasCredits": true, "unlimited": false, "balance": "1.2.3"}), Some("Available · balance unknown"), false),
            (Value::Null, None, false),
        ] {
            let report = parse_limits(&json!({"rateLimits": {"primary": {"usedPercent": 25}, "credits": credits}})).unwrap();
            assert_eq!(report.entries[0].window.used, Some(25.0));
            assert_eq!(report.codex_credits.as_ref().map(|c| c.label()).as_deref(), label);
            assert_eq!(report.promotions.iter().any(|p| p.kind == PromoKind::Credit && p.actionable), actionable);
        }
    }

    #[test]
    fn credits_follow_authoritative_main_bucket_without_sum_or_legacy_fallback() {
        let bucket = |balance: &str| json!({"primary": {"usedPercent": 25},
            "credits": {"hasCredits": true, "unlimited": false, "balance": balance}});
        let report = parse_limits(&json!({"rateLimits": bucket("999"),
            "rateLimitsByLimitId": {"codex": bucket("125.5"), "model": bucket("999")}})).unwrap();
        assert_eq!(report.codex_credits.unwrap().balance.as_deref(), Some("125.5"));
        let empty = parse_limits(&json!({"rateLimits": bucket("999"), "rateLimitsByLimitId": {}})).unwrap();
        assert!(empty.codex_credits.is_none());
        assert!(empty.entries.is_empty());
        let scoped = parse_limits(&json!({"rateLimitsByLimitId": {"model": bucket("125.5")}})).unwrap();
        assert!(scoped.codex_credits.is_none(), "a scoped model bucket is not the Codex account balance");
        assert_eq!(scoped.entries.len(), 1);
        let ambiguous = parse_limits(&json!({"rateLimitsByLimitId": {"a": bucket("1"), "b": bucket("2")}})).unwrap();
        assert!(ambiguous.codex_credits.is_none());
    }

    #[test]
    fn parses_token_usage() {
        let (usage, email, _) = CodexTokenUsage::parse(&serde_json::from_str(USAGE).unwrap()).unwrap();
        assert_eq!(usage.daily.get("2026-01-15"), Some(&50_000_000));
        assert_eq!(usage.daily.get("2026-01-16"), Some(&250_000));
        assert_eq!(usage.lifetime_tokens, Some(900_000_000));
        assert_eq!(email.as_deref(), Some("someone@example.com"));
    }

    #[test]
    fn malformed_history_never_replaces_saved_days() {
        for payload in [json!({}), json!({"dailyUsageBuckets": "wrong"}),
            json!({"dailyUsageBuckets": [{"startDate": "2026-10-08", "tokens": "broken"}]}),
            json!({"dailyUsageBuckets": [{"startDate": "2026-02-30", "tokens": 5}]}),
            json!({"dailyUsageBuckets": [{"startDate": "2026-10-08", "tokens": 1.5}]}),
            json!({"dailyUsageBuckets": [{"startDate": "2026-10-08", "tokens": -5}]}),
            json!({"dailyUsageBuckets": [{"startDate": "2026-10-08", "tokens": "9223372036854775808"}]}),
            json!({"dailyUsageBuckets": [{"startDate": "2026-10-08", "tokens": 5}, {"startDate": "2026-10-08", "tokens": i64::MAX}]}),
            json!({"dailyUsageBuckets": [], "summary": {"lifetimeTokens": "broken"}}),
        ] {
            let mut cache = crate::activity::AccountCache::default();
            cache.record_token_usage(CodexTokenUsage { daily: [("2026-10-07".into(), 999)].into(), ..Default::default() }, "fixture@example.invalid", None, 1.0);
            let before = cache.accounts.clone();
            let parsed = CodexTokenUsage::parse(&payload);
            assert!(parsed.is_err(), "invalid account history must be rejected");
            if let Ok((usage, _, kind)) = parsed { cache.record_token_usage(usage, "fixture@example.invalid", kind.as_deref(), 2.0); }
            assert_eq!(cache.accounts, before);
        }
        for buckets in [json!([]), Value::Null] {
            let (usage, _, _) = CodexTokenUsage::parse(&json!({"dailyUsageBuckets": buckets})).unwrap();
            assert!(usage.daily.is_empty(), "an explicit empty response is valid");
            let mut cache = crate::activity::AccountCache::default();
            cache.record_token_usage(CodexTokenUsage { daily: [("2026-10-07".into(), 999)].into(), ..Default::default() }, "fixture@example.invalid", None, 1.0);
            cache.record_token_usage(usage, "fixture@example.invalid", None, 2.0);
            assert!(cache.accounts[0].token_usage.as_ref().unwrap().daily.is_empty(), "preserve authoritative valid-empty replacement semantics");
        }
    }

    #[test]
    fn non_ascii_dates_do_not_panic() {
        assert!(CodexTokenUsage::parse(&json!({"dailyUsageBuckets": [{"startDate": "2026-01-1é", "tokens": 5}, {"startDate": "é", "tokens": 1}]})).is_err());
    }

    #[test]
    fn npm_shim_resolves_to_vendor_binary() {
        let dir = std::env::temp_dir().join(format!("aimeter-npm-{}", std::process::id()));
        let vendor = dir.join("node_modules/@openai/codex/node_modules/@openai/codex-win32-x64/vendor/x86_64-pc-windows-msvc/bin");
        std::fs::create_dir_all(&vendor).unwrap();
        std::fs::write(vendor.join("codex.exe"), b"").unwrap();
        let launch = resolve_npm_shim(&dir).unwrap();
        assert!(launch.program.ends_with("bin/codex.exe") || launch.program.ends_with("bin\\codex.exe"));
        assert!(launch.prefix.is_empty());
        let _ = std::fs::remove_dir_all(&dir);
    }
}
