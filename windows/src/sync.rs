//! Tailnet sync (docs/SNAPSHOT.md): serve `/v1/snapshot` and `/v1/health` on this PC's Tailscale
//! IPv4 only, port 47823, with the shared bearer token; retry failed polls before the normal five-minute cadence.
//! The token is read from `%USERPROFILE%\.ai-meter\sync-token` and never logged or displayed.

use crate::activity::CachedAccount;
use crate::http;
use crate::model::Provider;
use crate::util::{ai_meter_dir, app_data_dir, atomic_write, hidden_command, now_secs, parse_timestamp};
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::net::Ipv4Addr;
use std::path::PathBuf;
use std::time::{Duration, Instant};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::sync::mpsc::{self, Receiver, TryRecvError};

static HISTORY_WRITE_BLOCKED: AtomicBool = AtomicBool::new(false);

fn peer_read_unavailable(value: &Value) -> bool {
    value.get("source_unavailable").and_then(Value::as_bool) == Some(true)
        || value.get("status").and_then(Value::as_str) != Some("ok")
        || value.get("error").is_some_and(|error| !error.is_null())
}

pub(crate) fn peer_organization_uuid(value: &Value, provider: Provider) -> Option<String> {
    if provider != Provider::Claude { return None; }
    let id = value.get("organization_uuid")?.as_str()?.trim();
    (!id.is_empty() && id.len() <= 128 && id.bytes().all(|byte| byte.is_ascii_alphanumeric() || byte == b'-'))
        .then(|| id.to_ascii_lowercase())
}

/// Peers that predate Codex plan classes send no account type; classify their plan as a local read would, so
/// the same login keeps one identity across devices. Claude's missing metadata stays unknown.
pub fn peer_account_type(value: &Value, provider: Provider) -> Option<String> {
    value.get("account_type").and_then(Value::as_str).map(str::to_string).or_else(|| {
        (provider == Provider::Codex).then(|| crate::model::codex_account_kind(value.get("plan").and_then(Value::as_str)))
            .flatten().map(str::to_string)
    })
}

fn peer_account_id(value: &Value, email_key: &str) -> Option<String> {
    value.get(email_key).and_then(Value::as_str).map(|email| crate::activity::account_id(email,
        value.get("account_type").and_then(Value::as_str), value.get("workspace").and_then(Value::as_str)))
}

pub const PORT: u16 = 47823;
/// Quota snapshots become stale; historical usage metadata is retained separately.
pub const STALE_AFTER: f64 = 15.0 * 60.0;

pub fn token_path() -> PathBuf {
    ai_meter_dir().join("sync-token")
}

/// The shared secret is exactly 32 random bytes encoded as 64 hex characters.
pub fn read_token() -> Option<String> {
    let text = std::fs::read_to_string(token_path()).ok()?;
    let token = text.trim().to_string();
    valid_token(&token).then_some(token)
}

fn valid_token(token: &str) -> bool {
    token.len() == 64 && token.bytes().all(|b| b.is_ascii_hexdigit())
}

pub fn is_tailscale(ip: Ipv4Addr) -> bool {
    let octets = ip.octets();
    octets[0] == 100 && (64..=127).contains(&octets[1])
}

fn tailscale_exe() -> Option<PathBuf> {
    let installed = PathBuf::from(r"C:\Program Files\Tailscale\tailscale.exe");
    if installed.is_file() {
        return Some(installed);
    }
    crate::util::which("tailscale", &[".exe"]).into_iter().next()
}

fn tailscale(args: &[&str]) -> Option<Vec<u8>> {
    let exe = tailscale_exe()?;
    let mut command = hidden_command(exe);
    command.args(args);
    let output = crate::util::output_with_timeout(command, Duration::from_secs(8))?;
    output.status.success().then_some(output.stdout)
}

/// This device's Tailscale IPv4 address, discovered at runtime.
pub fn local_address() -> Option<Ipv4Addr> {
    let output = tailscale(&["ip", "-4"])?;
    String::from_utf8_lossy(&output).lines().filter_map(|l| l.trim().parse::<Ipv4Addr>().ok()).find(|ip| is_tailscale(*ip))
}

/// Online tailnet devices owned by the same Tailscale user as this one (never nodes shared in
/// from other users), from `tailscale status --json`. A missing peer map is inconclusive.
fn same_user_peers(status: &Value) -> Option<Vec<Ipv4Addr>> {
    let me = status.get("Self")?.get("UserID")?.as_i64()?;
    let peers = status.get("Peer")?.as_object()?;
    let mut addresses = Vec::new();
    for peer in peers.values() {
        if peer.get("Online").and_then(Value::as_bool) != Some(true) || peer.get("UserID").and_then(Value::as_i64) != Some(me) {
            continue;
        }
        if peer.get("ShareeNode").and_then(Value::as_bool) == Some(true) {
            continue;
        }
        let ip = peer.get("TailscaleIPs").and_then(Value::as_array).and_then(|a| a.iter().filter_map(Value::as_str).find_map(|s| s.parse::<Ipv4Addr>().ok()));
        if let Some(ip) = ip.filter(|ip| is_tailscale(*ip)) {
            addresses.push(ip);
        }
    }
    Some(addresses)
}

fn explicit_addresses(list: &Value) -> Vec<Ipv4Addr> {
    list.as_array().into_iter().flatten().filter_map(Value::as_str)
        .filter_map(|s| s.trim().parse::<Ipv4Addr>().ok())
        .filter(|ip| is_tailscale(*ip)).collect()
}

/// Where the sync token may be sent: `~/.ai-meter/peers.json` plus same-user tailnet devices.
pub fn peer_addresses(own: Option<Ipv4Addr>) -> (Vec<Ipv4Addr>, bool) {
    let auto = tailscale(&["status", "--json"])
        .and_then(|output| serde_json::from_slice::<Value>(&output).ok())
        .and_then(|status| same_user_peers(&status));
    let discovered = auto.is_some();
    let mut addresses = auto.unwrap_or_default();
    if let Ok(data) = std::fs::read(ai_meter_dir().join("peers.json")) {
        if let Ok(list) = serde_json::from_slice::<Value>(&data) {
            addresses.extend(explicit_addresses(&list));
        }
    }
    addresses.retain(|ip| Some(*ip) != own);
    addresses.sort();
    addresses.dedup();
    (addresses, discovered)
}

#[derive(Clone, Default)]
struct PollAttempt {
    started_at: Option<f64>,
    failures: usize,
    error: Option<&'static str>,
}

impl PollAttempt {
    const RETRIES: [f64; 4] = [30.0, 60.0, 120.0, 300.0];

    fn due(&self, now: f64) -> bool {
        let interval = if self.failures == 0 { 300.0 } else { Self::RETRIES[self.failures - 1] };
        self.started_at.map(|start| now < start || now - start >= interval).unwrap_or(true)
    }

    fn finish(&mut self, success: bool) {
        self.failures = if success { 0 } else { (self.failures + 1).min(Self::RETRIES.len()) };
    }
}

/// After a forced poll, recheck discovery while the tailnet may still be recovering.
#[derive(Clone)]
struct DiscoveryWarmup {
    last_check: f64,
    next: usize,
}

impl DiscoveryWarmup {
    const DELAYS: [f64; 3] = [30.0, 60.0, 120.0];

    fn due(&self, now: f64) -> bool {
        let elapsed = now - self.last_check;
        elapsed < 0.0 || elapsed >= Self::DELAYS[self.next]
    }

    fn advance_if_due(&mut self, now: f64) -> bool {
        if self.due(now) {
            self.last_check = now;
            self.next += 1;
        }
        self.next == Self::DELAYS.len()
    }
}

/// In-memory deadlines for the engine's single peer job and its authorized hosts.
#[derive(Clone, Default)]
pub(crate) struct PeerPollSchedule {
    discovery: PollAttempt,
    discovery_warmup: Option<DiscoveryWarmup>,
    hosts: BTreeMap<Ipv4Addr, PollAttempt>,
    archive_error: Option<&'static str>,
}

impl PeerPollSchedule {
    pub(crate) fn due(&self, now: f64) -> bool {
        self.discovery.due(now)
            || self.discovery_warmup.as_ref().is_some_and(|warmup| warmup.due(now))
            || self.hosts.values().any(|attempt| attempt.due(now))
    }

    pub(crate) fn begin(&mut self, now: f64, force: bool) {
        if force {
            self.discovery.failures = 0;
            self.discovery_warmup = Some(DiscoveryWarmup { last_check: now, next: 0 });
            self.hosts.clear();
        }
        self.discovery.started_at = Some(now);
    }

    pub(crate) fn unconfigured(&mut self) {
        self.discovery.finish(true);
        self.discovery_warmup = None;
        self.hosts.clear();
    }

    pub(crate) fn select(&mut self, addresses: &[Ipv4Addr], discovery_ok: bool) -> Vec<Ipv4Addr> {
        let now = self.discovery.started_at.expect("peer job started");
        self.discovery.finish(discovery_ok && !addresses.is_empty());
        if self.discovery_warmup.as_mut().is_some_and(|warmup| warmup.advance_if_due(now)) {
            self.discovery_warmup = None;
        }
        self.hosts.retain(|ip, _| addresses.binary_search(ip).is_ok());
        addresses.iter().copied().filter(|address| {
            let attempt = self.hosts.entry(*address).or_default();
            if !attempt.due(now) { return false; }
            attempt.started_at = Some(now);
            true
        }).collect()
    }

    pub(crate) fn finish(&mut self, address: Ipv4Addr, error: Option<&'static str>) {
        if let Some(attempt) = self.hosts.get_mut(&address) {
            attempt.finish(error.is_none());
            attempt.error = error;
        }
    }

    pub(crate) fn record_archive(&mut self, result: Result<(), &'static str>) {
        self.archive_error = result.err();
    }

    pub(crate) fn error(&self) -> Option<String> {
        self.archive_error.or_else(|| self.hosts.values().find_map(|attempt| attempt.error)).map(str::to_string)
    }
}

/// A peer's last good snapshot.
#[derive(Clone, Debug)]
pub struct Peer {
    pub device_id: String,
    pub name: String,
    pub platform: String,
    pub doc: Value,
    pub fetched_at: f64,
    /// When the peer produced the document (its `generated_at`), for freshest-wins merging.
    pub generated_at: f64,
    /// Logins read on that device: its live readings plus its own cached accounts, tagged with
    /// the device name.
    pub accounts: Vec<(Provider, CachedAccount)>,
    /// Current direct typed evidence, excluded from local accounts and durable activity.
    pub typed_quota_accounts: Vec<crate::typed_peer::Reading>,
    /// Tokens per UTC hour by provider, from its `activity.device_hours`.
    pub hours: BTreeMap<String, BTreeMap<String, i64>>,
    /// provider → UTC 5-minute key → model → tokens, from its `activity.device_fine`.
    pub fine: BTreeMap<String, BTreeMap<String, BTreeMap<String, i64>>>,
    pub coverage: Value,
    /// Deterministic 128-bit fingerprint of the incoming wire document before in-memory stripping.
    pub(crate) snapshot_hash: (u64, u64),
}

pub(crate) fn value_fingerprint(value: &Value) -> (u64, u64) {
    struct PairHasher(u64, u64);
    impl PairHasher {
        fn byte(&mut self, b: u8) {
            self.0 = (self.0 ^ b as u64).wrapping_mul(0x100000001b3);
            self.1 = (self.1.wrapping_add(b as u64 ^ 0x9e3779b97f4a7c15)).wrapping_mul(0xbf58476d1ce4e5b9);
        }
        fn bytes(&mut self, slice: &[u8]) {
            self.u64(slice.len() as u64);
            for &b in slice {
                self.byte(b);
            }
        }
        fn u64(&mut self, v: u64) {
            for b in v.to_le_bytes() {
                self.byte(b);
            }
        }
        fn walk(&mut self, value: &Value) {
            match value {
                Value::Null => self.byte(0),
                Value::Bool(false) => self.byte(1),
                Value::Bool(true) => self.byte(2),
                Value::Number(n) => {
                    self.byte(3);
                    if let Some(i) = n.as_i64() {
                        self.byte(1);
                        self.u64(i as u64);
                    } else if let Some(u) = n.as_u64() {
                        self.byte(2);
                        self.u64(u);
                    } else if let Some(f) = n.as_f64() {
                        self.byte(3);
                        self.u64(f.to_bits());
                    }
                }
                Value::String(s) => {
                    self.byte(4);
                    self.bytes(s.as_bytes());
                }
                Value::Array(items) => {
                    self.byte(5);
                    self.u64(items.len() as u64);
                    for item in items {
                        self.walk(item);
                    }
                }
                Value::Object(map) => {
                    self.byte(6);
                    self.u64(map.len() as u64);
                    for (k, v) in map {
                        self.bytes(k.as_bytes());
                        self.walk(v);
                    }
                }
            }
        }
    }
    let mut h = PairHasher(0xcbf29ce484222325, 0x84222325cbf29ce4);
    h.walk(value);
    (h.0, h.1)
}

fn peer_count(value: &Value) -> Option<i64> {
    value.as_i64().filter(|count| (0..=1_000_000_000_000_000).contains(count))
}

fn valid_activity_tree(value: &Value, depth: usize, leaf: &dyn Fn(&Value) -> bool) -> bool {
    if depth == 0 { return leaf(value); }
    value.as_object().map(|entries| entries.values().all(|child| valid_activity_tree(child, depth - 1, leaf))).unwrap_or(false)
}

const DAY_COUNT_LIMIT: i64 = 9_000_000_000_000_000;

#[derive(Clone, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
struct DayCounts {
    input: i64, output: i64, cache_read: i64, cache_write: i64, requests: i64, cents: f64,
}
impl DayCounts {
    fn subtract(&mut self, owned: &Self) -> bool {
        for (raw, value) in [(&mut self.input, owned.input), (&mut self.output, owned.output),
            (&mut self.cache_read, owned.cache_read), (&mut self.cache_write, owned.cache_write),
            (&mut self.requests, owned.requests)] {
            if *raw < value { return false; }
            *raw -= value;
        }
        if self.cents + 1e-8 < owned.cents { return false; }
        self.cents -= owned.cents;
        true
    }
}
#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase")]
struct DayContext { time_zone: String, reconstruction: bool }
#[derive(serde::Deserialize)]
struct DayBucket {
    context: DayContext, label: String, start: f64, end: f64,
    models: BTreeMap<String, DayCounts>, projects: BTreeMap<String, i64>,
}
type DayModels = BTreeMap<String, BTreeMap<String, DayCounts>>;
type DayProjects = BTreeMap<String, BTreeMap<String, i64>>;
#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase")]
struct DayHistory {
    day_schema: i64, days: DayModels, projects: DayProjects,
    daily_totals_only: BTreeMap<String, i64>, day_buckets: BTreeMap<String, DayBucket>,
    #[serde(default)] overlapping_day_buckets: BTreeMap<String, DayBucket>,
    #[serde(default)] overlapping_legacy_days: DayModels,
    #[serde(default)] overlapping_legacy_projects: DayProjects,
    #[serde(default)] overlapping_legacy_totals: BTreeMap<String, i64>,
    #[serde(default)] prior_publisher_days: DayModels,
    #[serde(default)] prior_publisher_projects: DayProjects,
    #[serde(default)] prior_publisher_totals: BTreeMap<String, i64>,
    #[serde(default)] legacy_day_labels: Vec<String>,
}
fn bounded_day_sum(values: impl Iterator<Item = i64>) -> bool {
    let mut sum = 0;
    for value in values {
        if value < 0 || value > DAY_COUNT_LIMIT - sum { return false; }
        sum += value;
    }
    true
}
fn valid_day_models<'a>(models: impl Iterator<Item = &'a BTreeMap<String, DayCounts>>) -> bool {
    let mut tokens = 0;
    let mut requests = 0;
    let mut cents = 0.0;
    for model in models { for count in model.values() {
        for field in [count.input, count.output, count.cache_read, count.cache_write] {
            if field < 0 || field > DAY_COUNT_LIMIT - tokens { return false; }
            tokens += field;
        }
        if count.requests < 0 || count.requests > DAY_COUNT_LIMIT - requests
            || !count.cents.is_finite() || count.cents < 0.0 { return false; }
        requests += count.requests; cents += count.cents;
        if !cents.is_finite() { return false; }
    } }
    true
}
fn valid_day_buckets(buckets: &BTreeMap<String, DayBucket>) -> bool {
    if !valid_day_models(buckets.values().map(|b| &b.models))
        || !bounded_day_sum(buckets.values().flat_map(|b| b.projects.values().copied())) { return false; }
    buckets.iter().all(|(id, b)| {
        let basis = if b.context.reconstruction { "reconstructed" } else { "recorded" };
        let prefix = format!("gregorian/{}/{}/{}/", b.context.time_zone, basis, b.label);
        let label = chrono::NaiveDate::parse_from_str(&b.label, "%Y-%m-%d")
            .ok().filter(|d| d.format("%Y-%m-%d").to_string() == b.label);
        !b.context.time_zone.is_empty() && label.is_some() && b.label.len() == 10 && !b.label.starts_with("0000")
            && b.start.is_finite() && b.end.is_finite() && b.start < b.end
            && (-62_135_596_800.0..253_402_300_800.0).contains(&b.start)
            && b.end <= 253_402_300_800.0 && b.end - b.start <= 172_800.0
            && id.strip_prefix(prefix.as_str()).and_then(|n| n.parse::<f64>().ok()) == Some(b.start)
    })
}
impl DayHistory {
    fn valid(&self) -> bool {
        if self.day_schema != 1 || !valid_day_buckets(&self.day_buckets)
            || !valid_day_buckets(&self.overlapping_day_buckets) { return false; }
        for models in [&self.days, &self.overlapping_legacy_days, &self.prior_publisher_days] {
            if !valid_day_models(models.values()) { return false; }
        }
        for projects in [&self.projects, &self.overlapping_legacy_projects, &self.prior_publisher_projects] {
            if !bounded_day_sum(projects.values().flat_map(|v| v.values().copied())) { return false; }
        }
        for totals in [&self.daily_totals_only, &self.overlapping_legacy_totals, &self.prior_publisher_totals] {
            if !bounded_day_sum(totals.values().copied()) { return false; }
        }
        // Labels are intentionally opaque, including malformed and non-Gregorian
        // legacy text. Reading the list verifies its type without dating it.
        let _ = &self.legacy_day_labels;
        let mut models = self.days.clone();
        let mut projects = self.projects.clone();
        for bucket in self.day_buckets.values() {
            for (name, owned) in &bucket.models {
                let Some(raw) = models.get_mut(&bucket.label).and_then(|v| v.get_mut(name)) else { return false; };
                if !raw.subtract(owned) { return false; }
            }
            for (name, owned) in &bucket.projects {
                let Some(raw) = projects.get_mut(&bucket.label).and_then(|v| v.get_mut(name)) else { return false; };
                if *raw < *owned { return false; }
                *raw -= *owned;
            }
        }
        true
    }
}
fn valid_day_history(value: &Value) -> bool {
    if value.get("accountingDetailUnavailable").is_some_and(|v| !v.is_null() && !v.is_boolean()) { return false; }
    if value.get("tokenAccountingBasis").and_then(Value::as_str) == Some("codex-accounting-unknown")
        && value.get("accountingDetailUnavailable").and_then(Value::as_bool) != Some(true) { return false; }
    if value.get("tokenAccountingBasis").and_then(Value::as_str) == Some("codex-accounting-unknown")
        && ["days","projects","dayBuckets","dailyTotalsOnly"].iter().any(|key| !value.get(*key).and_then(Value::as_object).is_some_and(|rows| rows.is_empty())) {
        return false;
    }
    if let Some(basis) = value.get("tokenAccountingBasis").filter(|v| !v.is_null()) {
        if !basis.as_str().is_some_and(|v| ["codex-input-disjoint-v1", "codex-accounting-unknown"].contains(&v)) { return false; }
    }
    if let Some(raw) = value.get("accountingRawEvidence").filter(|v| !v.is_null()) {
        let Some(rows) = raw.as_array() else { return false };
        if rows.len() > 1 || rows.iter().any(|row| row.get("accountingRawEvidence").is_some_and(|v| !v.is_null()) || !valid_day_history(row)) { return false; }
    }
    serde_json::from_value::<DayHistory>(value.clone()).map(|history| history.valid()).unwrap_or(false)
}

/// Canonical peer counts are never normalized here: only the producing scanner knows its
/// raw cache basis. Unmarked write-bearing snapshots become separately inspectable evidence.
fn protect_codex_accounting(doc: &mut Value) {
    let Some(activity) = doc.get_mut("activity").and_then(Value::as_object_mut) else { return };
    let history = activity.get("device_day_history").and_then(|v| v.get("codex")).cloned();
    let marked = history.as_ref().and_then(|v| v.get("tokenAccountingBasis")).and_then(Value::as_str).is_some();
    fn writes(value: &Value) -> bool {
        match value {
            Value::Object(map) => map.iter().any(|(key, value)| {
                ((key == "cacheWrite" || key == "cache_write") && value.as_i64().unwrap_or(0) > 0) || writes(value)
            }),
            Value::Array(rows) => rows.iter().any(writes), _ => false,
        }
    }
    let legacy: BTreeMap<String, Value> = activity.get("device").and_then(Value::as_object).into_iter().flatten()
        .filter_map(|(day, providers)| providers.get("codex").map(|v| (day.clone(), v.clone()))).collect();
    if !marked && (history.as_ref().is_some_and(writes) || legacy.values().any(writes)) {
        let mut raw = history.unwrap_or_else(|| {
            let days = legacy.iter().map(|(day, models)| {
                let models = models.as_object().into_iter().flatten().map(|(name, counts)| (name.clone(), json!({
                    "input":counts["input"],"output":counts["output"],"cacheRead":counts["cache_read"],
                    "cacheWrite":counts["cache_write"],"requests":counts["requests"],"cents":counts.get("cents").cloned().unwrap_or(json!(0))
                }))).collect::<serde_json::Map<_,_>>(); (day.clone(), Value::Object(models))
            }).collect::<serde_json::Map<_,_>>();
            json!({"daySchema":1,"days":days,"projects":{},"dailyTotalsOnly":{},"dayBuckets":{}})
        });
        for (wire, key) in [("device_hours","hours"),("device_fine","fine"),("device_projects","projects")] {
            let values = activity.get(wire).and_then(Value::as_object).into_iter().flatten()
                .filter_map(|(time, providers)| providers.get("codex").map(|v| (time.clone(),v.clone()))).collect::<serde_json::Map<_,_>>();
            if !values.is_empty() { raw[key] = Value::Object(values); }
        }
        raw.as_object_mut().unwrap().remove("accountingRawEvidence");
        if !activity.get("device_day_history").is_some_and(Value::is_object) { activity.insert("device_day_history".into(),json!({})); }
        activity.get_mut("device_day_history").unwrap()["codex"] = json!({
            "daySchema":1,"days":{},"projects":{},"dailyTotalsOnly":{},"dayBuckets":{},
            "tokenAccountingBasis":"codex-accounting-unknown","accountingDetailUnavailable":true,"accountingRawEvidence":[raw]
        });
        activity.insert("day_history_version".into(),json!(1));
    }
    let unavailable = activity.get("device_day_history").and_then(|v| v.get("codex"))
        .is_some_and(|v| v.get("accountingDetailUnavailable").and_then(Value::as_bool) == Some(true));
    if unavailable {
        // Never restore legacy rows that the authoritative projection withheld.
        for key in ["device","device_projects","device_hours","device_fine","device_hour_models","device_hour_projects","device_fine_projects"] {
            if let Some(buckets) = activity.get_mut(key).and_then(Value::as_object_mut) {
                for providers in buckets.values_mut().filter_map(Value::as_object_mut) { providers.remove("codex"); }
            }
        }
        for key in ["device_coverage","device_day_coverage"] {
            if !activity.get(key).is_some_and(Value::is_object) { activity.insert(key.into(),json!({})); }
            activity.get_mut(key).unwrap()["codex"] = json!({"status":"partial","reason":"Codex derived detail has unknown accounting; original observations retained separately"});
        }
    }
}

fn valid_activity(value: Option<&Value>) -> bool {
    let Some(value) = value else { return true };
    let Some(activity) = value.as_object() else { return false };
    if let Some(version) = activity.get("day_history_version") {
        if version.as_i64() != Some(1) || !activity.get("device_day_history").is_some_and(Value::is_object) { return false; }
        for key in ["device_day_history", "account_day_history"] {
            if let Some(histories) = activity.get(key) {
                let Some(providers) = histories.as_object() else { return false };
                if !providers.values().all(valid_day_history) { return false; }
            }
        }
    } else if activity.contains_key("device_day_history") || activity.contains_key("account_day_history") { return false; }
    let counts = |value: &Value| {
        let Some(fields) = value.as_object() else { return false };
        ["input", "output", "cache_read", "cache_write", "requests"].iter()
            .all(|key| fields.get(*key).map(|count| peer_count(count).is_some()).unwrap_or(true))
            && fields.get("cents").map(|count| count.as_f64().map(|number| number.is_finite() && number >= 0.0).unwrap_or(false)).unwrap_or(true)
    };
    for (key, depth) in [("device_hours", 2), ("device_fine", 3), ("device_projects", 3)] {
        if let Some(tree) = activity.get(key) {
            if !valid_activity_tree(tree, depth, &|count| peer_count(count).is_some()) { return false; }
        }
    }
    activity.get("device").map(|tree| valid_activity_tree(tree, 3, &counts)).unwrap_or(true)
}

impl Peer {
    /// Replace each provided provider/time bucket, preserving buckets omitted by a rolling
    /// snapshot. Snapshot freshness also protects lower/empty corrections from older polls.
    pub fn retaining_history(mut self, previous: &Peer) -> Peer {
        if self.device_id != previous.device_id { return self; }
        // Old cached documents remain readable, but an impossible future timestamp must
        // not prevent a later valid live observation from correcting retained buckets.
        if previous.generated_at <= previous.fetched_at.min(self.fetched_at) + 1.0 && self.generated_at < previous.generated_at {
            return previous.clone();
        }
        if self.generated_at == previous.generated_at
            && self.snapshot_hash != (0, 0)
            && self.snapshot_hash == previous.snapshot_hash
        {
            let mut unchanged = previous.clone();
            unchanged.fetched_at = self.fetched_at;
            return unchanged;
        }
        let incoming_hash = self.snapshot_hash;
        for key in ["device", "device_projects"] {
            let older = previous.doc.get("activity").and_then(|a| a.get(key));
            let incoming = self.doc.get("activity").and_then(|a| a.get(key));
            let mut retained = older.and_then(Value::as_object).cloned().unwrap_or_default();
            for (time, providers) in incoming.and_then(Value::as_object).into_iter().flatten() {
                let bucket = retained.entry(time.clone()).or_insert_with(|| json!({}));
                if let Some(target) = bucket.as_object_mut() {
                    for (provider, value) in providers.as_object().into_iter().flatten() {
                        target.insert(provider.clone(), value.clone());
                    }
                }
            }
            if !retained.is_empty() || incoming.is_some() {
                if !self.doc.get("activity").is_some_and(Value::is_object) { self.doc["activity"] = json!({}); }
                self.doc["activity"][key] = Value::Object(retained);
            }
        }
        if previous.doc.pointer("/activity/hour_keys_inferred").and_then(Value::as_bool) == Some(true) {
            if !self.doc.get("activity").is_some_and(Value::is_object) { self.doc["activity"] = json!({}); }
            self.doc["activity"]["hour_keys_inferred"] = json!(true);
        }
        // Day history v1 is a full retained set per provider, with explicit basis.
        // Preserve omitted providers and retain it verbatim across older publishers.
        for key in ["device_day_history", "account_day_history"] {
            let mut retained = previous.doc.get("activity").and_then(|a| a.get(key))
                .and_then(Value::as_object).cloned().unwrap_or_default();
            if let Some(incoming) = self.doc.get("activity").and_then(|a| a.get(key)).and_then(Value::as_object) {
                retained.extend(incoming.iter().map(|(k, v)| (k.clone(), v.clone())));
            }
            if !retained.is_empty() {
                if !self.doc.get("activity").is_some_and(Value::is_object) { self.doc["activity"] = json!({}); }
                self.doc["activity"][key] = Value::Object(retained);
                self.doc["activity"]["day_history_version"] = json!(1);
            }
        }
        // Original time evidence is rolling even when the primary civil-day set is authoritative.
        // Preserve omitted raw buckets without ever restoring withheld primary dimensions.
        let old_raw = previous.doc.pointer("/activity/device_day_history/codex/accountingRawEvidence/0");
        if let Some(history) = self.doc.pointer_mut("/activity/device_day_history/codex") {
            if history.get("accountingDetailUnavailable").and_then(Value::as_bool) == Some(true) {
                if let Some(old_raw) = old_raw {
                    if history.get("accountingRawEvidence").and_then(Value::as_array).map_or(true, |rows| rows.is_empty()) {
                        history["accountingRawEvidence"] = json!([{"daySchema":1,"days":{},"projects":{},"dailyTotalsOnly":{},"dayBuckets":{}}]);
                    }
                    let current = &mut history["accountingRawEvidence"][0];
                    for field in ["hours","fine","hourModels","hourProjects","fineProjects"] {
                        let mut retained = old_raw.get(field).and_then(Value::as_object).cloned().unwrap_or_default();
                        if let Some(incoming) = current.get(field).and_then(Value::as_object) { retained.extend(incoming.clone()); }
                        if !retained.is_empty() { current[field] = Value::Object(retained); }
                    }
                }
            }
        }
        let mut merged_hours = previous.hours.clone();
        for (provider, buckets) in self.hours {
            let target = merged_hours.entry(provider).or_default();
            for (time, count) in buckets {
                target.insert(time, count);
            }
        }
        let mut merged_fine = previous.fine.clone();
        for (provider, keys) in self.fine {
            let target = merged_fine.entry(provider).or_default();
            for (key, models) in keys {
                target.insert(key, models);
            }
        }
        // Incoming coverage/current provider metadata remain authoritative. Retained rows
        // are observations, not proof that an omitted interval was completely scanned.
        let Some(mut peer) = Peer::from_doc(self.doc, self.fetched_at) else {
            return previous.clone();
        };
        if peer.doc.pointer("/activity/device_day_history/codex/accountingDetailUnavailable")
            .and_then(Value::as_bool) == Some(true)
        {
            merged_hours.remove("codex");
            merged_fine.remove("codex");
        }
        peer.hours = merged_hours;
        peer.fine = merged_fine;
        peer.snapshot_hash = incoming_hash;
        peer
    }

    pub fn stale(&self, now: f64) -> bool {
        now - self.fetched_at.min(self.generated_at) > STALE_AFTER
    }

    /// Reads a peer snapshot (docs/SNAPSHOT.md).
    pub fn from_doc(mut doc: Value, fetched_at: f64) -> Option<Peer> {
        if doc.get("schema").and_then(Value::as_str) != Some(crate::snapshot::SCHEMA) {
            return None;
        }
        let snapshot_hash = value_fingerprint(&doc);
        if !valid_activity(doc.get("activity")) { return None; }
        protect_codex_accounting(&mut doc);
        if !valid_activity(doc.get("activity")) { return None; }
        crate::snapshot::mark_failed_codex_credits(&mut doc);
        let device = doc.get("device")?;
        let id = device.get("id")?.as_str()?.to_string();
        let name = device.get("name").and_then(Value::as_str).unwrap_or("device").to_string();
        let platform = device.get("platform").and_then(Value::as_str).unwrap_or("").to_string();
        let mut accounts = Vec::new();
        let account = |provider: Provider, email: &str, value: &Value, updated: f64, source_unavailable: bool| -> (Provider, CachedAccount) {
            let (windows, announced_reset_at, quota_unconfirmed, quota_unconfirmed_at) = crate::snapshot::quota_windows_from_json(value, Some(updated), fetched_at);
            (provider, CachedAccount {
                email: email.to_string(),
                plan: value.get("plan").and_then(Value::as_str).map(str::to_string),
                account_type: peer_account_type(value, provider),
                workspace: value.get("workspace").and_then(Value::as_str).map(str::to_string),
                entries: windows.into_iter().map(|(entry, _)| entry).collect(),
                available_reset_count: value.get("available_resets").and_then(Value::as_i64),
                codex_credits: (provider == Provider::Codex).then(|| value.get("codex_credits"))
                    .flatten().and_then(crate::model::CodexCredits::from_json),
                updated_at: updated,
                source_unavailable,
                quota_source: value.get("quota_source").and_then(Value::as_str).map(str::to_string),
                announced_reset_at, quota_unconfirmed, quota_unconfirmed_at,
                token_usage: (provider == Provider::Codex).then(|| value.get("history"))
                    .flatten().filter(|v| !v.is_null()).map(|history| {
                        let daily = history.get("daily").and_then(Value::as_object).into_iter().flatten()
                            .filter_map(|(day, tokens)| tokens.as_i64().filter(|n| *n >= 0).map(|n| (day.clone(), n)))
                            .collect();
                        crate::activity::CodexTokenUsage {
                            daily, lifetime_tokens: history.get("lifetime_tokens").and_then(Value::as_i64),
                            ..Default::default()
                        }
                    }),
                device: Some(name.clone()),
                account_uuid: value.get("account_uuid").and_then(Value::as_str).map(str::to_string),
                organization_uuid: peer_organization_uuid(value, provider),
            })
        };
        for entry in doc.get("providers").and_then(Value::as_array).into_iter().flatten() {
            let Some(provider) = entry.get("provider").and_then(Value::as_str).and_then(Provider::from_id) else { continue };
            if provider != Provider::Codex && provider != Provider::Claude {
                continue;
            }
            // A reading that device itself received from another device is not its own.
            if entry.get("source_device").map(|d| !d.is_null()).unwrap_or(false) {
                continue;
            }
            let (Some(email), Some(updated)) = (entry.get("account").and_then(Value::as_str), entry.get("observed_at").and_then(parse_timestamp).or_else(|| entry.get("updated_at").and_then(parse_timestamp))) else { continue };
            let item = account(provider, email, entry, updated, peer_read_unavailable(entry));
            if !item.1.entries.is_empty() || item.1.codex_credits.is_some() {
                accounts.push(item);
            }
        }
        for (key, provider) in [("codex_accounts", Provider::Codex), ("claude_accounts", Provider::Claude)] {
            for cached in doc.get(key).and_then(Value::as_array).into_iter().flatten() {
                // Only that device's own readings; accounts it learned from others are skipped.
                if cached.get("device").map(|d| !d.is_null()).unwrap_or(false) {
                    continue;
                }
                let (Some(email), Some(updated)) = (cached.get("email").and_then(Value::as_str), cached.get("observed_at").and_then(parse_timestamp).or_else(|| cached.get("updated_at").and_then(parse_timestamp))) else { continue };
                // An explicit flag was computed before timestamp serialization lost precision.
                let unavailable = cached.get("source_unavailable").and_then(Value::as_bool).unwrap_or_else(|| {
                    doc.get("providers").and_then(Value::as_array).into_iter().flatten().any(|live| {
                        live.get("provider").and_then(Value::as_str) == Some(provider.id())
                            && !live.get("source_device").is_some_and(|d| !d.is_null())
                            && peer_read_unavailable(live)
                            && live.get("updated_at").and_then(parse_timestamp) == Some(updated)
                            && peer_account_id(live, "account") == peer_account_id(cached, "email")
                    })
                });
                let item = account(provider, email, cached, updated, unavailable);
                if !item.1.entries.is_empty() || item.1.token_usage.is_some() || item.1.codex_credits.is_some() {
                    accounts.push(item);
                }
            }
        }
        let mut hours: BTreeMap<String, BTreeMap<String, i64>> = BTreeMap::new();
        for (hour, providers) in doc.get("activity").and_then(|a| a.get("device_hours")).and_then(Value::as_object).into_iter().flatten() {
            let utc = if hour.ends_with('Z') { Some(hour.clone()) } else {
                crate::util::local_hour_secs(hour).map(crate::util::utc_hour_key)
            };
            let Some(utc) = utc else { continue };
            for (provider, tokens) in providers.as_object().into_iter().flatten() {
                if !matches!(provider.as_str(), "claude" | "codex") { continue; }
                if let Some(tokens) = peer_count(tokens) {
                    let total = hours.entry(provider.clone()).or_default().entry(utc.clone()).or_insert(0);
                    *total = total.saturating_add(tokens);
                }
            }
        }
        // Retain the fact that UTC placement was inferred, even after normalizing the
        // cached chart keys. The quota estimate requires original UTC hour evidence.
        if doc.get("activity").and_then(|a| a.get("device_hours")).and_then(Value::as_object)
            .is_some_and(|hours| hours.keys().any(|hour| crate::util::utc_hour_secs(hour).is_none()))
        {
            doc["activity"]["hour_keys_inferred"] = json!(true);
        }
        let mut fine: BTreeMap<String, BTreeMap<String, BTreeMap<String, i64>>> = BTreeMap::new();
        for (key, providers) in doc.get("activity").and_then(|a| a.get("device_fine")).and_then(Value::as_object).into_iter().flatten() {
            if !key.ends_with('Z') { continue; }
            for (provider, models) in providers.as_object().into_iter().flatten() {
                if !matches!(provider.as_str(), "claude" | "codex") { continue; }
                fine.entry(provider.clone()).or_default().entry(key.clone()).or_default();
                for (model, tokens) in models.as_object().into_iter().flatten() {
                    if let Some(tokens) = peer_count(tokens) {
                        let total = fine.entry(provider.clone()).or_default().entry(key.clone()).or_default().entry(model.clone()).or_insert(0);
                        *total = total.saturating_add(tokens);
                    }
                }
            }
        }
        // Strip duplicate trees already parsed into typed `hours`/`fine` maps and unused routing payload.
        if let Some(activity) = doc.get_mut("activity").and_then(Value::as_object_mut) {
            activity.remove("device_hours");
            activity.remove("device_fine");
        }
        if let Some(root) = doc.as_object_mut() {
            root.remove("routing");
        }
        // This Windows reader has no civil-context projection yet. Preserve the
        // new retained set, and expose absolute UTC history without guessing how
        // a remote coarse day maps into the receiver's timezone.
        let mut coverage = doc.get("activity").and_then(|a| a.get("device_coverage")).cloned().unwrap_or(json!({}));
        for provider in ["claude", "codex"] {
            if !coverage.get(provider).is_some_and(Value::is_object) { coverage[provider] = json!({}); }
            coverage[provider]["daily"] = Value::Null;
            coverage[provider]["daily_intervals"] = json!([]);
            if !coverage[provider]["reason"].as_str().is_some_and(|reason| !reason.trim().is_empty()) {
                coverage[provider]["reason"] = json!("Remote civil-day history is retained with its source basis; use UTC detail or inspect the source device");
            }
        }
        let typed_quota_accounts = crate::typed_peer::from_document(&doc, fetched_at);
        Some(Peer {
            coverage,
            fine,
            device_id: id,
            platform,
            generated_at: doc.get("generated_at").and_then(parse_timestamp).unwrap_or(fetched_at),
            name,
            doc,
            fetched_at,
            accounts, typed_quota_accounts,
            hours,
            snapshot_hash,
        })
    }
}

/// Keep only activity metadata; restoring this document cannot revive a quota or account reading.
fn history_doc(peer: &Peer) -> Value {
    let mut activity = peer.doc["activity"].clone();
    if !peer.hours.is_empty() {
        let mut raw = serde_json::Map::new();
        for (provider, buckets) in &peer.hours {
            for (time, count) in buckets {
                raw.entry(time.clone()).or_insert_with(|| json!({}))[provider] = json!(count);
            }
        }
        if !activity.is_object() { activity = json!({}); }
        activity["device_hours"] = Value::Object(raw);
    }
    if !peer.fine.is_empty() {
        let mut raw = serde_json::Map::new();
        for (provider, keys) in &peer.fine {
            for (key, models) in keys {
                raw.entry(key.clone()).or_insert_with(|| json!({}))[provider] = json!(models);
            }
        }
        if !activity.is_object() { activity = json!({}); }
        activity["device_fine"] = Value::Object(raw);
    }
    json!({"schema": crate::snapshot::SCHEMA, "device": peer.doc["device"],
        "generated_at": peer.doc["generated_at"], "activity": activity})
}

pub fn save_history<'a>(peers: impl Iterator<Item = &'a Peer>) -> Result<(), &'static str> {
    if HISTORY_WRITE_BLOCKED.load(Ordering::Relaxed) {
        return Err("Retained device history is unreadable or unsupported; original files are preserved");
    }
    let documents: Vec<Value> = peers.map(|peer| json!({"fetched_at": peer.fetched_at, "document": history_doc(peer)})).collect();
    let data = serde_json::to_vec(&documents).map_err(|_| "Device history could not be encoded")?;
    if data.len() > 64 * 1024 * 1024 { return Err("Device history exceeds the 64 MiB cache limit; prior history is preserved"); }
    atomic_write(&app_data_dir().join("peer-activity.day-v1.json"), &data)
        .map_err(|_| "Device history could not be saved; prior history is preserved")
}

pub fn load_history() -> BTreeMap<String, std::sync::Arc<Peer>> {
    let mut peers = Vec::new();
    for name in ["peer-activity.json", "peer-activity.day-v1.json"] {
        let path = app_data_dir().join(name);
        if !path.exists() { continue; }
        let entries = std::fs::metadata(&path).ok().filter(|metadata| metadata.len() <= 64 * 1024 * 1024)
            .and_then(|_| std::fs::read(&path).ok()).and_then(|data| serde_json::from_slice::<Vec<Value>>(&data).ok());
        let Some(entries) = entries else { HISTORY_WRITE_BLOCKED.store(true, Ordering::Relaxed); continue; };
        for entry in entries {
            if let Some(peer) = Peer::from_doc(entry["document"].clone(), entry["fetched_at"].as_f64().unwrap_or(0.0)) {
                peers.push(peer);
            } else { HISTORY_WRITE_BLOCKED.store(true, Ordering::Relaxed); }
        }
    }
    peers.sort_by(|a, b| a.generated_at.total_cmp(&b.generated_at));
    let mut result: BTreeMap<String, std::sync::Arc<Peer>> = BTreeMap::new();
    for peer in peers {
        let retained = result.get(&peer.device_id).map(|old| peer.clone().retaining_history(old)).unwrap_or(peer);
        result.insert(retained.device_id.clone(), std::sync::Arc::new(retained));
    }
    result
}

pub enum PeerResult {
    Ok(Peer),
    /// Reachable but refused (401) or not an AI Meter.
    Refused,
    Unreachable,
}

pub fn fetch_peer(address: Ipv4Addr, token: &str, own_device: &str) -> PeerResult {
    let url = format!("http://{address}:{PORT}/v1/snapshot");
    let Ok(response) = http::peer_get(&url, token, 32 << 20) else { return PeerResult::Unreachable };
    if response.status != 200 {
        return PeerResult::Refused;
    }
    let Ok(doc) = serde_json::from_slice::<Value>(&response.body) else { return PeerResult::Refused };
    received_peer(doc, now_secs(), own_device)
}

/// Peer clocks drift. A snapshot dated up to this far past its receipt is accepted; anything later is
/// refused as dated in the future. Matches `PeerClock.skewTolerance` on Mac and iPhone.
pub const PEER_CLOCK_SKEW: f64 = 300.0;

fn received_peer(doc: Value, received_at: f64, own_device: &str) -> PeerResult {
    let Some(generated) = doc.get("generated_at").and_then(parse_timestamp) else { return PeerResult::Refused };
    if !generated.is_finite() || generated > received_at + PEER_CLOCK_SKEW { return PeerResult::Refused; }
    match Peer::from_doc(doc, received_at) {
        Some(peer) if peer.device_id != own_device => PeerResult::Ok(peer),
        _ => PeerResult::Refused,
    }
}

/// Polls every address in parallel (5 s timeout each).
pub fn poll(addresses: &[Ipv4Addr], token: &str, own_device: &str) -> Vec<(Ipv4Addr, PeerResult)> {
    let mut peers = Vec::new();
    std::thread::scope(|scope| {
        let handles: Vec<_> = addresses.iter().map(|address| (*address, scope.spawn(move || fetch_peer(*address, token, own_device)))).collect();
        for (address, handle) in handles {
            peers.push((address, handle.join().unwrap_or(PeerResult::Unreachable)));
        }
    });
    peers
}

/// Byte-wise comparison whose time does not depend on where the inputs differ.
pub fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    let mut difference = a.len() ^ b.len();
    for i in 0..a.len().max(b.len()) {
        let x = a.get(i).copied().unwrap_or(0);
        let y = b.get(i).copied().unwrap_or(0);
        difference |= (x ^ y) as usize;
    }
    difference == 0
}

pub fn authorized(header: Option<&str>, token: &str) -> bool {
    match header.and_then(|h| h.strip_prefix("Bearer ")) {
        Some(given) => constant_time_eq(given.trim().as_bytes(), token.as_bytes()),
        None => false,
    }
}

pub enum Route {
    Snapshot,
    Health,
    Unauthorized,
    NotFound,
    MethodNotAllowed,
}

pub fn route(method: &str, url: &str, authorization: Option<&str>, token: &str) -> Route {
    let path = url.split('?').next().unwrap_or("");
    let known = path == "/v1/snapshot" || path == "/v1/health";
    if !known {
        return Route::NotFound;
    }
    if method != "GET" {
        return Route::MethodNotAllowed;
    }
    if !authorized(authorization, token) {
        return Route::Unauthorized;
    }
    if path == "/v1/snapshot" {
        Route::Snapshot
    } else {
        Route::Health
    }
}

/// Address discovery can stall or fail while the Tailscale service is busy. It must not
/// block HTTP handling or turn an inconclusive probe into a listener shutdown.
struct AddressRefresh {
    probe: Arc<dyn Fn() -> Option<Ipv4Addr> + Send + Sync>,
    pending: Option<Receiver<Option<Ipv4Addr>>>,
    next_check: Instant,
    interval: Duration,
}

#[cfg(test)]
mod listener_tests {
    use super::*;
    use std::io::{Read, Write};
    use std::net::{SocketAddr, TcpStream};
    use std::sync::Mutex;

    fn completed_probe(result: Option<Ipv4Addr>) -> AddressRefresh {
        let mut refresh = AddressRefresh::new(Arc::new(|| None), Duration::from_secs(120));
        let (send, receive) = mpsc::channel();
        send.send(result).unwrap();
        refresh.pending = Some(receive);
        refresh
    }

    #[test]
    fn address_refresh_requires_a_confirmed_different_tailnet_address() {
        let current = Ipv4Addr::new(100, 64, 0, 1);
        for inconclusive in [None, Some(current), Some(Ipv4Addr::LOCALHOST)] {
            assert_eq!(completed_probe(inconclusive).changed_address(current, Instant::now()), None);
        }
        assert_eq!(completed_probe(Some(Ipv4Addr::new(100, 64, 0, 2)))
            .changed_address(current, Instant::now()), Some(Ipv4Addr::new(100, 64, 0, 2)));
        let mut refresh = completed_probe(None);
        drop(refresh.pending.take());
        let (send, receive) = mpsc::channel();
        drop(send);
        refresh.pending = Some(receive);
        assert_eq!(refresh.changed_address(current, Instant::now()), None, "worker failure is not a disconnect");
    }

    fn request(address: SocketAddr) -> std::io::Result<String> {
        let mut stream = TcpStream::connect_timeout(&address, Duration::from_secs(3))?;
        stream.set_read_timeout(Some(Duration::from_secs(3)))?;
        stream.write_all(b"GET /test HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")?;
        let mut response = String::new();
        stream.read_to_string(&mut response)?;
        Ok(response)
    }

    #[test]
    fn listeners_survive_a_completed_failed_probe_and_return_confirmed_rebind() {
        use std::sync::atomic::AtomicUsize;
        let server = tiny_http::Server::http((Ipv4Addr::LOCALHOST, 0)).unwrap();
        let loopback = tiny_http::Server::http((Ipv4Addr::LOCALHOST, 0)).unwrap();
        let addresses = [server.server_addr().to_ip().unwrap(), loopback.server_addr().to_ip().unwrap()];
        let requests = AtomicUsize::new(0);
        let deadline = Instant::now() + Duration::from_secs(8);
        std::thread::scope(|scope| {
            let worker = scope.spawn(|| serve_listeners(server, loopback, Ipv4Addr::new(100, 64, 0, 1),
                &|request| {
                    request.respond(tiny_http::Response::empty(204)).unwrap();
                    requests.fetch_add(1, Ordering::SeqCst);
                },
                &|| requests.load(Ordering::SeqCst) < 2 && Instant::now() < deadline, completed_probe(None)));
            let responses = addresses.map(request);
            assert_eq!(worker.join().unwrap().unwrap(), ServeExit::Disabled);
            for response in responses { assert!(response.unwrap().starts_with("HTTP/1.1 204")); }
        });
        let replacement = Ipv4Addr::new(100, 64, 0, 2);
        let result = serve_listeners(
            tiny_http::Server::http((Ipv4Addr::LOCALHOST, 0)).unwrap(),
            tiny_http::Server::http((Ipv4Addr::LOCALHOST, 0)).unwrap(),
            Ipv4Addr::new(100, 64, 0, 1), &|_| panic!("rebind precedes another request"),
            &|| true, completed_probe(Some(replacement))).unwrap();
        assert_eq!(result, ServeExit::AddressChanged(replacement), "carry the verified address into the next bind");
    }

    #[test]
    fn both_listeners_serve_while_address_discovery_is_blocked() {
        let server = tiny_http::Server::http((Ipv4Addr::LOCALHOST, 0)).unwrap();
        let loopback = tiny_http::Server::http((Ipv4Addr::LOCALHOST, 0)).unwrap();
        let addresses = [server.server_addr().to_ip().unwrap(), loopback.server_addr().to_ip().unwrap()];
        let (entered_send, entered) = mpsc::channel();
        let (release, released) = mpsc::channel();
        let released = Mutex::new(released);
        let probe = Arc::new(move || {
            entered_send.send(()).unwrap();
            let _ = released.lock().unwrap().recv_timeout(Duration::from_secs(10));
            None
        });
        let mut refresh = AddressRefresh::new(probe, Duration::from_secs(120));
        refresh.next_check = Instant::now();
        let running = Arc::new(AtomicBool::new(true));
        struct Stop(Arc<AtomicBool>, mpsc::Sender<()>);
        impl Drop for Stop {
            fn drop(&mut self) { self.0.store(false, Ordering::SeqCst); let _ = self.1.send(()); }
        }
        std::thread::scope(|scope| {
            let worker = scope.spawn(|| serve_listeners(server, loopback, Ipv4Addr::new(100, 64, 0, 1),
                &|request| { request.respond(tiny_http::Response::empty(204)).unwrap(); },
                &|| running.load(Ordering::SeqCst), refresh));
            let stop = Stop(running.clone(), release);
            entered.recv_timeout(Duration::from_secs(3)).unwrap();
            let responses = addresses.map(request);
            assert!(entered.try_recv().is_err(), "only one discovery probe may be outstanding");
            drop(stop);
            worker.join().unwrap().unwrap();
            for response in responses {
                assert!(response.unwrap().starts_with("HTTP/1.1 204"));
            }
        });
    }
}

impl AddressRefresh {
    fn new(probe: Arc<dyn Fn() -> Option<Ipv4Addr> + Send + Sync>, interval: Duration) -> Self {
        Self { probe, pending: None, next_check: Instant::now() + interval, interval }
    }

    fn changed_address(&mut self, current: Ipv4Addr, now: Instant) -> Option<Ipv4Addr> {
        if let Some(pending) = &self.pending {
            match pending.try_recv() {
                Ok(address) => {
                    self.pending = None;
                    self.next_check = now + self.interval;
                    // None also means discovery timed out, failed to start, or could not
                    // parse its result. Keep the existing authenticated, address-bound
                    // listeners until a different valid Tailnet address is confirmed.
                    return address.filter(|ip| is_tailscale(*ip) && *ip != current);
                }
                Err(TryRecvError::Disconnected) => {
                    self.pending = None;
                    self.next_check = now + self.interval;
                }
                Err(TryRecvError::Empty) => return None,
            }
        }
        if now >= self.next_check {
            let (send, receive) = mpsc::channel();
            let probe = self.probe.clone();
            // At most one probe is outstanding, even if an OS child/pipe stalls.
            if std::thread::Builder::new().name("meter-address-probe".into())
                .spawn(move || { let _ = send.send(probe()); }).is_ok() {
                self.pending = Some(receive);
            } else {
                self.next_check = now + self.interval;
            }
        }
        None
    }
}

#[derive(Debug, PartialEq, Eq)]
pub enum ServeExit {
    Disabled,
    AddressChanged(Ipv4Addr),
}

/// Serves both the Tailnet address (desktop peers) and loopback (Tailscale Serve HTTPS proxy).
/// Stops when disabled or when a different valid Tailscale address is confirmed.
pub fn serve(address: Ipv4Addr, snapshot: &dyn Fn() -> Arc<[u8]>, device: &dyn Fn() -> Value, keep_going: &dyn Fn() -> bool) -> Result<ServeExit, String> {
    let server = tiny_http::Server::http((address, PORT)).map_err(|e| format!("Could not listen on the Tailscale address: {e}"))?;
    let loopback = tiny_http::Server::http((Ipv4Addr::LOCALHOST, PORT))
        .map_err(|e| format!("Could not listen on loopback for Tailscale Serve: {e}"))?;
    let refresh = AddressRefresh::new(Arc::new(local_address), Duration::from_secs(120));
    serve_listeners(server, loopback, address, &|request| handle(request, snapshot, device), keep_going, refresh)
}

fn serve_listeners(server: tiny_http::Server, loopback: tiny_http::Server, address: Ipv4Addr,
    respond: &dyn Fn(tiny_http::Request), keep_going: &dyn Fn() -> bool, mut refresh: AddressRefresh) -> Result<ServeExit, String> {
    loop {
        if !keep_going() { return Ok(ServeExit::Disabled); }
        if let Some(next) = refresh.changed_address(address, Instant::now()) {
            return Ok(ServeExit::AddressChanged(next));
        }
        match server.recv_timeout(Duration::from_secs(1)) {
            Ok(Some(request)) => respond(request),
            Ok(None) => {}
            Err(_) => return Err("The sync listener stopped.".into()),
        }
        match loopback.recv_timeout(Duration::from_millis(100)) {
            Ok(Some(request)) => respond(request),
            Ok(None) => {}
            Err(_) => return Err("The loopback sync listener stopped.".into()),
        }
    }
}

fn handle(request: tiny_http::Request, snapshot: &dyn Fn() -> Arc<[u8]>, device: &dyn Fn() -> Value) {
    let authorization = request.headers().iter().find(|h| h.field.equiv("Authorization")).map(|h| h.value.as_str().to_string());
    // Fail closed: without a readable token nothing is served.
    let token = read_token();
    let route = match &token {
        Some(token) => route(&request.method().to_string(), request.url(), authorization.as_deref(), token),
        None => Route::Unauthorized,
    };
    let (status, data) = response_body(route, snapshot, device);
    let header = tiny_http::Header::from_bytes(&b"Content-Type"[..], &b"application/json"[..]).expect("static header");
    let len = data.len();
    let response = tiny_http::Response::new(tiny_http::StatusCode(status), vec![header], std::io::Cursor::new(data), Some(len), None);
    let _ = request.respond(response);
}

fn response_body(route: Route, snapshot: &dyn Fn() -> Arc<[u8]>, device: &dyn Fn() -> Value) -> (u16, Arc<[u8]>) {
    let (status, body) = match route {
        Route::Snapshot => return (200, snapshot()),
        Route::Health => (200, json!({"ok": true, "device": device()})),
        Route::Unauthorized => (401, json!({"ok": false, "error": "unauthorized"})),
        Route::NotFound => (404, json!({"ok": false, "error": "not found"})),
        Route::MethodNotAllowed => (405, json!({"ok": false, "error": "method not allowed"})),
    };
    (status, serde_json::to_vec(&body).expect("response values serialize to JSON").into())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn failed_peer_retries_earlier_than_healthy_peer_and_resets_after_success() {
        let mut schedule = PeerPollSchedule::default();
        let healthy = Ipv4Addr::new(100, 64, 0, 1);
        let recovering = Ipv4Addr::new(100, 64, 0, 2);
        let hosts = [healthy, recovering];
        schedule.begin(0.0, false);
        assert_eq!(schedule.select(&hosts, true), hosts);
        schedule.finish(healthy, None);
        schedule.finish(recovering, Some("Peer unreachable"));
        assert!(!schedule.due(29.0));
        assert!(schedule.due(30.0));
        schedule.begin(30.0, false);
        assert_eq!(schedule.select(&hosts, true), [recovering]);
        schedule.finish(recovering, None);
        assert!(!schedule.due(299.0));
        assert!(schedule.due(300.0));
        schedule.begin(300.0, false);
        assert_eq!(schedule.select(&hosts, true), [healthy]);
        schedule.finish(healthy, None);
        assert!(!schedule.due(329.0));
        assert!(schedule.due(330.0));
        schedule.begin(330.0, false);
        assert_eq!(schedule.select(&hosts, true), [recovering]);
        assert!(schedule.due(299.0), "a backwards clock correction must not block polling");
    }

    #[test]
    fn retries_cap_and_discovery_resumes_when_the_tailnet_comes_back() {
        let mut schedule = PeerPollSchedule::default();
        let host = Ipv4Addr::new(100, 64, 0, 1);
        let mut now = 100.0;
        schedule.begin(now, false);
        assert!(schedule.select(&[], false).is_empty(), "no host is authorized during the outage");
        assert!(!schedule.due(129.0));
        now += 30.0;
        assert!(schedule.due(now));
        schedule.begin(now, false);
        assert_eq!(schedule.select(&[host], true), [host]);
        for delay in [30.0, 60.0, 120.0, 300.0, 300.0] {
            schedule.finish(host, Some("Peer unreachable"));
            assert!(!schedule.due(now + delay - 1.0));
            now += delay;
            assert!(schedule.due(now));
            schedule.begin(now, false);
            assert_eq!(schedule.select(&[host], true), [host]);
        }
        schedule.begin(now + 1.0, false);
        assert!(schedule.select(&[], false).is_empty());
        assert!(schedule.hosts.is_empty(), "addresses absent from discovery must not stay in the retry set");
        assert!(schedule.error().is_none());
    }

    #[test]
    fn forced_discovery_rechecks_a_partial_list_without_refetching_healthy_hosts() {
        let mut schedule = PeerPollSchedule::default();
        let healthy = Ipv4Addr::new(100, 64, 0, 1);
        let waking = Ipv4Addr::new(100, 64, 0, 2);
        let removed = Ipv4Addr::new(100, 64, 0, 3);

        schedule.begin(0.0, true);
        assert_eq!(schedule.select(&[healthy], true), [healthy]);
        schedule.finish(healthy, None);

        assert!(!schedule.due(29.0));
        assert!(schedule.due(30.0));
        schedule.begin(30.0, false);
        assert_eq!(schedule.select(&[healthy, removed], true), [removed]);
        schedule.finish(removed, Some("Peer unreachable"));

        // An ordinary failed-host retry happens before the next planned discovery recheck.
        assert!(schedule.due(60.0));
        schedule.begin(60.0, false);
        assert!(schedule.select(&[healthy], true).is_empty());
        assert!(!schedule.hosts.contains_key(&removed), "an omitted host loses eligibility");

        assert!(!schedule.due(89.0));
        assert!(schedule.due(90.0));
        schedule.begin(90.0, false);
        assert_eq!(schedule.select(&[healthy, waking], true), [waking]);
        schedule.finish(waking, None);

        assert!(!schedule.due(209.0));
        assert!(schedule.due(210.0));
        schedule.begin(210.0, false);
        assert!(schedule.select(&[healthy, waking], true).is_empty());

        assert!(schedule.discovery_warmup.is_none(), "discovery returns to its normal cadence");
        assert!(!schedule.due(299.0));
        assert!(schedule.due(300.0));
        schedule.begin(300.0, false);
        assert_eq!(schedule.select(&[healthy, waking], true), [healthy]);
    }

    #[test]
    fn snapshot_response_shares_bytes_and_other_routes_do_not_capture_history() {
        let bytes: Arc<[u8]> = br#"{"schema":"ai-meter.snapshot/1","activity":{"synthetic":42}}"#.as_slice().into();
        let (status, response) = response_body(Route::Snapshot, &|| bytes.clone(), &|| panic!("snapshot does not request device"));
        assert_eq!(status, 200);
        assert!(Arc::ptr_eq(&bytes, &response), "HTTP must not copy the cached document");
        assert_eq!(serde_json::from_slice::<Value>(&response).unwrap()["activity"]["synthetic"], 42);
        for (route, status) in [(Route::Health, 200), (Route::Unauthorized, 401), (Route::NotFound, 404), (Route::MethodNotAllowed, 405)] {
            let (actual, response) = response_body(route, &|| panic!("only authorized snapshot routes capture history"), &|| json!({"id":"synthetic"}));
            assert_eq!(actual, status);
            assert_eq!(serde_json::from_slice::<Value>(&response).unwrap()["ok"], status == 200);
        }
    }

    #[test]
    fn older_peers_codex_logins_are_classified_by_plan() {
        assert_eq!(peer_account_type(&json!({"plan": "Team"}), Provider::Codex).as_deref(), Some("workspace"));
        assert_eq!(peer_account_type(&json!({"plan": "Plus"}), Provider::Codex).as_deref(), Some("personal"));
        assert_eq!(peer_account_type(&json!({"plan": "Team", "account_type": "personal"}), Provider::Codex).as_deref(), Some("personal"),
            "a peer's own class wins");
        assert_eq!(peer_account_type(&json!({"plan": "Team"}), Provider::Claude), None, "Claude metadata is never inferred");
    }

    #[test]
    fn rolling_peer_snapshots_replace_provider_buckets_and_retain_omitted_history() {
        let make = |time: &str, activity: Value| Peer::from_doc(json!({"schema": crate::snapshot::SCHEMA,
            "generated_at":time,"device":{"id":"mac","name":"Mac","platform":"macos"},
            "activity":activity}), 1_768_479_300.0).unwrap();
        let older = make("2026-01-15T12:00:00Z", json!({
            "device":{"2025-01-01":{"codex":{"old":{"input":20}}},
                "2026-01-15":{"claude":{"a":{"input":100}},"codex":{"b":{"output":50}}}},
            "device_projects":{"2026-01-15":{"claude":{"work":100},"codex":{"other":50}}},
            "device_hours":{"2026-01-15T11Z":{"claude":100,"codex":50}},
            "device_fine":{"2026-01-15T11:05Z":{"claude":{"a":100},"codex":{"b":50}}},
            "device_coverage":{"claude":{"status":"complete"}}}));
        let incoming = make("2026-01-15T12:05:00Z", json!({
            "device":{"2026-01-15":{"claude":{"a":{"input":7}}},"2026-01-16":{"claude":{}}},
            "device_projects":{"2026-01-15":{"claude":{}}},
            "device_hours":{"2026-01-15T11Z":{"claude":0}},
            "device_fine":{"2026-01-15T11:05Z":{"claude":{}}},
            "device_coverage":{"claude":{"status":"partial","daily_intervals":[]}}}));
        let retained = incoming.clone().retaining_history(&older);
        assert_eq!(retained.doc["activity"]["device"]["2025-01-01"], older.doc["activity"]["device"]["2025-01-01"]);
        assert_eq!(retained.doc["activity"]["device"]["2026-01-15"]["claude"]["a"]["input"], 7);
        assert_eq!(retained.doc["activity"]["device"]["2026-01-15"]["codex"], older.doc["activity"]["device"]["2026-01-15"]["codex"]);
        assert_eq!(retained.doc["activity"]["device_projects"]["2026-01-15"]["claude"], json!({}));
        assert_eq!(retained.doc["activity"]["device_projects"]["2026-01-15"]["codex"]["other"], 50);
        assert_eq!(retained.hours["claude"]["2026-01-15T11Z"], 0);
        assert_eq!(retained.hours["codex"]["2026-01-15T11Z"], 50);
        assert!(retained.fine["claude"]["2026-01-15T11:05Z"].is_empty());
        assert_eq!(retained.fine["codex"]["2026-01-15T11:05Z"]["b"], 50);
        assert_eq!(retained.coverage, incoming.coverage);
        assert_eq!(incoming.retaining_history(&retained).doc, retained.doc, "repeated poll is idempotent");
        assert_eq!(older.retaining_history(&retained).doc, retained.doc, "older poll cannot undo a correction");
        let empty = make("2026-01-15T12:10:00Z", json!({"device":{"2026-01-15":{"claude":{}}}})).retaining_history(&retained);
        assert_eq!(empty.doc["activity"]["device"]["2026-01-15"]["claude"], json!({}));
        assert_eq!(empty.doc["activity"]["device"]["2026-01-15"]["codex"], retained.doc["activity"]["device"]["2026-01-15"]["codex"]);
        let restored = Peer::from_doc(history_doc(&empty), empty.fetched_at).unwrap();
        assert!(restored.accounts.is_empty());
        assert_eq!(restored.doc["activity"]["device"], empty.doc["activity"]["device"]);
    }

    #[test]
    fn live_future_documents_are_refused_without_locking_out_later_corrections() {
        let now = parse_timestamp(&json!("2026-01-15T12:00:00Z")).unwrap();
        let document = |at, count| json!({"schema":crate::snapshot::SCHEMA,
            "generated_at":crate::util::iso(at),"device":{"id":"mac","name":"Mac"},
            "activity":{"device_hours":{"2026-01-15T11Z":{"codex":count}}}});
        let future = document(now + 3_600.0, 100);
        assert!(matches!(received_peer(future.clone(), now, "pc"), PeerResult::Refused));
        let archived = Peer::from_doc(future, now).unwrap();
        let PeerResult::Ok(current) = received_peer(document(now, 0), now, "pc") else { panic!("valid live peer") };
        assert_eq!(current.retaining_history(&archived).hours["codex"]["2026-01-15T11Z"], 0);
        assert!(matches!(received_peer(document(now + 299.0, 0), now, "pc"), PeerResult::Ok(_)));
        assert!(matches!(received_peer(document(now + PEER_CLOCK_SKEW, 0), now, "pc"), PeerResult::Ok(_)));
        assert!(matches!(received_peer(document(now + PEER_CLOCK_SKEW + 1.0, 0), now, "pc"), PeerResult::Refused));
    }

    #[test]
    fn codex_credits_survive_snapshot_and_peer_account_roundtrip() {
        let credits = crate::model::CodexCredits { has_credits: true, unlimited: false, balance: Some("125.5".into()), stale: false };
        let report = crate::model::UsageReport { account: Some("credits@example.com".into()), codex_credits: Some(credits.clone()),
            entries: vec![crate::model::Entry { id: "codex/primary".into(), bucket_id: "codex".into(), bucket_name: "Codex".into(),
                window: crate::model::Window::new(Some(25.0), Some(300), None, None) }], ..Default::default() };
        let at = 1_768_478_400.0;
        let provider = crate::snapshot::provider_json(&crate::snapshot::MeterReading {
            provider: Provider::Codex, report: Some(&report), updated_at: Some(at), error: None }, at);
        let mut cache = crate::activity::AccountCache::default();
        cache.record(&report, at, None);
        let account = crate::snapshot::account_json(&cache.accounts[0], true);
        assert_eq!(provider["codex_credits"], account["codex_credits"]);
        assert_eq!(account["codex_credits"]["balance"], "125.5");
        for source in [json!({"providers": [provider]}), json!({"codex_accounts": [account]})] {
            let mut doc = source;
            doc["schema"] = json!(crate::snapshot::SCHEMA);
            doc["device"] = json!({"id":"mac", "name":"Mac", "platform":"macos"});
            let peer = Peer::from_doc(doc.clone(), at).unwrap();
            assert_eq!(peer.accounts[0].1.codex_credits.as_ref(), Some(&credits));
            let key = if doc.get("providers").is_some() { "providers" } else { "codex_accounts" };
            doc[key][0]["codex_credits"] = json!({"hasCredits":"bad", "unlimited":false});
            let malformed = Peer::from_doc(doc, at).unwrap();
            assert!(malformed.accounts[0].1.codex_credits.is_none());
            assert_eq!(malformed.accounts[0].1.entries.len(), 1);
        }
    }

    #[test]
    fn peer_quota_failure_survives_cache_headline_and_scoped_duplicates() {
        use crate::activity::AccountCache;
        use crate::model::UsageReport;
        let at = 1_791_000_000.0;
        for provider in [Provider::Codex, Provider::Claude] {
            for status in ["error", "stale", "pending"] {
                let window = json!({"id":"main/week","bucket":"main","used_pct":70.0,
                    "duration_min":10080,"resets_at":at+3600.0});
                let cached = |workspace: &str, updated: f64| json!({"email":"health@example.test",
                    "workspace":workspace,"account_uuid":"health-uuid","updated_at":updated,"windows":[window.clone()]});
                let doc = json!({"schema":crate::snapshot::SCHEMA,"device":{"id":"origin","name":"Origin"},
                    "providers":[{"provider":provider.id(),"status":status,"account":"health@example.test",
                        "workspace":"North","account_uuid":"health-uuid","updated_at":at,"windows":[window]}],
                    format!("{}_accounts",provider.id()):[cached("North",at),cached("South",at),cached("North",at+1.0)]});
                let peer = Peer::from_doc(doc, at).unwrap();
                assert!(peer.accounts[0].1.source_unavailable && peer.accounts[1].1.source_unavailable);
                assert!(!peer.accounts[2].1.source_unavailable && !peer.accounts[3].1.source_unavailable,
                    "Failure only taints the same provider/account/workspace and read time");
                let encoded = serde_json::to_vec(&peer.accounts[0].1).unwrap();
                let decoded: CachedAccount = serde_json::from_slice(&encoded).unwrap();
                let mut cache = AccountCache::from_accounts(vec![decoded]);
                let report = cache.peer_reading("HEALTH-UUID").unwrap();
                assert!(report.source_unavailable);
                assert_eq!(report.entries[0].window.used, Some(70.0));
                let reading = crate::snapshot::MeterReading { provider, report:Some(&report), updated_at:Some(at), error:None };
                assert!(reading.stale(at) && reading.uncertain(at));
                assert_eq!(crate::snapshot::account_json(&cache.accounts[0], false)["source_unavailable"], true);
                cache.record(&UsageReport { source_unavailable:false, ..report }, at+1.0, None);
                assert!(!cache.accounts[0].source_unavailable, "A newer successful direct read clears failure");
                let mut legacy: Value = serde_json::from_slice(&encoded).unwrap();
                legacy.as_object_mut().unwrap().remove("source_unavailable");
                assert!(!serde_json::from_value::<CachedAccount>(legacy).unwrap().source_unavailable);
            }
        }
    }

    #[test]
    fn failed_peer_credits_mark_only_legacy_matching_account_and_disable_promotions() {
        let at = 1_768_478_400.0;
        let credits = json!({"hasCredits":true,"unlimited":false,"balance":"125.5"});
        let window = json!({"id":"codex/primary","bucket":"codex","used_pct":25.0,"duration_min":300});
        let promo = json!({"id":"codex/credits","provider":"codex","kind":"credit","title":"Credits","value":"125.5","actionable":true});
        let account = |email: &str, time: f64, value: Value| json!({"email":email,"updated_at":crate::util::iso(time),
            "codex_credits":value,"windows":[window.clone()]});
        let mut explicit = credits.clone(); explicit["stale"] = json!(false);
        let doc = json!({"schema":crate::snapshot::SCHEMA,"device":{"id":"mac"},
            "providers":[{"provider":"codex","status":"error","account":"user@example.com","updated_at":crate::util::iso(at),
                "codex_credits":explicit.clone(),"windows":[window],"promotions":[promo.clone()]}],
            "codex_accounts":[account("USER@example.com",at,credits.clone()), account("other@example.com",at,credits.clone()),
                account("user@example.com",at+1.0,credits), account("user@example.com",at,explicit)],"promotions":[promo]});
        let peer = Peer::from_doc(doc, at).unwrap();
        assert_eq!(peer.doc["providers"][0]["codex_credits"]["stale"], true);
        assert_eq!(peer.doc["codex_accounts"][0]["codex_credits"]["stale"], true);
        assert!(peer.accounts[0].1.codex_credits.as_ref().unwrap().stale);
        assert!(peer.accounts[1].1.codex_credits.as_ref().unwrap().stale);
        for index in 1..4 { assert_ne!(peer.doc["codex_accounts"][index]["codex_credits"]["stale"], true); }
        assert_eq!(peer.doc["providers"][0]["promotions"][0]["actionable"], false);
        assert_eq!(peer.doc["promotions"][0]["actionable"], false);
        assert_eq!(peer.doc["codex_accounts"][0]["codex_credits"]["balance"], "125.5");
    }

    #[test]
    fn stale_mac_credit_flag_disables_both_credit_promotion_ids_only() {
        let at = 1_768_478_400.0;
        let promotions: Vec<Value> = ["codex/credits", "codex/usage-credits", "codex/banked-resets"].iter()
            .map(|id| json!({"id":id,"provider":"codex","actionable":true})).collect();
        let doc = json!({"schema":crate::snapshot::SCHEMA,"device":{"id":"mac"},
            "providers":[{"provider":"codex","status":"ok",
                "codex_credits":{"hasCredits":true,"unlimited":false,"balance":"125.5","stale":true},
                "promotions":promotions.clone()}],"promotions":promotions});
        let peer = Peer::from_doc(doc, at).unwrap();
        for promotions in [&peer.doc["providers"][0]["promotions"], &peer.doc["promotions"]] {
            assert_eq!(promotions[0]["actionable"], false);
            assert_eq!(promotions[1]["actionable"], false);
            assert_eq!(promotions[2]["actionable"], true);
        }
    }

    #[test]
    fn peer_claude_accounts_carry_uuid_and_relayed_readings_are_skipped() {
        let at = 1_768_478_400.0;
        let window = json!([{"id":"claude/weekly","bucket":"claude","used_pct":40}]);
        let doc = json!({"schema": crate::snapshot::SCHEMA, "device": {"id":"mac","name":"Mac"},
            "providers": [
                {"provider":"claude","status":"ok","account":"desktop@example.com","account_uuid":"uuid-desktop",
                 "updated_at":crate::util::iso(at),"windows":window.clone()},
                {"provider":"claude","status":"ok","account":"echo@example.com","account_uuid":"uuid-echo",
                 "source_device":"Synthetic PC","updated_at":crate::util::iso(at),"windows":window.clone()}],
            "claude_accounts": [{"email":"other@example.com","account_uuid":"uuid-other","updated_at":crate::util::iso(at),
                 "device":null,"windows":window}]});
        let peer = Peer::from_doc(doc, at).unwrap();
        let uuids: Vec<_> = peer.accounts.iter().map(|(_, a)| (a.email.as_str(), a.account_uuid.as_deref())).collect();
        assert_eq!(uuids.len(), 2, "a reading the peer relayed from another device is not its own");
        assert!(uuids.contains(&("desktop@example.com", Some("uuid-desktop"))));
        assert!(uuids.contains(&("other@example.com", Some("uuid-other"))));
    }

    #[test]
    fn credit_only_peer_accounts_survive_without_quota_windows() {
        let at = 1_768_478_400.0;
        let credits = json!({"hasCredits":true,"unlimited":false,"balance":"125.5","stale":false});
        for source in [json!({"providers":[{"provider":"codex","status":"ok","account":"user@example.com",
                "updated_at":crate::util::iso(at),"codex_credits":credits.clone(),"windows":[]}]}),
            json!({"codex_accounts":[{"email":"user@example.com","updated_at":crate::util::iso(at),"codex_credits":credits,"windows":[]}]})] {
            let mut doc = source; doc["schema"] = json!(crate::snapshot::SCHEMA); doc["device"] = json!({"id":"mac"});
            let peer = Peer::from_doc(doc, at).unwrap();
            assert_eq!(peer.accounts.len(), 1);
            assert!(peer.accounts[0].1.entries.is_empty());
            assert_eq!(peer.accounts[0].1.codex_credits.as_ref().unwrap().label(), "125.5 credits");
        }
    }

    #[test]
    fn token_must_be_exactly_thirty_two_hex_bytes() {
        assert!(valid_token(&"aF".repeat(32)));
        assert!(!valid_token(&"a".repeat(32)));
        assert!(!valid_token(&("a".repeat(63) + "g")));
        assert!(!valid_token(&("a".repeat(64) + " ")));
    }

    #[test]
    fn tailscale_range() {
        assert!(is_tailscale("100.64.0.1".parse().unwrap()));
        assert!(is_tailscale("100.127.255.254".parse().unwrap()));
        assert!(!is_tailscale("100.128.0.1".parse().unwrap()));
        assert!(!is_tailscale("192.168.1.10".parse().unwrap()));
    }

    #[test]
    fn explicit_peers_cannot_receive_token_outside_tailnet() {
        let peers = json!(["100.64.1.2", "192.168.1.20", "8.8.8.8", "not-an-ip"]);
        assert_eq!(explicit_addresses(&peers), vec!["100.64.1.2".parse::<Ipv4Addr>().unwrap()]);
        assert_eq!(peer_count(&json!(1_000_000_000_000_001_i64)), None);
        assert_eq!(peer_count(&json!(-1)), None);
    }

    #[test]
    fn routes_require_bearer_token() {
        let token = "a".repeat(64);
        let bearer = format!("Bearer {token}");
        assert!(matches!(route("GET", "/v1/health", Some(&bearer), &token), Route::Health));
        assert!(matches!(route("GET", "/v1/snapshot?x=1", Some(&bearer), &token), Route::Snapshot));
        assert!(matches!(route("GET", "/v1/snapshot", None, &token), Route::Unauthorized));
        assert!(matches!(route("GET", "/v1/snapshot", Some("Bearer wrong"), &token), Route::Unauthorized));
        assert!(matches!(route("GET", "/v1/snapshot", Some(&token), &token), Route::Unauthorized));
        assert!(matches!(route("POST", "/v1/snapshot", Some(&bearer), &token), Route::MethodNotAllowed));
        assert!(matches!(route("GET", "/", Some(&bearer), &token), Route::NotFound));
    }

    #[test]
    fn token_only_goes_to_same_user_devices() {
        let status = json!({
            "Self": {"UserID": 7, "TailscaleIPs": ["100.64.0.1"]},
            "Peer": {
                "a": {"UserID": 7, "Online": true, "TailscaleIPs": ["100.64.0.2", "fd7a::2"]},
                "b": {"UserID": 9, "Online": true, "TailscaleIPs": ["100.64.0.3"]},
                "c": {"UserID": 7, "Online": false, "TailscaleIPs": ["100.64.0.4"]},
                "d": {"UserID": 7, "Online": true, "ShareeNode": true, "TailscaleIPs": ["100.64.0.5"]}
            }
        });
        assert_eq!(same_user_peers(&status), Some(vec!["100.64.0.2".parse::<Ipv4Addr>().unwrap()]));
        assert!(same_user_peers(&json!({"Peer": {}})).is_none(), "no Self.UserID: nobody");
        assert!(same_user_peers(&json!({"Self": {"UserID": 7}})).is_none());
        assert!(same_user_peers(&json!({"Self": {"UserID": 7}, "Peer": null})).is_none());
        assert_eq!(same_user_peers(&json!({"Self": {"UserID": 7}, "Peer": {}})), Some(vec![]));
    }

    #[test]
    fn codex_accounting_peer_basis_is_not_inferred_or_applied_twice() {
        let mut raw=crate::activity::Ledger::default();
        raw.days.insert("opaque".into(),[("synthetic".into(),crate::activity::Counts{input:800,cache_read:400,cache_write:500,output:100,..Default::default()})].into());
        raw.hours.insert("2026-10-24T17Z".into(),1800);
        let doc=|ledger:&crate::activity::Ledger|json!({"schema":"ai-meter.snapshot/1","generated_at":"2026-10-24T18:00:00Z",
            "device":{"id":"synthetic-device","name":"Synthetic","platform":"windows"},"activity":{"day_history_version":1,
            "device_day_history":{"codex":crate::snapshot::day_history(ledger)},"device_hours":{"2026-10-24T17Z":{"codex":1800}}}});
        let mut malformed = doc(&raw.unknown_codex_accounting());
        malformed["activity"]["device_day_history"]["codex"].as_object_mut().unwrap().remove("accountingDetailUnavailable");
        assert!(Peer::from_doc(malformed,0.0).is_none());
        let old=Peer::from_doc(doc(&raw),0.0).unwrap();
        assert_eq!(old.doc["activity"]["device_day_history"]["codex"]["tokenAccountingBasis"],"codex-accounting-unknown");
        assert_eq!(old.doc["activity"]["device_day_history"]["codex"]["accountingRawEvidence"][0]["days"]["opaque"]["synthetic"]["input"],800);
        assert!(old.doc["activity"]["device_hours"]["2026-10-24T17Z"].get("codex").is_none());
        let projected=raw.codex_accounting_projection();
        let fresh=Peer::from_doc(doc(&projected),0.0).unwrap().retaining_history(&old);
        assert_eq!(fresh.device_id,"synthetic-device");
        assert_eq!(fresh.doc["activity"]["device_day_history"]["codex"]["days"]["opaque"]["synthetic"]["input"],300);
        let mut older_doc = fresh.doc.clone();
        older_doc["activity"]["device_day_history"]["codex"]["accountingRawEvidence"][0]["hours"]["2026-10-24T16Z"] = json!(1700);
        let older = Peer::from_doc(older_doc,0.0).unwrap();
        let rolling = fresh.clone().retaining_history(&older);
        assert_eq!(rolling.doc["activity"]["device_day_history"]["codex"]["accountingRawEvidence"][0]["hours"]["2026-10-24T16Z"],1700);
        assert!(rolling.hours.get("2026-10-24T16Z").is_none());
        let again=Peer::from_doc(fresh.doc.clone(),0.0).unwrap();
        assert_eq!(again.doc,fresh.doc);
        assert!(serde_json::to_vec(&fresh.doc).unwrap().len()<16_777_216);
    }

    #[test]
    fn peer_doc_accounts_and_utc_hours() {
        let doc = json!({
            "schema": "ai-meter.snapshot/1", "generated_at": "2026-01-15T12:00:00Z",
            "device": {"id": "PEER", "name": "laptop", "platform": "macos"},
            "providers": [
                {"provider": "claude", "account": "me@example.com", "updated_at": "2026-01-15T11:59:00Z", "plan": "Max 20x",
                 "windows": [{"id": "claude/weekly_all", "bucket": "claude", "used_pct": 40, "duration_min": 10080}]},
                {"provider": "cursor", "account": null, "updated_at": "2026-01-15T11:59:00Z", "windows": []}
            ],
            "codex_accounts": [
                {"email": "own@example.com", "updated_at": "2026-01-14T00:00:00Z", "device": null,
                 "history": {"lifetime_tokens": 100, "daily": {"2026-01-14": 100}},
                 "windows": [{"id": "codex/primary", "bucket": "codex", "used_pct": 5}]},
                {"email": "relayed@example.com", "updated_at": "2026-01-14T00:00:00Z", "device": "desktop", "windows": [{"id": "codex/primary", "bucket": "codex", "used_pct": 5}]}
            ],
            "activity": {"device_hours": {"2026-01-15T10Z": {"claude": 1000, "codex": 5}},
                         "device_fine": {"2026-01-15T10:35Z": {"claude": {"claude-opus-5-5": 700}}}}
        });
        let peer = Peer::from_doc(doc, 0.0).unwrap();
        let emails: Vec<&str> = peer.accounts.iter().map(|(_, a)| a.email.as_str()).collect();
        assert_eq!(emails, ["me@example.com", "own@example.com"]);
        assert!(peer.accounts.iter().all(|(_, a)| a.device.as_deref() == Some("laptop")));
        assert_eq!(peer.accounts[1].1.token_usage.as_ref().unwrap().daily["2026-01-14"], 100);
        assert_eq!(peer.hours["claude"]["2026-01-15T10Z"], 1000);
        assert_eq!(peer.fine["claude"]["2026-01-15T10:35Z"]["claude-opus-5-5"], 700);
        assert!(Peer::from_doc(json!({"schema": "other"}), 0.0).is_none());
        assert!(Peer::from_doc(json!({"schema": "ai-meter.snapshot/10", "device": {"id": "x"}}), 0.0).is_none());
    }

    #[test]
    fn malformed_activity_never_becomes_complete_zero() {
        let malformed = json!({"schema":crate::snapshot::SCHEMA,"device":{"id":"peer"},
            "activity":{"device":{"2026-09-29":{"claude":{"model":{"input":"unreadable"}}}},
                "device_coverage":{"claude":{"status":"complete"}}}});
        assert!(Peer::from_doc(malformed, 0.0).is_none());
        assert!(!valid_activity(Some(&json!({"device_hours":[]}))));
        assert!(valid_activity(Some(&json!({"device":{"2026-09-29":{"claude":{"model":{"input":0}}}}}))));
    }

    #[test]
    fn unsupported_day_versions_never_replace_retained_history() {
        assert!(!valid_activity(Some(&json!({"day_history_version":2,"device_day_history":{}}))));
        assert!(!valid_activity(Some(&json!({"device_day_history":{"claude":{"daySchema":1}}}))));
        assert!(!valid_activity(Some(&json!({"day_history_version":1,"device_day_history":{"claude":{"daySchema":-1}}}))));
        let doc = json!({"schema":crate::snapshot::SCHEMA,"device":{"id":"synthetic"},"activity":{
            "day_history_version":1,"device_day_history":{"claude":{"daySchema":1,"days":{"unknown":{}},"projects":{},"dailyTotalsOnly":{},"dayBuckets":{}}},
            "device_coverage":{"claude":{"status":"complete","daily":{"since":"2026-01-01T00:00:00Z","through":"2026-01-02T00:00:00Z"},
                "hourly":{"since":"2026-01-01T00:00:00Z","through":"2026-01-02T00:00:00Z"}}}}});
        let peer = Peer::from_doc(doc, 0.0).unwrap();
        assert_eq!(peer.coverage["claude"]["status"], "complete");
        assert!(peer.coverage["claude"]["daily"].is_null());
        assert!(peer.coverage["claude"]["hourly"].is_object());
        assert_eq!(peer.doc["activity"]["device_day_history"]["claude"]["days"]["unknown"], json!({}));
    }

    #[test]
    fn malformed_full_sets_preserve_last_good_history() {
        let count = json!({"input":7,"output":0,"cacheRead":0,"cacheWrite":0,"requests":1,"cents":0.25});
        let bucket = json!({"context":{"timeZone":"GMT","reconstruction":false},"label":"1970-01-01",
            "start":0.0,"end":86400.0,"models":{"synthetic":count},"projects":{"Synthetic":7}});
        let history = json!({"daySchema":1,"days":{"1970-01-01":{"synthetic":count}},
            "projects":{"1970-01-01":{"Synthetic":7}},"dailyTotalsOnly":{},
            "dayBuckets":{"gregorian/GMT/recorded/1970-01-01/0.0":bucket},"legacyDayLabels":[]});
        let document = |h: Value| json!({"schema":crate::snapshot::SCHEMA,"device":{"id":"synthetic"},
            "activity":{"day_history_version":1,"device_day_history":{"claude":h}}});
        let previous = Peer::from_doc(document(history.clone()), 0.0).unwrap();
        let mut invalid = vec![json!({"daySchema":1})];
        for field in ["days", "projects", "dailyTotalsOnly", "dayBuckets"] {
            let mut missing = history.clone(); missing.as_object_mut().unwrap().remove(field); invalid.push(missing);
            let mut null = history.clone(); null[field] = Value::Null; invalid.push(null);
            let mut array = history.clone(); array[field] = json!([]); invalid.push(array);
        }
        for (field, value) in [("input",json!(-1)), ("requests",json!(i64::MAX)), ("cents",json!(-0.1))] {
            let mut broken = history.clone(); broken["days"]["1970-01-01"]["synthetic"][field] = value; invalid.push(broken);
        }
        let mut overflow = history.clone();
        let mut large = count.clone(); large["input"] = json!(5_000_000_000_000_000_i64);
        overflow["days"] = json!({"raw":{"a":large,"b":large}}); invalid.push(overflow);
        let mut unowned = history.clone(); unowned["days"]["1970-01-01"]["synthetic"]["input"] = json!(6); invalid.push(unowned);
        let mut overlapping_owned = history.clone();
        let mut twice = bucket.clone(); twice["context"]["reconstruction"] = json!(true);
        overlapping_owned["dayBuckets"]["gregorian/GMT/reconstructed/1970-01-01/0.0"] = twice; invalid.push(overlapping_owned);
        for field in ["overlappingLegacyProjects", "priorPublisherProjects"] {
            let mut broken = history.clone(); broken[field] = json!({"raw":{"Synthetic":-1}}); invalid.push(broken);
        }
        for field in ["dailyTotalsOnly", "overlappingLegacyTotals", "priorPublisherTotals"] {
            let mut broken = history.clone(); broken[field] = json!({"raw":-1}); invalid.push(broken);
        }
        let mut broken_bucket = history.clone(); broken_bucket["overlappingDayBuckets"] = json!({"bad":bucket}); invalid.push(broken_bucket);
        let mut kept = previous.clone();
        for broken in invalid {
            let decoded = Peer::from_doc(document(broken), 0.0);
            assert!(decoded.is_none(), "Malformed required data never becomes an authoritative empty set");
            if let Some(next) = decoded { kept = next.retaining_history(&kept); }
            assert_eq!(kept.doc, previous.doc, "Refusal preserves the prior full set");
        }
        let mut raw = history.clone(); raw["days"]["2569-10-13"] = json!({"synthetic":count});
        raw["days"]["malformed-label"] = json!({});
        assert!(Peer::from_doc(document(raw), 0.0).is_some(), "Unresolved raw labels remain opaque and retained");
    }

    #[test]
    fn historical_archive_preserves_coverage_without_restoring_accounts() {
        let utc = json!({"since":"2026-01-15T10:00:00Z","through":"2026-01-15T12:00:00Z"});
        let coverage = json!({"claude":{"status":"partial","reason":"backfill",
            "daily":utc,"daily_intervals":[utc],"hourly":utc,"hourly_intervals":[utc],"fine":utc}});
        let doc = json!({"schema":crate::snapshot::SCHEMA,"device":{"id":"peer","name":"PC"},
            "generated_at":"2026-01-15T12:00:00Z", "providers":[{"provider":"claude","account":"a@example.com",
                "updated_at":"2026-01-15T12:00:00Z", "windows":[{"id":"claude/session","used_pct":20}]}],
            "activity":{"device_coverage":coverage,"device_hours":{"2026-01-15T11Z":{"claude":42}}}});
        let peer = Peer::from_doc(doc, 1_768_478_400.0).unwrap();
        assert_eq!(peer.doc["activity"]["device_coverage"], coverage, "source evidence stays exact");
        assert_eq!(peer.coverage["claude"]["status"], "partial");
        assert_eq!(peer.coverage["claude"]["reason"], "backfill", "day restrictions must not hide a source failure");
        assert_eq!(peer.coverage["claude"]["daily"], Value::Null);
        assert_eq!(peer.coverage["claude"]["daily_intervals"], json!([]));
        for field in ["hourly", "hourly_intervals", "fine"] {
            assert_eq!(peer.coverage["claude"][field], coverage["claude"][field]);
        }
        assert_eq!(peer.accounts.len(), 1);
        let saved = history_doc(&peer);
        assert!(saved.get("providers").is_none() && saved.get("claude_accounts").is_none());
        let restored = Peer::from_doc(saved, peer.fetched_at).unwrap();
        assert_eq!(restored.doc["activity"]["device_coverage"], coverage);
        assert_eq!(restored.coverage, peer.coverage, "archive restore applies the same conservative projection");
        assert_eq!(restored.hours, peer.hours);
        assert!(restored.accounts.is_empty());
        assert!(restored.stale(peer.fetched_at + 86_400.0));
    }

    #[test]
    fn remote_day_restriction_supplies_reason_only_when_source_has_none() {
        for reason in [None, Some(""), Some("   ")] {
            let mut source = json!({"status":"partial"});
            if let Some(reason) = reason { source["reason"] = json!(reason); }
            let doc = json!({"schema":crate::snapshot::SCHEMA,"device":{"id":"synthetic"},
                "activity":{"device_coverage":{"claude":source}}});
            let peer = Peer::from_doc(doc, 0.0).unwrap();
            assert_eq!(peer.doc["activity"]["device_coverage"]["claude"], source);
            assert_eq!(peer.coverage["claude"]["status"], "partial");
            assert_eq!(peer.coverage["claude"]["daily"], Value::Null);
            assert_eq!(peer.coverage["claude"]["daily_intervals"], json!([]));
            assert_eq!(peer.coverage["claude"]["reason"],
                "Remote civil-day history is retained with its source basis; use UTC detail or inspect the source device");
            let restored = Peer::from_doc(history_doc(&peer), 0.0).unwrap();
            assert_eq!(restored.coverage, peer.coverage);
            assert_eq!(restored.doc["activity"], peer.doc["activity"]);
            assert!(restored.accounts.is_empty());
        }
    }

    #[test]
    fn constant_time_comparison() {
        assert!(constant_time_eq(b"abc", b"abc"));
        assert!(!constant_time_eq(b"abc", b"abd"));
        assert!(!constant_time_eq(b"abc", b"abcd"));
        assert!(!constant_time_eq(b"", b"a"));
    }
}
