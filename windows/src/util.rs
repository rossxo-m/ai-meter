//! Paths, time and JSON helpers shared by every reader.

use chrono::{DateTime, Datelike, Local, NaiveDateTime, SecondsFormat, TimeZone, Timelike, Utc};
use serde_json::Value;
use std::borrow::Cow;
use std::collections::HashMap;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::Command;

pub fn home() -> PathBuf {
    std::env::var_os("USERPROFILE")
        .or_else(|| std::env::var_os("HOME"))
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("."))
}

pub fn local_app_data() -> PathBuf {
    std::env::var_os("LOCALAPPDATA").map(PathBuf::from).unwrap_or_else(|| home().join("AppData").join("Local"))
}

pub fn roaming_app_data() -> PathBuf {
    std::env::var_os("APPDATA").map(PathBuf::from).unwrap_or_else(|| home().join("AppData").join("Roaming"))
}

/// `%LOCALAPPDATA%\AI Meter`: settings, scan caches and cached account data.
#[cfg(not(test))]
pub fn app_data_dir() -> PathBuf {
    local_app_data().join("AI Meter")
}

/// Unit tests can exercise default persistence without reading or writing the live app cache.
#[cfg(test)]
pub fn app_data_dir() -> PathBuf {
    static ROOT: std::sync::OnceLock<PathBuf> = std::sync::OnceLock::new();
    ROOT.get_or_init(|| std::env::temp_dir().join(format!("ai-meter-tests-{}", uuid::Uuid::new_v4()))).clone()
}

/// `%LOCALAPPDATA%\AI Meter\overrides.json` as written, for the panel to validate (project rules, as on macOS).
/// Read on every view, so edits apply without a restart.
pub fn read_overrides() -> Value {
    read_overrides_at(&app_data_dir().join("overrides.json"))
}

/// A missing file is `{}`. A file that exists but cannot be opened or is not a JSON object is
/// `{"error": …}`, so the panel says why none of it applies instead of ignoring it silently.
pub fn read_overrides_at(path: &Path) -> Value {
    match std::fs::read(path) {
        Ok(bytes) => serde_json::from_slice::<Value>(&bytes).ok().filter(Value::is_object).unwrap_or_else(|| {
            serde_json::json!({"error": "overrides.json could not be read as a JSON object, so none of it applies"})
        }),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => serde_json::json!({}),
        Err(_) => serde_json::json!({"error": "overrides.json exists but could not be opened, so none of it applies"}),
    }
}

/// `%USERPROFILE%\.ai-meter`: device id, sync token, peers and the shared capability table.
pub fn ai_meter_dir() -> PathBuf {
    home().join(".ai-meter")
}

pub fn claude_config_dir() -> PathBuf {
    match std::env::var_os("CLAUDE_CONFIG_DIR") {
        Some(dir) if !dir.is_empty() => PathBuf::from(dir),
        _ => home().join(".claude"),
    }
}

pub fn codex_home() -> PathBuf {
    match std::env::var_os("CODEX_HOME") {
        Some(dir) if !dir.is_empty() => PathBuf::from(dir),
        _ => home().join(".codex"),
    }
}

pub fn now_secs() -> f64 {
    Utc::now().timestamp_millis() as f64 / 1000.0
}

/// JSON numbers only (booleans and strings are not numbers).
pub fn json_number(value: &Value) -> Option<f64> {
    value.as_f64().filter(|v| v.is_finite())
}

/// Numbers, or numeric strings (some APIs send int64 values as strings).
pub fn json_number_or_string(value: &Value) -> Option<f64> {
    json_number(value).or_else(|| value.as_str().and_then(|s| s.trim().parse::<f64>().ok()).filter(|v| v.is_finite()))
}

fn epoch_seconds(value: f64) -> Option<f64> {
    if !value.is_finite() || value <= 0.0 {
        return None;
    }
    Some(if value > 100_000_000_000.0 { value / 1000.0 } else { value })
}

/// ISO 8601 text (with or without fractional seconds or zone), or epoch seconds/milliseconds.
pub fn parse_timestamp(value: &Value) -> Option<f64> {
    if let Some(number) = json_number(value) {
        return epoch_seconds(number);
    }
    parse_timestamp_str(value.as_str()?)
}

pub fn parse_timestamp_str(text: &str) -> Option<f64> {
    let text = text.trim();
    if text.is_empty() {
        return None;
    }
    if let Ok(number) = text.parse::<f64>() {
        return epoch_seconds(number);
    }
    if let Some(fast) = parse_utc_fast(text.as_bytes()) {
        return Some(fast);
    }
    if let Ok(date) = DateTime::parse_from_rfc3339(text) {
        return Some(date.timestamp_millis() as f64 / 1000.0);
    }
    for format in ["%Y-%m-%dT%H:%M:%S%.f", "%Y-%m-%d %H:%M:%S%.f", "%Y-%m-%dT%H:%M:%S", "%Y-%m-%d %H:%M:%S"] {
        if let Ok(naive) = NaiveDateTime::parse_from_str(text, format) {
            return Some(naive.and_utc().timestamp_millis() as f64 / 1000.0);
        }
    }
    None
}

/// `YYYY-MM-DDTHH:MM:SS[.fff]Z`, the format of every transcript line, without allocation.
pub fn parse_utc_fast(b: &[u8]) -> Option<f64> {
    if b.len() < 20 || b[4] != b'-' || b[7] != b'-' || (b[10] != b'T' && b[10] != b' ') || b[13] != b':' || b[16] != b':' {
        return None;
    }
    if *b.last()? != b'Z' {
        return None;
    }
    let num = |range: std::ops::Range<usize>| -> Option<i64> {
        let mut value = 0i64;
        for &c in &b[range] {
            if !c.is_ascii_digit() {
                return None;
            }
            value = value * 10 + (c - b'0') as i64;
        }
        Some(value)
    };
    let (year, month, day) = (num(0..4)?, num(5..7)?, num(8..10)?);
    let (hour, minute, second) = (num(11..13)?, num(14..16)?, num(17..19)?);
    let mut fraction = 0.0;
    if b[19] == b'.' {
        let digits = &b[20..b.len() - 1];
        let mut scale = 0.1;
        for &c in digits {
            if !c.is_ascii_digit() {
                return None;
            }
            fraction += (c - b'0') as f64 * scale;
            scale /= 10.0;
        }
    } else if b.len() != 20 {
        return None;
    }
    let days = days_from_civil(year, month, day)?;
    Some((days * 86_400 + hour * 3_600 + minute * 60 + second) as f64 + fraction)
}

/// Days since 1970-01-01 for a proleptic Gregorian date (Howard Hinnant's algorithm).
fn days_from_civil(year: i64, month: i64, day: i64) -> Option<i64> {
    if !(1..=12).contains(&month) || !(1..=31).contains(&day) {
        return None;
    }
    let y = if month <= 2 { year - 1 } else { year };
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = y - era * 400;
    let mp = (month + 9) % 12;
    let doy = (153 * mp + 2) / 5 + day - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    Some(era * 146_097 + doe - 719_468)
}

pub fn iso(secs: f64) -> String {
    let millis = (secs * 1000.0).round() as i64;
    Utc.timestamp_millis_opt(millis)
        .single()
        .map(|d| d.to_rfc3339_opts(SecondsFormat::Secs, true))
        .unwrap_or_default()
}

/// The producing device's local calendar day, e.g. "2026-09-26".
pub fn day_key(secs: f64) -> String {
    match Local.timestamp_opt(secs.floor() as i64, 0).single() {
        Some(date) => format!("{:04}-{:02}-{:02}", date.year(), date.month(), date.day()),
        None => "1970-01-01".into(),
    }
}

/// One immutable IANA timezone and cached Gregorian day intervals per scan/read transaction.
#[derive(Clone)]
pub struct DayKeyer {
    zone: Option<jiff::tz::TimeZone>,
    buckets: std::sync::Arc<std::sync::Mutex<HashMap<String, (String, crate::activity::DayBucket)>>>,
    last: Option<(String, crate::activity::DayBucket)>,
}
impl Default for DayKeyer {
    fn default() -> Self { Self::with_zone(jiff::tz::TimeZone::try_system().ok()) }
}
impl DayKeyer {
    pub fn with_zone(zone: Option<jiff::tz::TimeZone>) -> Self {
        Self { zone, buckets: Default::default(), last: None }
    }
    pub fn qualified(&self) -> bool { self.zone.as_ref().and_then(|z| z.iana_name()).is_some() }
    pub fn context(&self) -> Option<crate::activity::DayContext> {
        Some(crate::activity::DayContext { time_zone: self.zone.as_ref()?.iana_name()?.to_string(), reconstruction: false })
    }
    fn bucket_entry(&mut self, secs: f64) -> Option<&(String, crate::activity::DayBucket)> {
        if !secs.is_finite() { return None; }
        if self.last.as_ref().is_some_and(|(_, b)| secs >= b.start && secs < b.end) {
            return self.last.as_ref();
        }
        let zone = self.zone.as_ref()?;
        let zoned = jiff::Timestamp::from_second(secs.floor() as i64).ok()?.to_zoned(zone.clone());
        let label = zoned.date().to_string();
        if !(1..=9999).contains(&zoned.year()) { return None; }
        let mut cache = self.buckets.lock().ok()?;
        let entry = if let Some(entry) = cache.get(&label) {
            entry.clone()
        } else {
            let start = zoned.start_of_day().ok()?;
            // end_of_day + 1 ns reaches the next real day even when a civil date was skipped.
            let end = zoned.end_of_day().ok()?.timestamp().checked_add(std::time::Duration::from_nanos(1)).ok()?;
            let bucket = crate::activity::DayBucket { context: self.context()?, label: label.clone(),
                start: start.timestamp().as_second() as f64, end: end.as_second() as f64,
                models: Default::default(), projects: Default::default() };
            let entry = (bucket.id(), bucket);
            cache.insert(label, entry.clone());
            entry
        };
        self.last = Some(entry);
        self.last.as_ref()
    }
    pub fn bucket(&mut self, secs: f64) -> Option<crate::activity::DayBucket> {
        self.bucket_entry(secs).map(|(_, b)| b.clone())
    }
    pub fn bucket_id_and_ref(&mut self, secs: f64) -> Option<(&str, &crate::activity::DayBucket)> {
        self.bucket_entry(secs).map(|(id, b)| (id.as_str(), b))
    }
    pub fn bucket_and_key(&mut self, secs: f64) -> (String, Option<crate::activity::DayBucket>) {
        if let Some((_, bucket)) = self.bucket_entry(secs) {
            return (bucket.label.clone(), Some(bucket.clone()));
        }
        let key = self.zone.as_ref()
            .and_then(|zone| jiff::Timestamp::from_second(secs.floor() as i64).ok()
                .map(|t| t.to_zoned(zone.clone()).date().to_string()))
            .unwrap_or_else(|| day_key(secs));
        (key, None)
    }
    pub fn key(&mut self, secs: f64) -> String {
        if let Some((_, bucket)) = self.bucket_entry(secs) {
            return bucket.label.clone();
        }
        self.zone.as_ref()
            .and_then(|zone| jiff::Timestamp::from_second(secs.floor() as i64).ok()
                .map(|t| t.to_zoned(zone.clone()).date().to_string()))
            .unwrap_or_else(|| day_key(secs))
    }
    pub fn hour(&mut self, secs: f64) -> String { utc_hour_key(secs) }
    pub fn fine(&mut self, secs: f64) -> String { utc_fine_key(secs) }
}

/// Local 5-minute bucket key, e.g. "2026-09-26T14:35".
pub fn fine_key(secs: f64) -> String {
    let floored = (secs / 300.0).floor() * 300.0;
    match Local.timestamp_opt(floored as i64, 0).single() {
        Some(date) => format!("{:04}-{:02}-{:02}T{:02}:{:02}",
            date.year(), date.month(), date.day(), date.hour(), date.minute() / 5 * 5),
        None => String::new(),
    }
}

/// UTC 5-minute bucket key exchanged between devices, e.g. "2026-09-26T14:35Z".
pub fn utc_fine_key(secs: f64) -> String {
    let floored = (secs / 300.0).floor() * 300.0;
    match Utc.timestamp_opt(floored as i64, 0).single() {
        Some(date) => format!("{:04}-{:02}-{:02}T{:02}:{:02}Z",
            date.year(), date.month(), date.day(), date.hour(), date.minute()),
        None => String::new(),
    }
}

/// Start of a local 5-minute key ("2026-09-26T14:35") as epoch seconds.
pub fn local_fine_secs(key: &str) -> Option<f64> {
    let naive = NaiveDateTime::parse_from_str(&format!("{key}:00"), "%Y-%m-%dT%H:%M:%S").ok()?;
    Local.from_local_datetime(&naive).earliest().map(|d| d.timestamp() as f64)
}

/// A peer's UTC 5-minute key ("…T14:35Z") as this device's local 5-minute key.
pub fn utc_fine_to_local(key: &str) -> Option<String> {
    let body = key.strip_suffix('Z')?;
    let naive = NaiveDateTime::parse_from_str(&format!("{body}:00"), "%Y-%m-%dT%H:%M:%S").ok()?;
    Some(fine_key(naive.and_utc().timestamp() as f64))
}

/// Local hour key, e.g. "2026-09-26T14".
pub fn hour_key(secs: f64) -> String {
    match Local.timestamp_opt(secs.floor() as i64, 0).single() {
        Some(date) => format!("{:04}-{:02}-{:02}T{:02}", date.year(), date.month(), date.day(), date.hour()),
        None => String::new(),
    }
}

/// UTC hour key exchanged between devices, e.g. "2026-09-26T14Z".
pub fn utc_hour_key(secs: f64) -> String {
    match Utc.timestamp_opt(secs.floor() as i64, 0).single() {
        Some(date) => format!("{:04}-{:02}-{:02}T{:02}Z", date.year(), date.month(), date.day(), date.hour()),
        None => String::new(),
    }
}

/// Start of a local hour key ("2026-09-26T14") as epoch seconds.
pub fn local_hour_secs(key: &str) -> Option<f64> {
    let naive = NaiveDateTime::parse_from_str(&format!("{key}:00:00"), "%Y-%m-%dT%H:%M:%S").ok()?;
    Local.from_local_datetime(&naive).earliest().map(|d| d.timestamp() as f64)
}

/// A peer's UTC hour key ("…T14Z") as this device's local hour key.
pub fn utc_hour_to_local(key: &str) -> Option<String> {
    let body = key.strip_suffix('Z')?;
    let naive = NaiveDateTime::parse_from_str(&format!("{body}:00:00"), "%Y-%m-%dT%H:%M:%S").ok()?;
    Some(hour_key(naive.and_utc().timestamp() as f64))
}

/// Same working-folder label on Windows and macOS, without retaining a full path.
pub fn project_name(cwd: Option<&str>) -> Option<String> {
    let trimmed = cwd?.trim();
    if trimmed.is_empty() { return None; }
    let normalized: Cow<'_, str> = if trimmed.contains('\\') {
        Cow::Owned(trimmed.replace('\\', "/"))
    } else {
        Cow::Borrowed(trimmed)
    };
    let mut path = normalized.as_ref();
    if let Some((base, managed)) = path.split_once("/.codex/worktrees/") {
        if is_home_folder(base) {
            let second = managed.split('/').filter(|p| !p.is_empty()).nth(1);
            return Some(second.filter(|p| ![".", ".."].contains(p)).unwrap_or("Unknown project").into());
        }
    }
    if path.strip_suffix("/.codex/worktrees").is_some_and(is_home_folder) {
        return Some("Unknown project".into());
    }
    for marker in ["/.claude/worktrees/", "/.codex/worktrees/", "/worktrees/agent-"] {
        if let Some(index) = path.find(marker) { path = &path[..index]; }
    }
    let last = path.rsplit('/').find(|p| !p.is_empty())?;
    if is_home_folder(path) {
        return Some("Home folder".into());
    }
    if last.starts_with("scratch-") { return Some("Scratch sessions".into()); }
    Some(last.to_string())
}

fn is_home_folder(path: &str) -> bool {
    if path == "~" || path == "/root" { return true; }
    let mut count = 0usize;
    let mut second_last: Option<&str> = None;
    let mut last: Option<&str> = None;
    for part in path.split('/').filter(|p| !p.is_empty()) {
        count += 1;
        if count > 3 { return false; }
        second_last = last;
        last = Some(part);
    }
    let target = if count == 1 { last } else { second_last };
    target.is_some_and(|p| p.eq_ignore_ascii_case("users") || p == "home")
}

pub fn local_midnight_secs(day: &str) -> Option<f64> {
    let naive = NaiveDateTime::parse_from_str(&format!("{day}T00:00:00"), "%Y-%m-%dT%H:%M:%S").ok()?;
    Local.from_local_datetime(&naive).earliest().map(|date| date.timestamp() as f64)
}

/// Local midnight `days` calendar days before the day containing `secs` (daylight-saving safe).
pub fn midnight_days_before(secs: f64, days: i64) -> f64 {
    let Some(local) = Local.timestamp_opt(secs.floor() as i64, 0).single() else { return secs - days as f64 * 86_400.0 };
    let date = local.date_naive() - chrono::Days::new(days.max(0) as u64);
    date.and_hms_opt(0, 0, 0)
        .and_then(|n| Local.from_local_datetime(&n).earliest())
        .map(|d| d.timestamp() as f64)
        .unwrap_or(secs - days as f64 * 86_400.0)
}

fn civil_from_days(z: i64) -> String {
    let z = z + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = if m <= 2 { y + 1 } else { y };
    format!("{:04}-{:02}-{:02}", y, m, d)
}

/// Local day key `days` calendar days before today (daylight-saving safe).
pub fn day_key_days_ago(days: i64) -> String {
    let today = Local::now().date_naive();
    (today - chrono::Days::new(days.max(0) as u64)).format("%Y-%m-%d").to_string()
}

/// Writes through a temporary file in the same directory, then renames over the target.
pub fn atomic_write(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir)?;
    }
    let temp = path.with_extension(format!("tmp-{}", std::process::id()));
    {
        let mut file = std::fs::File::create(&temp)?;
        file.write_all(bytes)?;
        file.sync_all()?;
    }
    std::fs::rename(&temp, path).map_err(|error| {
        let _ = std::fs::remove_file(&temp);
        error
    })
}

/// Appends a line to `%LOCALAPPDATA%\AI Meter\app.log` (kept under 256 KB). Callers never pass
/// tokens, cookies or message text.
pub fn log(line: &str) {
    let path = app_data_dir().join("app.log");
    if std::fs::metadata(&path).map(|m| m.len() > 256 * 1024).unwrap_or(false) {
        let _ = std::fs::rename(&path, app_data_dir().join("app.log.1"));
    }
    let _ = std::fs::create_dir_all(app_data_dir());
    if let Ok(mut file) = std::fs::OpenOptions::new().create(true).append(true).open(&path) {
        let _ = writeln!(file, "{} {}", Utc::now().format("%Y-%m-%dT%H:%M:%SZ"), line);
    }
}

/// A command that never opens a console window, even from the GUI process.
pub fn hidden_command(program: impl AsRef<std::ffi::OsStr>) -> Command {
    #[allow(unused_mut)]
    let mut command = Command::new(program);
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        command.creation_flags(CREATE_NO_WINDOW);
    }
    command
}

/// Runs a command and collects stdout, killing it when it outlives `timeout`.
pub fn output_with_timeout(mut command: Command, timeout: std::time::Duration) -> Option<std::process::Output> {
    use std::io::Read;
    use std::process::Stdio;
    command.stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::null());
    let mut child = command.spawn().ok()?;
    let mut stdout = child.stdout.take()?;
    let reader = std::thread::spawn(move || {
        let mut buffer = Vec::new();
        let _ = stdout.read_to_end(&mut buffer);
        buffer
    });
    let deadline = std::time::Instant::now() + timeout;
    loop {
        match child.try_wait() {
            Ok(Some(status)) => {
                let stdout = reader.join().unwrap_or_default();
                return Some(std::process::Output { status, stdout, stderr: vec![] });
            }
            Ok(None) if std::time::Instant::now() < deadline => std::thread::sleep(std::time::Duration::from_millis(25)),
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                return None;
            }
        }
    }
}

/// Limits a file to the signed-in user (removes inherited access for other accounts).
pub fn restrict_to_user(path: &Path) -> bool {
    let user = match (std::env::var("USERDOMAIN"), std::env::var("USERNAME")) {
        (Ok(domain), Ok(name)) if !domain.is_empty() => format!("{domain}\\{name}"),
        (_, Ok(name)) => name,
        _ => return false,
    };
    let mut command = hidden_command("icacls.exe");
    command.arg(path).args(["/inheritance:r", "/grant:r"]).arg(format!("{user}:F"));
    output_with_timeout(command, std::time::Duration::from_secs(10)).map(|o| o.status.success()).unwrap_or(false)
}

/// Searches PATH (and PATHEXT order) for an executable name without extension.
pub fn which(name: &str, extensions: &[&str]) -> Vec<PathBuf> {
    let mut found = Vec::new();
    if let Some(path) = std::env::var_os("PATH") {
        for dir in std::env::split_paths(&path) {
            for ext in extensions {
                let candidate = dir.join(format!("{name}{ext}"));
                if candidate.is_file() {
                    found.push(candidate);
                }
            }
        }
    }
    found
}

/// "a@b.com" → "a…@b.com" style masking for screenshots and logs.
pub fn mask_email(email: &str) -> String {
    match email.split_once('@') {
        Some((user, domain)) => {
            let first: String = user.chars().take(1).collect();
            let tld = domain.rsplit('.').next().unwrap_or("");
            format!("{first}•••@•••.{tld}")
        }
        None => "•••".into(),
    }
}

pub fn round1(value: f64) -> f64 {
    (value * 10.0).round() / 10.0
}

/// Compact token amounts: 950, 12.3K, 4.5M, 1.2B.
pub fn token_amount(value: f64) -> String {
    fn format(scaled: f64, suffix: &str) -> String {
        let text = if scaled >= 100.0 { format!("{}", scaled.round() as i64) } else { format!("{:.1}", scaled) };
        let text = text.strip_suffix(".0").map(str::to_string).unwrap_or(text);
        format!("{text}{suffix}")
    }
    if value >= 1e9 {
        format(value / 1e9, "B")
    } else if value >= 1e6 {
        format(value / 1e6, "M")
    } else if value >= 1e3 {
        format(value / 1e3, "K")
    } else {
        format!("{}", value.max(0.0).round() as i64)
    }
}

/// How long ago, e.g. "3 h ago".
pub fn age_text(then: f64, now: f64) -> String {
    let minutes = ((now - then).max(0.0) / 60.0) as i64;
    if minutes < 1 {
        "just now".into()
    } else if minutes < 60 {
        format!("{minutes} min ago")
    } else if minutes < 1_440 {
        format!("{} h ago", minutes / 60)
    } else {
        format!("{} d ago", minutes / 1_440)
    }
}

/// Countdown such as "2 d 4 h", "3 h 12 min" or "8 min".
pub fn remaining_time(reset: f64, now: f64) -> String {
    let seconds = reset - now;
    if seconds <= 0.0 {
        return "now".into();
    }
    let minutes = (seconds / 60.0).ceil() as i64;
    if minutes >= 1_440 {
        format!("{} d {} h", minutes / 1_440, (minutes % 1_440) / 60)
    } else if minutes >= 60 {
        format!("{} h {} min", minutes / 60, minutes % 60)
    } else {
        format!("{minutes} min")
    }
}

/// The dock's countdown: "2d 4h", "3h 12m" or "45m" until a future reset.
pub fn short_countdown(reset: f64, now: f64) -> Option<String> {
    let minutes = ((reset - now) / 60.0).ceil() as i64;
    match minutes {
        m if m <= 0 => None,
        m if m >= 1_440 => Some(format!("{}d {}h", m / 1_440, (m % 1_440) / 60)),
        m if m >= 60 => Some(format!("{}h {}m", m / 60, m % 60)),
        m => Some(format!("{m}m")),
    }
}

/// "26 Sep, 19:49" in local time.
pub fn reset_date(secs: f64) -> String {
    match Local.timestamp_opt(secs.floor() as i64, 0).single() {
        Some(date) => date.format("%-d %b, %H:%M").to_string(),
        None => String::new(),
    }
}

/// When a limit resets or a login is back, unambiguous in local time (the iPhone's ResetFormat):
/// "14:20" today, "Tue 14:20" within six calendar days either side, "26 Sep, 14:20" beyond that,
/// where a weekday would repeat.
pub fn clock_text(secs: f64, now: f64) -> String {
    let at = |secs: f64| Local.timestamp_opt(secs.floor() as i64, 0).single();
    let (Some(date), Some(today)) = (at(secs), at(now)) else { return String::new() };
    let days = (date.date_naive() - today.date_naive()).num_days().abs();
    let format = if days == 0 { "%H:%M" } else if days < 7 { "%a %H:%M" } else { "%-d %b, %H:%M" };
    date.format(format).to_string()
}

/// "26 Sep" for a day key.
pub fn short_day(key: &str) -> String {
    match chrono::NaiveDate::parse_from_str(key, "%Y-%m-%d") {
        Ok(date) => date.format("%-d %b").to_string(),
        Err(_) => key.to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn default_app_data_is_isolated_for_the_unit_test_process() {
        let path = app_data_dir();
        assert!(path.starts_with(std::env::temp_dir()));
        assert_ne!(path, local_app_data().join("AI Meter"));
        assert_eq!(path, app_data_dir());
    }

    #[test]
    fn overrides_file_states_are_explicit() {
        let dir = std::env::temp_dir().join(format!("ai-meter-overrides-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join("overrides.json");
        assert_eq!(read_overrides_at(&file), serde_json::json!({}), "a missing file means no overrides");
        std::fs::write(&file, r#"{"projectRules":[{"match":"acme*","overview":"Acme","workType":"Coding"}]}"#).unwrap();
        assert_eq!(read_overrides_at(&file)["projectRules"][0]["overview"], "Acme");
        std::fs::write(&file, "{ not json").unwrap();
        assert!(read_overrides_at(&file)["error"].as_str().unwrap().contains("could not be read"));
        std::fs::write(&file, "[1, 2]").unwrap();
        assert!(read_overrides_at(&file)["error"].is_string(), "a JSON value that is not an object is an error");
        assert!(read_overrides_at(&dir)["error"].as_str().unwrap().contains("could not be opened"),
                "an existing path that cannot be read as a file is reported");
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn dock_countdown_is_short_and_only_for_future_resets() {
        assert_eq!(short_countdown(1_000.0 + 45.0 * 60.0, 1_000.0).as_deref(), Some("45m"));
        assert_eq!(short_countdown(1_000.0 + 3.0 * 3600.0 + 12.0 * 60.0, 1_000.0).as_deref(), Some("3h 12m"));
        assert_eq!(short_countdown(1_000.0 + 2.0 * 86_400.0 + 4.0 * 3600.0, 1_000.0).as_deref(), Some("2d 4h"));
        assert_eq!(short_countdown(1_000.0, 1_000.0), None);
        assert_eq!(short_countdown(900.0, 1_000.0), None);
    }

    #[test]
    fn clock_text_names_the_day_only_when_it_is_not_today() {
        let noon = Local.with_ymd_and_hms(2026, 10, 8, 12, 0, 0).single().unwrap().timestamp() as f64;
        assert_eq!(clock_text(noon + 2.0 * 3_600.0 + 20.0 * 60.0, noon), "14:20");
        assert_eq!(clock_text(noon + 86_400.0, noon), "Fri 12:00");
        assert_eq!(clock_text(noon + 6.0 * 86_400.0, noon), "Wed 12:00");
        assert_eq!(clock_text(noon + 7.0 * 86_400.0, noon), "15 Oct, 12:00", "the same weekday next week is dated");
        assert_eq!(clock_text(noon - 10.0 * 86_400.0, noon), "28 Sep, 12:00");
    }

    #[test]
    fn fast_parser_matches_chrono() {
        for text in ["2026-09-26T19:30:00Z", "2026-09-26T19:30:00.123Z", "2024-02-29T00:00:01.5Z", "1999-12-31T23:59:59Z"] {
            let fast = parse_utc_fast(text.as_bytes()).unwrap();
            let slow = DateTime::parse_from_rfc3339(text).unwrap().timestamp_millis() as f64 / 1000.0;
            assert!((fast - slow).abs() < 0.001, "{text}: {fast} vs {slow}");
        }
        assert!(parse_utc_fast(b"2026-09-26T19:30:00+02:00").is_none());
    }

    #[test]
    fn timestamps_accept_numbers_strings_and_millis() {
        assert_eq!(parse_timestamp(&serde_json::json!(1_790_000_000)), Some(1_790_000_000.0));
        assert_eq!(parse_timestamp(&serde_json::json!(1_790_000_000_000i64)), Some(1_790_000_000.0));
        assert_eq!(parse_timestamp(&serde_json::json!("1790000000")), Some(1_790_000_000.0));
        assert!(parse_timestamp(&serde_json::json!("2026-09-26T19:30:00+00:00")).is_some());
        assert!(parse_timestamp(&serde_json::json!(true)).is_none());
        assert!(parse_timestamp(&serde_json::json!(0)).is_none());
    }

    #[test]
    fn day_keyer_matches_day_key() {
        let mut keyer = DayKeyer::default();
        for secs in [1_790_000_000.0, 1_790_050_000.5, 1_700_000_000.0, 1_760_000_000.0] {
            assert_eq!(keyer.key(secs), day_key(secs));
        }
    }

    #[test]
    fn hour_keys_round_trip() {
        let mut keyer = DayKeyer::default();
        for secs in [1_790_000_000.0, 1_790_050_123.0, 1_761_436_800.0] {
            let local = hour_key(secs);
            assert_eq!(keyer.hour(secs), utc_hour_key(secs));
            let utc = utc_hour_key(secs);
            assert!(utc.ends_with('Z') && utc.len() == 14);
            assert_eq!(utc_hour_to_local(&utc).unwrap(), local);
            let start = local_hour_secs(&local).unwrap();
            assert!(secs - start >= 0.0 && secs - start < 3_600.0);
        }
    }

    #[test]
    fn fine_keys_are_five_minute_buckets() {
        let mut keyer = DayKeyer::default();
        for secs in [1_790_000_000.0, 1_790_000_299.0, 1_790_000_300.0, 1_761_436_987.0] {
            let local = fine_key(secs);
            assert_eq!(keyer.fine(secs), utc_fine_key(secs));
            assert!(local[14..16].parse::<u32>().unwrap() % 5 == 0);
            let utc = utc_fine_key(secs);
            assert!(utc.ends_with('Z') && utc.len() == 17);
            assert_eq!(utc_fine_to_local(&utc).unwrap(), local);
            let start = local_fine_secs(&local).unwrap();
            assert!(secs - start >= 0.0 && secs - start < 300.0);
        }
    }

    #[test]
    fn project_labels_fold_worktrees_and_windows_paths() {
        assert_eq!(project_name(Some(r"C:\Users\Person\Developer\meter\.claude\worktrees\agent-1")), Some("meter".into()));
        assert_eq!(project_name(Some("/Users/person")), Some("Home folder".into()));
        assert_eq!(project_name(None), None);
    }

    #[test]
    fn codex_managed_worktrees_keep_repository_labels() {
        for (path, expected) in [
            ("/Users/person/.codex/worktrees/ab12/meter", "meter"),
            ("/Users/person/.codex/worktrees/cd34/other/src", "other"),
            (r"C:\Users\Person\.codex\worktrees\ab12\meter", "meter"),
            ("/home/person/.codex/worktrees/ab12/meter/", "meter"),
            ("~/.codex/worktrees/ab12/meter", "meter"),
            ("/root/.codex/worktrees/ab12/meter", "meter"),
            ("/Users/person/Developer/meter/.codex/worktrees/ab12", "meter"),
            ("/Users/person/Developer/meter/.claude/worktrees/agent-a/src", "meter"),
            ("/Users/person/.codex/worktrees/ab12", "Unknown project"),
            ("/Users/person/.codex/worktrees/", "Unknown project"),
            ("/Users/person/.codex/worktrees", "Unknown project"),
            ("/Users/person/.codex/worktrees/ab12/..", "Unknown project"),
        ] {
            assert_eq!(project_name(Some(path)).as_deref(), Some(expected), "{path}");
        }
    }

    #[test]
    fn repeated_local_hour_has_distinct_utc_bucket_keys() {
        let first = parse_timestamp_str("2026-11-01T05:10:00Z").unwrap();
        let second = parse_timestamp_str("2026-11-01T06:10:00Z").unwrap();
        let mut keyer = DayKeyer::default();
        assert_ne!(keyer.hour(first), keyer.hour(second));
        assert_ne!(keyer.fine(first), keyer.fine(second));
        assert_eq!(keyer.hour(first), "2026-11-01T05Z");
        assert_eq!(keyer.hour(second), "2026-11-01T06Z");
    }

    #[test]
    fn calendar_days_back() {
        let now = 1_790_000_000.0;
        let midnight = midnight_days_before(now, 1);
        assert_eq!(hour_key(midnight).ends_with("T00"), true);
        assert!(now - midnight > 86_400.0 && now - midnight < 2.0 * 86_400.0 + 3_600.0);
        assert_eq!(day_key_days_ago(0), day_key(now_secs()));
    }

    #[test]
    fn token_amounts_are_compact() {
        assert_eq!(token_amount(950.0), "950");
        assert_eq!(token_amount(12_300.0), "12.3K");
        assert_eq!(token_amount(4_000_000.0), "4M");
        assert_eq!(token_amount(1_234_000_000.0), "1.2B");
        assert_eq!(token_amount(250_000_000.0), "250M");
    }

    #[test]
    fn masks_emails() {
        assert_eq!(mask_email("someone@example.com"), "s•••@•••.com");
    }
}

/// Absolute starts of the existing UTC detail keys (never interpreted as civil dates).
pub fn utc_hour_secs(key: &str) -> Option<f64> {
    parse_timestamp_str(&format!("{}:00:00Z", key.strip_suffix('Z')?))
}
pub fn utc_fine_secs(key: &str) -> Option<f64> {
    parse_timestamp_str(&format!("{}:00Z", key.strip_suffix('Z')?))
}

pub const DAY_CACHE_LIMIT: usize = 64 << 20;
pub const DAY_SOURCE_GENERATIONS: usize = 8;

/// Immutable exact-byte source receipts; bounded by count, never trimmed to make a write fit.
/// A content-hash collision, race, unreadable backup or cap exhaustion fails visibly.
pub fn bounded_day_read(path: &std::path::Path) -> std::io::Result<Vec<u8>> {
    use std::io::Read;
    let file = std::fs::File::open(path)?;
    let len = file.metadata()?.len();
    if len > DAY_CACHE_LIMIT as u64 { return Err(std::io::Error::new(std::io::ErrorKind::InvalidData,"Activity file exceeds 64 MiB")); }
    // +1 avoids read_to_end's final EOF reserve(32) doubling a multi-MiB buffer.
    let mut data = Vec::with_capacity((len as usize).saturating_add(1));
    file.take(DAY_CACHE_LIMIT as u64 + 1).read_to_end(&mut data)?;
    if data.len() > DAY_CACHE_LIMIT { return Err(std::io::Error::new(std::io::ErrorKind::InvalidData,"Activity file grew beyond 64 MiB")); }
    Ok(data)
}

/// Exact comparison, including EOF, with bounded scratch space instead of another full file.
pub fn day_file_matches(path: &Path, expected: &[u8]) -> std::io::Result<bool> {
    use std::io::Read;
    if expected.len() > DAY_CACHE_LIMIT { return Ok(false); }
    let mut file = std::fs::File::open(path)?;
    if file.metadata()?.len() != expected.len() as u64 { return Ok(false); }
    let mut buffer = [0u8; 64 * 1024];
    for chunk in expected.chunks(buffer.len()) {
        file.read_exact(&mut buffer[..chunk.len()])?;
        if &buffer[..chunk.len()] != chunk { return Ok(false); }
    }
    Ok(file.read(&mut buffer[..1])? == 0)
}

pub fn retain_day_source(path: &std::path::Path, data: &[u8], generations: &mut Vec<String>) -> Result<(), String> {
    use std::io::Write;
    let error = || "Could not preserve exact original activity bytes; previous files were kept".to_string();
    let valid = |g: &str| g.strip_prefix("day-source-").and_then(|g| g.strip_suffix(".bin"))
        .is_some_and(|hash| hash.len() == 16 && hash.bytes().all(|b| b.is_ascii_hexdigit()));
    if data.len() > DAY_CACHE_LIMIT || generations.iter().any(|g| !valid(g)) { return Err(error()); }
    let generation = day_source_generation(data);
    let backup = path.with_extension(&generation);
    let prefix = format!("{}.",path.file_stem().and_then(|p| p.to_str()).ok_or_else(error)?);
    let mut disk = Vec::new(); let mut total = 0u64;
    for entry in std::fs::read_dir(path.parent().ok_or_else(error)?).map_err(|_| error())? {
        let entry = entry.map_err(|_| error())?;
        let name = entry.file_name().to_string_lossy().to_string();
        let Some(g) = name.strip_prefix(&prefix) else { continue; };
        if !g.starts_with("day-source-") { continue; }
        if !valid(g) { return Err(error()); }
        let metadata = entry.metadata().map_err(|_| error())?;
        if !metadata.is_file() { return Err(error()); }
        total = total.checked_add(metadata.len()).ok_or_else(error)?;
        disk.push(g.to_string());
    }
    if generations.iter().any(|g| !disk.contains(g)) { return Err(error()); }
    let existing = disk.contains(&generation);
    let prospective = disk.len() + usize::from(!existing);
    let prospective_bytes = total + if existing { 0 } else { data.len() as u64 };
    if prospective > DAY_SOURCE_GENERATIONS || prospective_bytes > DAY_CACHE_LIMIT as u64 {
        return Err("Activity immutable source cap reached (8 generations / 64 MiB total); all original files kept".into());
    }
    if existing {
        if !day_file_matches(&backup, data).unwrap_or(false) { return Err(error()); }
    } else {
        let mut file = std::fs::OpenOptions::new().write(true).create_new(true).open(&backup).map_err(|_| error())?;
        file.write_all(data).and_then(|_| file.sync_all()).map_err(|_| error())?;
        if !day_file_matches(&backup, data).unwrap_or(false) { return Err(error()); }
        disk.push(generation.clone());
    }
    if !day_file_matches(path, data).unwrap_or(false) { return Err(error()); }
    // Receipts orphaned by failed publications still consume the cap and remain discoverable.
    disk.sort();
    for g in disk { if g != generation && !generations.contains(&g) { generations.push(g); } }
    generations.retain(|g| g != &generation); generations.push(generation);
    Ok(())
}

pub fn day_source_generation(data: &[u8]) -> String {
    let hash = data.iter().fold(0xcbf29ce484222325u64, |h,b| (h ^ *b as u64).wrapping_mul(0x100000001b3));
    format!("day-source-{hash:016x}.bin")
}

/// Stream-hashes a bounded legacy source file using 64 KiB stack scratch space (zero whole-file alloc).
pub fn day_source_generation_file(path: &Path) -> std::io::Result<(String, u64)> {
    use std::io::Read;
    let mut file = std::fs::File::open(path)?;
    if file.metadata()?.len() > DAY_CACHE_LIMIT as u64 {
        return Err(std::io::Error::new(std::io::ErrorKind::InvalidData, "Activity file exceeds 64 MiB"));
    }
    let mut hash = 0xcbf29ce484222325u64;
    let mut total = 0usize;
    let mut buffer = [0u8; 64 * 1024];
    loop {
        let count = match file.read(&mut buffer) {
            Ok(0) => break,
            Ok(n) => n,
            Err(ref e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(error) => return Err(error),
        };
        total = total.saturating_add(count);
        if total > DAY_CACHE_LIMIT {
            return Err(std::io::Error::new(std::io::ErrorKind::InvalidData, "Activity file grew beyond 64 MiB"));
        }
        for &byte in &buffer[..count] {
            hash = (hash ^ byte as u64).wrapping_mul(0x100000001b3);
        }
    }
    Ok((format!("day-source-{hash:016x}.bin"), total as u64))
}

/// Byte-for-byte comparison of two bounded files, including EOF, using two 64 KiB stack buffers.
pub fn day_files_match(a: &Path, b: &Path) -> std::io::Result<bool> {
    use std::io::Read;
    let mut file_a = std::fs::File::open(a)?;
    let mut file_b = std::fs::File::open(b)?;
    let len_a = file_a.metadata()?.len();
    let len_b = file_b.metadata()?.len();
    if len_a != len_b || len_a > DAY_CACHE_LIMIT as u64 { return Ok(false); }
    let mut buf_a = [0u8; 64 * 1024];
    let mut buf_b = [0u8; 64 * 1024];
    let mut remaining = len_a as usize;
    while remaining > 0 {
        let chunk = remaining.min(buf_a.len());
        file_a.read_exact(&mut buf_a[..chunk])?;
        file_b.read_exact(&mut buf_b[..chunk])?;
        if buf_a[..chunk] != buf_b[..chunk] { return Ok(false); }
        remaining -= chunk;
    }
    Ok(file_a.read(&mut buf_a[..1])? == 0 && file_b.read(&mut buf_b[..1])? == 0)
}

/// Streaming variant of `retain_day_source` that avoids holding a whole-file buffer on receipt reuse.
/// Returns the immutable receipt path so callers can re-verify `path` byte-for-byte without keeping bytes in RAM.
pub fn retain_day_source_file(path: &Path, generations: &mut Vec<String>) -> Result<PathBuf, String> {
    let error = || "Could not preserve exact original activity bytes; previous files were kept".to_string();
    let valid = |g: &str| g.strip_prefix("day-source-").and_then(|g| g.strip_suffix(".bin"))
        .is_some_and(|hash| hash.len() == 16 && hash.bytes().all(|b| b.is_ascii_hexdigit()));
    if generations.iter().any(|g| !valid(g)) { return Err(error()); }
    let (generation, source_len) = day_source_generation_file(path).map_err(|_| error())?;
    let backup = path.with_extension(&generation);
    let prefix = format!("{}.", path.file_stem().and_then(|p| p.to_str()).ok_or_else(error)?);
    let mut disk = Vec::new();
    let mut total = 0u64;
    for entry in std::fs::read_dir(path.parent().ok_or_else(error)?).map_err(|_| error())? {
        let entry = entry.map_err(|_| error())?;
        let name = entry.file_name().to_string_lossy().to_string();
        let Some(g) = name.strip_prefix(&prefix) else { continue; };
        if !g.starts_with("day-source-") { continue; }
        if !valid(g) { return Err(error()); }
        let metadata = entry.metadata().map_err(|_| error())?;
        if !metadata.is_file() { return Err(error()); }
        total = total.checked_add(metadata.len()).ok_or_else(error)?;
        disk.push(g.to_string());
    }
    if generations.iter().any(|g| !disk.contains(g)) { return Err(error()); }
    let existing = disk.contains(&generation);
    let prospective = disk.len() + usize::from(!existing);
    let prospective_bytes = total + if existing { 0 } else { source_len };
    if prospective > DAY_SOURCE_GENERATIONS || prospective_bytes > DAY_CACHE_LIMIT as u64 {
        return Err("Activity immutable source cap reached (8 generations / 64 MiB total); all original files kept".into());
    }
    if existing {
        if !day_files_match(&backup, path).unwrap_or(false) { return Err(error()); }
    } else {
        let data = bounded_day_read(path).map_err(|_| error())?;
        if day_source_generation(&data) != generation { return Err(error()); }
        retain_day_source(path, &data, generations)?;
        return Ok(backup);
    }
    disk.sort();
    for g in disk { if g != generation && !generations.contains(&g) { generations.push(g); } }
    generations.retain(|g| g != &generation);
    generations.push(generation);
    Ok(backup)
}

#[cfg(test)]
mod day_source_tests {
    use super::*;
    #[test]
    fn chunked_receipt_comparison_checks_boundaries_and_eof() {
        let path = std::env::temp_dir().join(format!("aimeter-compare-{}", uuid::Uuid::new_v4()));
        let data = vec![19; 128 * 1024 + 1];
        std::fs::write(&path, &data).unwrap();
        assert!(day_file_matches(&path, &data).unwrap());
        let mut altered = data.clone();
        altered[64 * 1024] = 20;
        assert!(!day_file_matches(&path, &altered).unwrap());
        assert!(!day_file_matches(&path, &data[..data.len()-1]).unwrap());
        altered.push(19);
        assert!(!day_file_matches(&path, &altered).unwrap());
        std::fs::write(&path, []).unwrap();
        assert!(day_file_matches(&path, &[]).unwrap());
        std::fs::remove_file(&path).unwrap();
        assert!(day_file_matches(&path, &[]).is_err());
    }
    #[test]
    fn receipt_reuse_verifies_bytes_and_orphans_consume_capacity() {
        let dir=std::env::temp_dir().join(format!("aimeter-day-receipts-{}",uuid::Uuid::new_v4()));
        std::fs::create_dir(&dir).unwrap(); let source=dir.join("activity.bin");
        std::fs::write(&source,b"first").unwrap(); let mut generations=Vec::new();
        retain_day_source(&source,b"first",&mut generations).unwrap();
        let receipt=source.with_extension(&generations[0]); std::fs::write(&receipt,b"wrong").unwrap();
        assert!(retain_day_source(&source,b"first",&mut generations).is_err(),"same manifest cannot bypass byte verification");
        std::fs::write(&receipt,b"first").unwrap();
        // Each failed envelope publication leaves an immutable receipt outside its old manifest.
        for index in 1..DAY_SOURCE_GENERATIONS {
            let data=format!("source-{index}"); std::fs::write(&source,&data).unwrap();
            retain_day_source(&source,data.as_bytes(),&mut Vec::new()).unwrap();
        }
        std::fs::write(&source,b"ninth").unwrap();
        assert!(retain_day_source(&source,b"ninth",&mut Vec::new()).is_err());
        assert_eq!(std::fs::read(&source).unwrap(),b"ninth");
        std::fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn streaming_day_source_hash_and_file_compare_match_in_memory() {
        let dir = std::env::temp_dir().join(format!("aimeter-day-stream-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir(&dir).unwrap();
        let source = dir.join("activity.bin");
        let payload: Vec<u8> = (0..(130 * 1024 + 7)).map(|i| (i % 251) as u8).collect();
        std::fs::write(&source, &payload).unwrap();
        let (stream_gen, stream_len) = day_source_generation_file(&source).unwrap();
        assert_eq!(stream_gen, day_source_generation(&payload));
        assert_eq!(stream_len as usize, payload.len());
        let mut generations = Vec::new();
        let backup = retain_day_source_file(&source, &mut generations).unwrap();
        assert_eq!(generations, vec![stream_gen.clone()]);
        assert!(day_files_match(&source, &backup).unwrap());
        // Reuse path (receipt already exists on disk) verifies byte-for-byte.
        let backup2 = retain_day_source_file(&source, &mut generations).unwrap();
        assert_eq!(backup2, backup);
        // Corrupting the receipt must still be rejected.
        let mut bad = payload.clone();
        bad[70_000] ^= 0xff;
        std::fs::write(&backup, &bad).unwrap();
        assert!(!day_files_match(&source, &backup).unwrap());
        assert!(retain_day_source_file(&source, &mut generations).is_err());
        std::fs::remove_dir_all(dir).unwrap();
    }
}
