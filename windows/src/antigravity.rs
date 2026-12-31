//! Per-model quota from Antigravity's local language server while the app runs. The server's
//! per-launch CSRF token is read from its command line and used only for the bounded loopback read;
//! it is never persisted or logged.

use crate::calibration::antigravity::{self as calibration, AntigravityCollector, LIST_PATH, MAX_BYTES, METADATA_PATH, STEPS_PATH};
use crate::http;
use crate::model::{antigravity_email, Entry, Fix, QuotaIdentity, ReadError, UsageReport, Window};
use crate::util::{json_number, now_secs, parse_timestamp};
use crate::win;
use serde_json::Value;
use std::collections::{BTreeMap, HashSet};
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

pub const PATH: &str = "/exa.language_server_pb.LanguageServerService/GetUserStatus";
const BODY: &[u8] = br#"{"metadata":{"ideName":"antigravity","extensionName":"antigravity","locale":"en"}}"#;

pub struct Server {
    pub pid: u32,
    csrf_token: String,
    pub ports: Vec<u16>,
}

fn not_running() -> ReadError {
    ReadError::new("Open Antigravity to read its quota. It is only available while the app runs.").with_fix(Fix::OpenApp("Antigravity".into()))
}

/// Antigravity's own language server processes (not Windsurf's or other Codeium builds).
pub fn discover() -> Vec<Server> {
    let mut servers = Vec::new();
    let mut seen = HashSet::new();
    let mut processes: Vec<(u32, String, String, Option<String>)> = Vec::new();
    for (pid, exe) in win::processes() {
        if !exe.to_lowercase().starts_with("language_server") {
            continue;
        }
        let image = win::process_image_path(pid).unwrap_or_default();
        let command_line = win::process_command_line(pid);
        processes.push((pid, exe, image, command_line));
    }

    for entry in daemon_entries(&default_daemon_dirs()) {
        let Some((pid, _, image, _)) = processes.iter().find(|(p, _, _, _)| *p == entry.pid) else { continue };
        let lower_image = image.to_lowercase().replace('/', "\\");
        if !lower_image.contains("antigravity") { continue; }
        let listened: Vec<u16> = win::listening_ports(entry.pid).into_iter()
            .filter(|(_, addr)| *addr == [127, 0, 0, 1] || *addr == [0, 0, 0, 0])
            .map(|(port, _)| port).collect();
        let ports = select_daemon_ports(&entry, &listened);
        if !ports.is_empty() {
            let key = format!("{}|{}", entry.pid, entry.csrf_token);
            if seen.insert(key) {
                servers.push(Server { pid: entry.pid, csrf_token: entry.csrf_token, ports });
            }
        }
    }

    for (pid, _, image, command_line) in processes {
        let Some(command_line) = command_line else { continue };
        let Some(token) = parse_command_line(&image, &command_line) else { continue };
        let ports: Vec<u16> = win::listening_ports(pid).into_iter().filter(|(_, addr)| *addr == [127, 0, 0, 1] || *addr == [0, 0, 0, 0]).map(|(port, _)| port).collect();
        if !ports.is_empty() {
            let key = format!("{pid}|{token}");
            if seen.insert(key) {
                servers.push(Server { pid, csrf_token: token, ports });
            }
        }
    }
    servers
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DaemonMetadata {
    pub pid: u32,
    pub csrf_token: String,
    pub https_port: Option<u16>,
    pub http_port: Option<u16>,
    pub modified: SystemTime,
}

pub fn default_daemon_dirs() -> Vec<PathBuf> {
    let Some(home) = std::env::var_os("USERPROFILE").map(PathBuf::from) else { return Vec::new() };
    let gemini = home.join(".gemini");
    vec![gemini.join("antigravity").join("daemon"), gemini.join("antigravity-cli").join("daemon")]
}

pub fn parse_daemon_metadata(data: &[u8], modified: SystemTime) -> Option<DaemonMetadata> {
    if data.is_empty() || data.len() > 65_536 { return None; }
    let root: Value = serde_json::from_slice(data).ok()?;
    let pid_num = json_number(root.get("pid")?)?;
    if pid_num <= 0.0 || pid_num > u32::MAX as f64 || pid_num.fract() != 0.0 { return None; }
    let pid = pid_num as u32;
    let token = root.get("csrfToken")?.as_str()?.trim();
    if token.is_empty() { return None; }
    let valid_port = |key: &str| -> Option<u16> {
        let val = json_number(root.get(key)?)?;
        (val >= 1.0 && val <= u16::MAX as f64 && val.fract() == 0.0).then_some(val as u16)
    };
    let https_port = valid_port("httpsPort");
    let http_port = valid_port("httpPort");
    if https_port.is_none() && http_port.is_none() { return None; }
    Some(DaemonMetadata { pid, csrf_token: token.to_string(), https_port, http_port, modified })
}

fn select_daemon_ports(entry: &DaemonMetadata, listened: &[u16]) -> Vec<u16> {
    let preferred: Vec<u16> = [entry.https_port, entry.http_port].into_iter().flatten().collect();
    if listened.is_empty() { return preferred; }
    let mut ordered: Vec<u16> = preferred.iter().copied().filter(|p| listened.contains(p)).collect();
    for port in listened {
        if !ordered.contains(port) { ordered.push(*port); }
    }
    ordered
}

fn daemon_entries(dirs: &[PathBuf]) -> Vec<DaemonMetadata> {
    let mut entries = Vec::new();
    for dir in dirs {
        let Ok(read) = std::fs::read_dir(dir) else { continue };
        for item in read.flatten() {
            let path: PathBuf = item.path();
            if path.extension().and_then(|e| e.to_str()).map(|e| e.eq_ignore_ascii_case("json")) != Some(true) { continue; }
            let Ok(meta) = std::fs::symlink_metadata(&path) else { continue };
            if meta.file_type().is_symlink() || !meta.is_file() || meta.len() > 65_536 { continue; }
            let Ok(bytes) = std::fs::read(&path) else { continue };
            let modified = meta.modified().unwrap_or(SystemTime::UNIX_EPOCH);
            if let Some(parsed) = parse_daemon_metadata(&bytes, modified) {
                entries.push(parsed);
            }
        }
    }
    entries.sort_by(|a, b| b.modified.cmp(&a.modified));
    entries
}

/// Returns the CSRF token when the process is Antigravity's language server.
pub fn parse_command_line(image: &str, command_line: &str) -> Option<String> {
    let lower_image = image.to_lowercase().replace('/', "\\");
    let lower_line = command_line.to_lowercase();
    let is_antigravity = lower_image.contains("antigravity") || lower_line.contains("--app_data_dir antigravity") || lower_line.contains("antigravity\\resources");
    if !is_antigravity {
        return None;
    }
    let parts: Vec<&str> = command_line.split_whitespace().collect();
    let index = parts.iter().position(|p| *p == "--csrf_token" || p.starts_with("--csrf_token="))?;
    let token = if let Some(value) = parts[index].strip_prefix("--csrf_token=") {
        value
    } else {
        parts.get(index + 1).copied().unwrap_or("")
    };
    let token = token.trim_matches('"');
    (!token.is_empty() && !token.starts_with("--")).then(|| token.to_string())
}

struct Endpoint<'a> {
    server: &'a Server,
    port: u16,
    scheme: &'static str,
}

#[derive(Clone, PartialEq, Eq)]
struct ServerFingerprint {
    pid: u32,
    port: u16,
    scheme: &'static str,
    csrf: [u8; 32],
}

impl Endpoint<'_> {
    fn fingerprint(&self) -> Option<ServerFingerprint> {
        Some(ServerFingerprint {
            pid: self.server.pid, port: self.port, scheme: self.scheme,
            csrf: crate::claude_cooldown::sha256(self.server.csrf_token.as_bytes())?,
        })
    }

    fn post(&self, path: &str, body: &[u8]) -> Result<Vec<u8>, ()> {
        if !matches!(path, PATH | LIST_PATH | METADATA_PATH | STEPS_PATH) { return Err(()); }
        let url = format!("{}://127.0.0.1:{}{path}", self.scheme, self.port);
        let headers = [("Connect-Protocol-Version", "1"), ("X-Codeium-Csrf-Token", self.server.csrf_token.as_str())];
        let response = http::loopback_post(&url, body, &headers, MAX_BYTES, Duration::from_secs(4))
            .map_err(|_| ())?;
        if response.status == 200 { Ok(response.body) } else { Err(()) }
    }
}

fn with_status<T>(read: impl FnOnce(&Endpoint<'_>, Vec<u8>) -> Result<T, ReadError>) -> Result<T, ReadError> {
    let servers = discover();
    if servers.is_empty() { return Err(not_running()); }
    for server in &servers {
        for port in &server.ports {
            for scheme in ["https", "http"] {
                let endpoint = Endpoint { server, port: *port, scheme };
                if let Ok(status) = endpoint.post(PATH, BODY) { return read(&endpoint, status); }
            }
        }
    }
    Err(ReadError::new("Antigravity is running but its quota service did not respond.").with_fix(Fix::OpenApp("Antigravity".into())))
}

pub fn read_usage() -> Result<UsageReport, ReadError> {
    with_status(|_, status| {
        let mut report = report(&status)?;
        report.calibration_mapping = calibration::mapping_fingerprint(&status, &report);
        Ok(report)
    })
}

#[derive(Clone, Default)]
pub(crate) struct CalibrationSession {
    server: Option<ServerFingerprint>,
    collector: AntigravityCollector,
}

impl CalibrationSession {
    pub(crate) fn invalidate(&mut self) {
        self.server = None;
        self.collector.invalidate();
    }
}

/// The calibration bracket runs against the same resolved process, port, scheme and token
/// as the initial quota read. A different server can start only a new prospective baseline.
pub(crate) fn read_calibration(session: &mut CalibrationSession) -> Result<UsageReport, ReadError> {
    let result = with_status(|endpoint, status| {
        calibrate_with(session, endpoint.fingerprint(), &status, now_secs(), |path, body| {
            endpoint.post(path, &serde_json::to_vec(body).map_err(|_| ())?)
        })
    });
    if result.is_err() { session.invalidate(); }
    result
}

fn calibrate_with(session: &mut CalibrationSession, server: Option<ServerFingerprint>, status: &[u8],
    now: f64, fetch: impl FnMut(&str, &Value) -> Result<Vec<u8>, ()>) -> Result<UsageReport, ReadError> {
    let mut before = report(status)?;
    if server != session.server || server.is_none() {
        session.invalidate();
        session.server = server;
    }
    if session.server.is_none() {
        before.calibration_mapping = calibration::mapping_fingerprint(status, &before);
        before.calibration_reading = Some(calibration::scoped(&before));
        return Ok(before);
    }
    let (mut report, mapping, reading) = session.collector.sample(status, &before, now, fetch);
    report.calibration_mapping = mapping;
    report.calibration_reading = Some(reading);
    Ok(report)
}

/// Raw body for `--probe`.
pub fn probe() -> Result<Vec<u8>, ReadError> {
    with_status(|_, status| Ok(status)).map_err(|_| not_running())
}

/// Only the top-level userStatus can bind an email and its own quota subtree. Legacy
/// unscoped responses still display but establish no owner. Exact variants remain separate.
pub fn report(data: &[u8]) -> Result<UsageReport, ReadError> {
    let root: Value = serde_json::from_slice(data).map_err(|_| ReadError::invalid("Antigravity"))?;
    let mut windows: BTreeMap<String, Window> = BTreeMap::new();
    let status = root.get("userStatus").filter(|status| status.is_object());
    let plan = status.and_then(|status| status.pointer("/planStatus/planInfo"))
        .or_else(|| root.get("planInfo"))
        .and_then(|info| info.get("planName")).and_then(Value::as_str)
        .filter(|name| !name.trim().is_empty()).map(str::to_owned);
    let quota_identity = status.and_then(|status| status.get("email")).and_then(Value::as_str)
        .and_then(antigravity_email).map(QuotaIdentity::Antigravity);
    visit(status.unwrap_or(&root), &mut windows);
    if windows.is_empty() {
        return Err(ReadError::invalid("Antigravity"));
    }
    let entries = windows
        .into_iter()
        .map(|(label, window)| Entry { id: format!("antigravity/model-v2/{label}"), bucket_id: "antigravity".into(), bucket_name: "Antigravity".into(), window })
        .collect();
    Ok(UsageReport { entries, plan, quota_identity, ..Default::default() })
}

fn visit(value: &Value, windows: &mut BTreeMap<String, Window>) {
    match value {
        Value::Object(object) => {
            if let Some(quota) = object.get("quotaInfo").filter(|q| q.is_object()) {
                let name = ["label", "displayName", "modelName"].iter().find_map(|k| object.get(*k).and_then(Value::as_str)).filter(|s| !s.trim().is_empty());
                if let Some(name) = name {
                    let label = name.to_string();
                    let remaining = match quota.get("remainingFraction") {
                        None => Some(0.0), // protobuf omission means zero; present malformed values do not
                        Some(value) => json_number(value).filter(|f| f.is_finite() && (0.0..=1.0).contains(f)),
                    };
                    let used = remaining.map(|f| (1.0 - f) * 100.0);
                    let improves = used.map(|u| windows.get(&label).and_then(|w| w.used).map(|old| u > old).unwrap_or(true)).unwrap_or(false);
                    if !windows.contains_key(&label) || improves {
                        windows.insert(label.clone(), Window::new(used, None, quota.get("resetTime").and_then(parse_timestamp).filter(|time| *time > 0.0), Some(label)));
                    }
                }
            }
            for child in object.values() {
                visit(child, windows);
            }
        }
        Value::Array(items) => items.iter().for_each(|item| visit(item, windows)),
        _ => {}
    }
}

/// "Gemini 3.1 Pro (High)" → "Gemini 3.1 Pro".
pub fn model_family(name: &str) -> String {
    if name.ends_with(')') {
        if let Some(open) = name.rfind(" (") {
            return name[..open].to_string();
        }
    }
    name.to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn calibration_is_bound_to_one_local_server_and_verified_status() {
        use serde_json::json;

        let now = 1_800_000_000.0;
        let status = |email: &str| serde_json::to_vec(&json!({"userStatus": {
            "email": email, "planStatus": {"planInfo": {"planName": "Pro"}},
            "cascadeModelConfigData": {"clientModelConfigs": [{"label": "Gemini Flash",
                "modelOrAlias": {"model": "MODEL_FLASH"},
                "quotaInfo": {"remainingFraction": 0.5, "resetTime": crate::util::iso(now + 3600.0)}}]}
        }})).unwrap();
        let before = status("first@example.test");
        let switched = status("second@example.test");
        let server = Server { pid: 42, csrf_token: "fixture-csrf".into(), ports: vec![1234] };
        let endpoint = Endpoint { server: &server, port: 1234, scheme: "https" };
        let changed_endpoint = Endpoint { port: 1235, ..endpoint };
        let mut session = CalibrationSession::default();
        let mut sample = |fingerprint, cutoff, after: &[u8]| {
            let mut calls = Vec::new();
            let report = calibrate_with(&mut session, fingerprint, &before, cutoff, |path, _| {
                calls.push(path.to_owned());
                match path {
                    LIST_PATH => Ok(b"{}".to_vec()),
                    PATH => Ok(after.to_vec()),
                    _ => panic!("unexpected metadata path"),
                }
            }).unwrap();
            assert_eq!(calls, [LIST_PATH, LIST_PATH, PATH]);
            report
        };
        let generation = |report: &UsageReport| report.calibration_reading.as_ref().unwrap()
            .counters["antigravity/model-v2/Gemini Flash"].generation;
        let first = sample(endpoint.fingerprint(), now, &before);
        let continued = sample(endpoint.fingerprint(), now + 60.0, &before);
        assert_eq!(generation(&continued), generation(&first));
        let restarted = sample(changed_endpoint.fingerprint(), now + 120.0, &before);
        assert_ne!(generation(&restarted), generation(&first));
        let changed = sample(changed_endpoint.fingerprint(), now + 180.0, &switched);
        assert_eq!(changed.quota_identity, Some(QuotaIdentity::Antigravity("second@example.test".into())));
        assert!(changed.calibration_reading.as_ref().unwrap().counters.is_empty());
        assert!(changed.calibration_mapping.is_some());
        let encoded = serde_json::to_value(&changed).unwrap();
        assert!(encoded.get("calibration_mapping").is_none());
        assert!(encoded.get("calibration_reading").is_none());
    }

    #[test]
    fn quota_walk_preserves_variants_and_missing_fraction() {
        let report = report(include_bytes!("../fixtures/antigravity-status.json")).unwrap();
        let labels: Vec<&str> = report.entries.iter().map(|e| e.window.period_name.as_deref().unwrap()).collect();
        assert_eq!(labels, ["Claude Opus 4.6 (Thinking)", "Gemini 3.1 Pro (High)", "Gemini 3.1 Pro (Low)", "Gemini 3.8 Flash"]);
        assert_eq!(report.entries[0].window.used, Some(100.0));
        assert_eq!(report.entries[1].window.used, Some(75.0));
        assert_eq!(report.entries[2].window.used, Some(0.0));
        assert!((report.entries[3].window.used.unwrap() - 10.0).abs() < 1e-9);
        assert!(report.entries.iter().all(|e| e.id.starts_with("antigravity/model-v2/")));
        assert_eq!(report.plan.as_deref(), Some("Pro"));
        assert!(super::report(br#"{"nothing":true}"#).is_err());
    }

    #[test]
    fn malformed_present_quota_is_unknown() {
        for invalid in ["null", "true", "\"bad\"", "-0.1", "1.1", "{}", "[]"] {
            let data = format!(r#"{{"models":[{{"label":"Gemini (High)","quotaInfo":{{"remainingFraction":{invalid}}}}}]}}"#);
            let parsed = report(data.as_bytes()).unwrap();
            assert_eq!(parsed.entries[0].window.used, None, "{invalid}");
        }
        let duplicate = report(br#"{"models":[{"label":"A","quotaInfo":{"remainingFraction":null}},{"label":"A","quotaInfo":{"remainingFraction":0.4}},{"label":"A","quotaInfo":{"remainingFraction":true}}]}"#).unwrap();
        assert_eq!(duplicate.entries.len(), 1);
        assert_eq!(duplicate.entries[0].window.used, Some(60.0));
    }

    #[test]
    fn only_same_status_email_and_scoped_plan_bind_to_model_quotas() {
        let report = report(br#"{"email":"root@example.com","planInfo":{"planName":"Fallback"},
            "other":{"label":"Root decoy","quotaInfo":{"remainingFraction":0.1}},
            "userStatus":{"email":"Exact@EXAMPLE.com","teamId":"decoy",
                "profile":{"email":"nested@example.com","planName":"Nested decoy"},
                "planStatus":{"planInfo":{"planName":"Scoped"}},
                "models":[{"label":"Gemini (High)","quotaInfo":{"remainingFraction":0.25,"resetTime":"invalid"}},
                          {"label":"Gemini (Low)","quotaInfo":{"remainingFraction":null}}]}}"#).unwrap();
        assert_eq!(report.quota_identity, Some(QuotaIdentity::Antigravity("exact@example.com".into())));
        assert_eq!(report.plan.as_deref(), Some("Scoped"));
        assert!(report.account.is_none() && report.account_type.is_none() && report.workspace.is_none());
        assert_eq!(report.entries.iter().map(|e| e.window.label()).collect::<Vec<_>>(), ["Gemini (High)", "Gemini (Low)"]);
        assert_eq!(report.entries[0].window.used, Some(75.0));
        assert_eq!(report.entries[1].window.used, None);
        assert!(report.entries.iter().all(|entry| entry.window.duration_min.is_none() && entry.window.resets_at.is_none()));

        let legacy = super::report(br#"{"email":"root@example.com","planInfo":{"planName":"Fallback"},
            "models":[{"label":"Legacy","quotaInfo":{"remainingFraction":0.75}}]}"#).unwrap();
        assert!(legacy.quota_identity.is_none());
        assert_eq!(legacy.plan.as_deref(), Some("Fallback"));

        let missing = super::report(br#"{"models":[{"label":"Root decoy","quotaInfo":{"remainingFraction":0.9}}],
            "userStatus":{"profile":{"email":"nested@example.com"},"email":"bad@example"}}"#);
        assert!(missing.is_err(), "an identified or unidentified userStatus never borrows root allowances");
    }

    #[test]
    fn command_line_filter() {
        let image = r"C:\Users\x\AppData\Local\Programs\Antigravity\resources\bin\language_server.exe";
        let line = format!("\"{image}\" --enable_lsp --csrf_token abc-123 --extension_server_port 5000");
        assert_eq!(parse_command_line(image, &line).as_deref(), Some("abc-123"));
        assert_eq!(parse_command_line(image, "x --csrf_token=tok").as_deref(), Some("tok"));
        assert_eq!(parse_command_line(r"C:\Windsurf\language_server.exe", "x --csrf_token tok"), None);
        assert_eq!(parse_command_line(image, "x --csrf_token --other"), None);
    }

    #[test]
    fn daemon_metadata_parses_and_prefers_https() {
        let json = br#"{"pid":1001,"httpsPort":60838,"httpPort":60839,"csrfToken":"test-csrf"}"#;
        let parsed = parse_daemon_metadata(json, SystemTime::UNIX_EPOCH).unwrap();
        assert_eq!(parsed.pid, 1001);
        assert_eq!(parsed.csrf_token, "test-csrf");
        assert_eq!(select_daemon_ports(&parsed, &[60839, 60838]), vec![60838, 60839]);
        assert_eq!(parse_daemon_metadata(br#"{"pid":0,"httpsPort":60838,"csrfToken":"x"}"#, SystemTime::UNIX_EPOCH), None);
        assert_eq!(parse_daemon_metadata(br#"{"pid":10,"httpsPort":70000,"csrfToken":"x"}"#, SystemTime::UNIX_EPOCH), None);
    }
}
