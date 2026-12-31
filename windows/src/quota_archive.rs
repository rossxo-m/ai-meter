//! Local display archive. Quota forecasts and the sync snapshot continue to read BurnHistory.
use crate::activity::Ledger;
use crate::burn::{BurnHistory, Sample};
use crate::engine::State;
use crate::model::Provider;
use crate::quota_accounts::CacheLock;
use crate::quota_recovery::{EstimatedPoint, RecoveredPoint, RecoveredSeries};
use crate::util::{app_data_dir, atomic_write, now_secs};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::fs::File;
use std::io::{self, Read};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Mutex;

const MAX_POINTS: usize = 250_000;
const MAX_BYTES: usize = 64 << 20;
const RETENTION: f64 = 400.0 * 86_400.0;
const ARCHIVE_ERROR: &str = "Saved quota history could not be read or updated. The previous archive was kept.";
static WRITER: Mutex<()> = Mutex::new(());
static CAPTURE_FAILED: AtomicBool = AtomicBool::new(false);
static RECOVERY: Mutex<()> = Mutex::new(());

type Samples = BTreeMap<String, BTreeMap<String, Vec<Sample>>>;

#[derive(Deserialize, Serialize, PartialEq)]
struct Archive {
    version: u8,
    saved: Samples,
    recovered: Vec<RecoveredSeries>,
}

impl Default for Archive {
    fn default() -> Self {
        Self { version: 1, saved: BTreeMap::new(), recovered: Vec::new() }
    }
}

fn path() -> PathBuf {
    app_data_dir().join("quota-display-archive-v1.json")
}

fn retained(time: f64, used: f64, reset: Option<f64>, now: f64) -> bool {
    time.is_finite() && now - time < RETENTION
        && (0.0..=100.0).contains(&used) && reset.map_or(true, f64::is_finite)
}

impl Archive {
    fn counts(&self) -> (usize, usize) {
        let saved = self.saved.values().flat_map(|w| w.values()).map(Vec::len).sum::<usize>();
        let recovered = self.recovered.iter().map(|s| s.points.len()).sum::<usize>();
        let estimates = self.recovered.iter().map(|s| s.estimates.len()).sum();
        (saved + recovered, estimates)
    }

    fn read(path: &Path) -> io::Result<Self> {
        let file = match File::open(path) {
            Ok(file) => file,
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(Self::default()),
            Err(e) => return Err(e),
        };
        let len = file.metadata()?.len();
        if len > MAX_BYTES as u64 { return Err(invalid()); }
        let mut bytes = Vec::with_capacity((len as usize).saturating_add(1));
        file.take((MAX_BYTES + 1) as u64).read_to_end(&mut bytes)?;
        if bytes.len() > MAX_BYTES { return Err(invalid()); }
        let archive: Self = serde_json::from_slice(&bytes).map_err(|_| invalid())?;
        let (observed, estimates) = archive.counts();
        if archive.version != 1 || observed + estimates > MAX_POINTS { return Err(invalid()); }
        Ok(archive)
    }

    fn capture(&mut self, history: &BurnHistory, now: f64) {
        for (provider, windows) in &history.samples {
            let saved = self.saved.entry(provider.clone()).or_default();
            for (window, samples) in windows {
                let points = saved.entry(window.clone()).or_default();
                points.extend(samples.iter().filter(|s| s.time <= now && valid_sample(s, now)).cloned());
                points.sort_by(crate::burn::sample_order);
                points.dedup();
            }
        }
        self.saved.retain(|_, windows| {
            windows.retain(|_, points| {
                points.retain(|s| valid_sample(s, now));
                !points.is_empty()
            });
            !windows.is_empty()
        });
        for series in &mut self.recovered {
            series.points.retain(|p| retained(p.time, p.used, p.reset, now));
            series.estimates.retain(|p| retained(p.time, p.used, None, now));
        }
        self.recovered.retain(|s| !s.points.is_empty());
    }

    // An older request clock cannot erase points written by another worker.
    // Keep future-dated durable observations hidden until the clock catches up.
    fn hide_future(&mut self, now: f64) {
        for points in self.saved.values_mut().flat_map(|w| w.values_mut()) {
            points.retain(|point| point.time <= now);
        }
        for row in &mut self.recovered {
            row.points.retain(|point| point.time <= now);
            row.estimates.retain(|point| point.time <= now);
        }
        self.recovered.retain(|row| !row.points.is_empty());
    }

    fn merge_recovery(&mut self, incoming: Vec<RecoveredSeries>) {
        let mut rows: BTreeMap<_, _> = self.recovered.drain(..).map(|s| (s.id.clone(), s)).collect();
        for mut series in incoming {
            if let Some(old) = rows.remove(&series.id) {
                series.points.extend(old.points);
                series.estimates.extend(old.estimates);
            }
            series.points.sort_by(|a, b| a.time.total_cmp(&b.time)
                .then(a.used.total_cmp(&b.used))
                .then_with(|| a.reset.unwrap_or(-1.0).total_cmp(&b.reset.unwrap_or(-1.0))));
            series.points.dedup();
            series.estimates.sort_by(|a, b| a.time.total_cmp(&b.time)
                .then(a.segment.cmp(&b.segment)).then(a.used.total_cmp(&b.used)));
            series.estimates.dedup();
            rows.insert(series.id.clone(), series);
        }
        self.recovered = rows.into_values().collect();
    }
}

fn valid_sample(sample: &Sample, now: f64) -> bool {
    retained(sample.time, sample.used, sample.resets_at, now)
}

fn invalid() -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, "Invalid or oversized quota display archive")
}

#[derive(Clone, Copy, PartialEq, Eq)]
struct StreamDigest {
    h1: u64,
    h2: u64,
    len: usize,
}

impl StreamDigest {
    fn new() -> Self {
        Self { h1: 0xcbf2_9ce4_8422_2325, h2: 0x9e37_79b9_7f4a_7c15, len: 0 }
    }
    fn update(&mut self, bytes: &[u8]) {
        for &b in bytes {
            self.h1 = (self.h1 ^ u64::from(b)).wrapping_mul(0x0000_0100_0000_01b3);
            self.h2 = (self.h2.rotate_left(7) ^ u64::from(b)).wrapping_mul(0x94d0_49bb_1331_11eb);
        }
        self.len = self.len.saturating_add(bytes.len());
    }
    fn of_bytes(bytes: &[u8]) -> Self {
        let mut d = Self::new();
        d.update(bytes);
        d
    }
}

impl io::Write for StreamDigest {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        self.update(buf);
        Ok(buf.len())
    }
    fn flush(&mut self) -> io::Result<()> { Ok(()) }
}

fn update(
    path: &Path, history: &BurnHistory, recovered: Vec<RecoveredSeries>, now: f64,
    persisted_burn: impl FnOnce() -> BurnHistory,
) -> io::Result<Archive> {
    let _writer = WRITER.lock().unwrap_or_else(|e| e.into_inner());
    let _lock = CacheLock::acquire(path)?;
    let mut archive = Archive::read(path)?;
    let mut before = StreamDigest::new();
    serde_json::to_writer(&mut before, &archive).map_err(|_| invalid())?;
    archive.capture(&persisted_burn(), now);
    archive.merge_recovery(recovered);
    archive.capture(history, now);
    let (observed, estimates) = archive.counts();
    if observed + estimates > MAX_POINTS { return Err(invalid()); }
    let mut bytes = Vec::with_capacity(before.len.saturating_add(before.len >> 4).min(MAX_BYTES));
    serde_json::to_writer(&mut bytes, &archive).map_err(|_| invalid())?;
    if bytes.len() > MAX_BYTES { return Err(invalid()); }
    if StreamDigest::of_bytes(&bytes) != before { atomic_write(path, &bytes)?; }
    Ok(archive)
}

pub(crate) fn capture(history: &BurnHistory, now: f64) -> io::Result<()> {
    let result = update(&path(), history, Vec::new(), now, BurnHistory::load).map(|_| ());
    CAPTURE_FAILED.store(result.is_err(), Ordering::Relaxed);
    result
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Request {
    provider: Provider,
    series_id: Option<String>,
    device_id: Option<String>,
    #[serde(default)]
    estimate: bool,
    recover_mib: Option<usize>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Row {
    id: String,
    title: String,
    provenance: &'static str,
    minutes: Option<i64>,
    can_estimate: bool,
    can_historical_estimate: bool,
    #[serde(skip)]
    samples: Vec<Sample>,
    #[serde(skip)]
    points: Vec<RecoveredPoint>,
    #[serde(skip)]
    guides: Vec<EstimatedPoint>,
}

fn id(parts: impl Serialize) -> String {
    let value = serde_json::to_string(&parts).expect("series identifiers contain only strings and integers");
    format!("{:016x}", crate::scanner::stable_hash(&value))
}

fn verified_owner(provider: Provider, account: Option<&str>) -> bool {
    account.is_some_and(|key| {
        if provider != Provider::Claude { return !key.trim().is_empty(); }
        let Some((length, pair)) = key.strip_prefix("claude-owner-v1:").and_then(|key| key.split_once(':')) else { return false; };
        let Some(length) = length.parse::<usize>().ok().filter(|&n| n < pair.len() && pair.is_char_boundary(n)) else { return false; };
        let (account, org) = pair.split_at(length);
        crate::activity::ClaudeOwner::new(Some(account), Some(org)).is_some()
    })
}

fn weekly_reference(provider: Provider, window: &str) -> bool {
    match provider {
        Provider::Codex => matches!(window, "codex/primary" | "codex/secondary" | "base_model_inference/primary"),
        Provider::Claude => window == "claude/weekly_all",
        _ => false,
    }
}

fn owner_label(provider: Provider, account: Option<&str>, hide: bool) -> String {
    let Some(key) = account else { return "Account unverified".into(); };
    let short = id((provider, key));
    if provider == Provider::Claude && verified_owner(provider, Some(key)) {
        return format!("Organization {}", &short[..8]);
    }
    if !hide && matches!(provider, Provider::Codex | Provider::Claude | Provider::Antigravity) {
        return key.split('\u{1f}').next().unwrap_or(key).to_owned();
    }
    format!("Saved identity {}", &short[..8])
}

fn window_label(minutes: Option<i64>) -> String {
    match minutes {
        Some(10_080) => "Week".into(),
        Some(300) => "5 h".into(),
        Some(n) => format!("{n} min"),
        None => "Duration unknown".into(),
    }
}

fn rows(mut archive: Archive, provider: Provider, hide: bool) -> Vec<Row> {
    let mut result = Vec::new();
    if let Some(windows) = archive.saved.remove(provider.id()) {
        for (window, points) in windows {
            let mut by_key = BTreeMap::<(Option<String>, Option<String>, Option<i64>), Vec<Sample>>::new();
            for sample in points {
                let key = (sample.account.clone(), sample.plan.clone(), sample.duration_min);
                by_key.entry(key).or_default().push(sample);
            }
            for ((account, plan, minutes), samples) in by_key {
                let account = account.as_deref();
                let verified = verified_owner(provider, account);
                let series_id = id((provider, &window, account, plan.as_deref(), minutes));
                let plan = plan.as_deref().filter(|p| !p.trim().is_empty());
                let visible_plan = if hide { plan.filter(|p| !p.contains('@')) } else { plan };
                result.push(Row {
                    id: series_id,
                    title: format!("{} · {} · {} · {}", owner_label(provider, account, hide),
                        visible_plan.unwrap_or("Plan unknown"), window.replace('/', " · "), window_label(minutes)),
                    provenance: match (verified, plan) {
                        (true, Some(_)) => "Saved quota readings · original account and plan series",
                        (true, None) => "Saved quota readings · original account · plan unknown",
                        _ => "Earlier provider readings · account unverified",
                    },
                    minutes,
                    can_estimate: false,
                    can_historical_estimate: verified && plan.is_some() && minutes == Some(10_080) && weekly_reference(provider, &window),
                    samples,
                    points: vec![],
                    guides: vec![],
                });
            }
        }
    }
    for series in archive.recovered.into_iter().filter(|s| s.provider == provider.id()) {
        result.push(Row {
            id: id(("recovered", provider, &series.id)),
            title: series.title,
            provenance: "Recovered local readings · account unverified · receipt times",
            minutes: Some(series.minutes),
            can_estimate: !series.estimates.is_empty(),
            can_historical_estimate: false,
            samples: vec![],
            points: series.points,
            guides: series.estimates,
        });
    }
    let last = |r: &Row| r.samples.last().map(|p| p.time)
        .or_else(|| r.points.last().map(|p| p.time)).unwrap_or_default();
    result.sort_by(|a, b| last(b).total_cmp(&last(a)).then(a.id.cmp(&b.id)));
    result
}

fn estimate_inputs(state: &State, provider: Provider, device: &str) -> Option<(Ledger, Value)> {
    if device == state.device_id {
        let ledger = match provider {
            Provider::Codex => state.codex_log.codex_accounting_projection(),
            Provider::Claude => (*state.claude_log).clone(),
            _ => return None,
        };
        return Some((ledger, state.device_coverage(provider.id())));
    }
    let peer = state.peers.values().find(|peer| peer.device_id == device)?;
    let history = peer.doc.get("activity")?.get("device_day_history")?.get(provider.id())?;
    let mut ledger: Ledger = serde_json::from_value(history.clone()).ok()?;
    if provider == Provider::Codex && ledger.token_accounting_basis.as_deref() != Some("codex-input-disjoint-v1") {
        return None;
    }
    ledger.hours = peer.hours.get(provider.id())?.clone();
    Some((ledger, peer_hourly_coverage(peer, provider)?))
}

fn peer_hourly_coverage(peer: &crate::sync::Peer, provider: Provider) -> Option<Value> {
    if peer.doc["activity"]["hour_keys_inferred"] == true { return None; }
    let source = peer.coverage.get(provider.id())?;
    let generated = peer.doc.get("generated_at").and_then(crate::util::parse_timestamp)?;
    let latest = generated.min(peer.fetched_at);
    // Existing Windows publishers only send actual observed hours for eight days.
    // A longer advertised coverage range may contain inferred zeros from export.
    let cutoff = match peer.platform.as_str() {
        "windows" => ((generated - 8.0 * 86400.0) / 3600.0).ceil() * 3600.0,
        "macos" => f64::NEG_INFINITY,
        _ => return None,
    };
    let ranges = if let Some(intervals) = source.get("hourly_intervals") {
        intervals.as_array()?.iter().collect::<Vec<_>>()
    } else if source["status"] == "complete" {
        vec![source.get("hourly")?]
    } else {
        return None;
    };
    let mut clipped = Vec::new();
    for range in ranges {
        let since = range.get("since").and_then(crate::util::parse_timestamp)?;
        let through = range.get("through").and_then(crate::util::parse_timestamp)?;
        if through > latest || since > through { return None; }
        let since = since.max(cutoff);
        if since < through {
            clipped.push(json!({"since":crate::util::iso(since),"through":crate::util::iso(through)}));
        }
    }
    (!clipped.is_empty()).then_some(json!({"status":"complete","hourly_intervals":clipped}))
}

fn default_device(state: &State, provider: Provider, now: f64) -> &str {
    let Some(context) = crate::util::DayKeyer::default().context() else { return &state.device_id; };
    let local = match provider {
        Provider::Codex => &state.codex_log,
        Provider::Claude => &state.claude_log,
        _ => return &state.device_id,
    };
    let mut oldest = local.day_buckets.values()
        .filter(|bucket| bucket.context.time_zone == context.time_zone && bucket.end <= now)
        .map(|bucket| bucket.start).min_by(f64::total_cmp).unwrap_or(f64::INFINITY);
    let mut device = state.device_id.as_str();
    for peer in state.peers.values().filter(|peer| peer.hours.contains_key(provider.id())) {
        let Some(buckets) = peer.doc["activity"]["device_day_history"][provider.id()]["dayBuckets"].as_object()
            else { continue; };
        for bucket in buckets.values() {
            if bucket["context"]["timeZone"] == context.time_zone && bucket["end"].as_f64().is_some_and(|end| end <= now) {
                if let Some(start) = bucket["start"].as_f64().filter(|&start| start < oldest) {
                    oldest = start;
                    device = &peer.device_id;
                }
            }
        }
    }
    device
}

fn load_display(state: &State, now: f64) -> (Archive, Option<&'static str>) {
    match Archive::read(&path()) {
        Ok(mut archive) => {
            archive.capture(&state.burn, now);
            let (observed, estimates) = archive.counts();
            if observed + estimates <= MAX_POINTS { return (archive, CAPTURE_FAILED.load(Ordering::Relaxed).then_some(ARCHIVE_ERROR)); }
            (Archive::read(&path()).unwrap_or_default(), Some("Quota archive is full. Earlier saved readings were kept."))
        }
        Err(_) => {
            let mut current = Archive::default();
            current.capture(&state.burn, now);
            (current, Some(ARCHIVE_ERROR))
        }
    }
}

pub fn display(state: &State, request: Request) -> Result<Value, String> {
    let now = now_secs();
    let (mut archive, status, recovery_status) = if let Some(mib) = request.recover_mib {
        if !matches!(mib, 64 | 512) { return Err("Choose a 64 or 512 MiB recovery scan.".into()); }
        let _running = RECOVERY.try_lock().map_err(|_| "Quota recovery is already running.")?;
        let result = crate::quota_recovery::recover(mib << 20, now);
        let partial = result.limited || result.invalid_records > 0 || result.unreadable_files > 0;
        let count = result.series.iter().map(|s| s.points.len()).sum::<usize>();
        let report = format!("Found {count} local quota readings in {} files ({} MiB read).{} {} invalid records, {} unreadable files.",
            result.files_read, result.bytes_read >> 20, if partial { " Partial recovery." } else { "" },
            result.invalid_records, result.unreadable_files);
        let archive = update(&path(), &state.burn, result.series, now_secs(), BurnHistory::load)
            .map_err(|_| ARCHIVE_ERROR)?;
        CAPTURE_FAILED.store(false, Ordering::Relaxed);
        (archive, None, Some(report))
    } else {
        let (archive, status) = load_display(state, now);
        (archive, status, None)
    };
    archive.hide_future(now_secs());
    let (observed_count, estimate_count) = archive.counts();
    let rows = rows(archive, request.provider, state.settings.hide_emails);
    let selected = request.series_id.as_deref()
        .and_then(|id| rows.iter().find(|r| r.id == id)).or_else(|| rows.first());
    let mut devices = vec![json!({"id": state.device_id, "name": "This PC"})];
    devices.extend(state.peers.values().filter(|peer| peer.device_id != state.device_id
        && peer.hours.contains_key(request.provider.id()))
        .map(|peer| json!({"id": peer.device_id, "name": peer.name})));
    let device = request.device_id.as_deref().unwrap_or_else(|| default_device(state, request.provider, now));
    let missing_device = !devices.iter().any(|row| row["id"] == device);
    if missing_device { devices.push(json!({"id": device, "name": "Unavailable device"})); }
    let historical = selected.filter(|row| request.estimate && row.can_historical_estimate && !missing_device)
        .and_then(|row| {
            let (ledger, coverage) = estimate_inputs(state, request.provider, device)?;
            crate::quota_estimate::estimate(&row.samples, &ledger, &coverage, now)
        });
    let (points, guides) = selected.map(|row| {
        let points = if row.samples.is_empty() { row.points.clone() } else {
            row.samples.iter().map(|p| RecoveredPoint {
                time: p.time, used: p.used, reset: p.resets_at,
            }).collect()
        };
        (points, row.guides.as_slice())
    }).unwrap_or_default();
    Ok(json!({
        "rows": rows, "selectedId": selected.map(|r| &r.id), "points": points, "guides": guides,
        "observedCount": observed_count, "estimateCount": estimate_count, "status": status,
        "recoveryStatus": recovery_status, "devices": devices, "deviceId": device,
        "historicalStatus": missing_device.then_some("That token history device is unavailable. Choose another device."),
        "historical": historical
    }))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample(time: f64, account: Option<&str>, plan: Option<&str>) -> Sample {
        Sample {
            time, used: 37.0, reported_used: Some(37.0), resets_at: Some(time + 3600.0),
            account: account.map(str::to_owned), available_resets: None,
            plan: plan.map(str::to_owned), duration_min: Some(10_080),
        }
    }

    fn history(provider: &str, window: &str, points: Vec<Sample>) -> BurnHistory {
        BurnHistory {
            samples: BTreeMap::from([(provider.into(), BTreeMap::from([(window.into(), points)]))]),
            ..Default::default()
        }
    }

    #[test]
    fn imports_persisted_burn_and_keeps_older_archive_when_burn_rotates() {
        let now = 1_800_000_000.0;
        let path = app_data_dir().join(format!("quota-fixture-{}.json", uuid::Uuid::new_v4()));
        let saved = sample(now - 42.0 * 86400.0, Some("fixture@example.invalid"), Some("pro"));
        let expired = sample(now - RETENTION, None, None);
        let future = sample(now + 1.0, None, None);
        let new = sample(now, Some("fixture@example.invalid"), Some("pro"));
        let live = history("codex", "codex/primary", vec![new.clone()]);
        let stored = update(&path, &live, vec![], now, || {
            history("codex", "codex/primary", vec![saved.clone(), expired, future])
        }).unwrap();
        assert_eq!(stored.saved["codex"]["codex/primary"], vec![saved, new]);
        let durable = std::fs::read(&path).unwrap();
        assert_eq!(update(&path, &live, vec![], now, BurnHistory::default).unwrap().counts(), (2, 0));
        assert_eq!(std::fs::read(&path).unwrap(), durable);
        let newer = sample(now + 90.0, Some("fixture@example.invalid"), Some("pro"));
        let other = history("codex", "codex/primary", vec![newer.clone()]);
        assert_eq!(update(&path, &other, vec![], now + 90.0, BurnHistory::default).unwrap().counts(), (3, 0));
        let mut stale_clock = update(&path, &live, vec![], now, BurnHistory::default).unwrap();
        assert_eq!(stale_clock.saved["codex"]["codex/primary"].last(), Some(&newer));
        stale_clock.hide_future(now);
        assert_eq!(stale_clock.counts(), (2, 0));
        std::fs::write(&path, b"malformed original").unwrap();
        assert!(update(&path, &live, vec![], now, BurnHistory::default).is_err());
        assert_eq!(std::fs::read(&path).unwrap(), b"malformed original");
    }

    #[test]
    fn estimate_inputs_decode_validated_peer_wire_counts() {
        let now = crate::util::parse_timestamp_str("2026-10-24T18:00:00Z").unwrap();
        let mut keyer = crate::util::DayKeyer::with_zone(Some(jiff::tz::TimeZone::UTC));
        let mut bucket = keyer.bucket(now - 86400.0).unwrap();
        let counts = crate::activity::Counts { input: 300, cache_read: 700, output: 80, ..Default::default() };
        bucket.models.insert("fixture".into(), counts);
        let mut ledger = Ledger::default();
        ledger.days.insert(bucket.label.clone(), bucket.models.clone());
        ledger.day_buckets.insert(bucket.id(), bucket.clone());
        let projected = ledger.codex_accounting_projection();
        let doc = json!({"schema":"ai-meter.snapshot/1","generated_at":"2026-10-24T18:00:00Z",
            "device":{"id":"peer-fixture","name":"Peer fixture","platform":"macos"},
            "activity":{"day_history_version":1,"device_day_history":{"codex":crate::snapshot::day_history(&projected)},
                "device_hours":{"2026-10-24T17Z":{"codex":1080}},
                "device_coverage":{"codex":{"status":"complete","hourly":{"since":"2026-10-24T17:00:00Z","through":"2026-10-24T18:00:00Z"}}}}});
        let peer = crate::sync::Peer::from_doc(doc, now).unwrap();
        let mut state = crate::engine::test_state();
        state.peers.insert(peer.device_id.clone(), std::sync::Arc::new(peer));
        let (ledger, coverage) = estimate_inputs(&state, Provider::Codex, "peer-fixture").unwrap();
        assert_eq!(ledger.day_buckets[&bucket.id()].models["fixture"], counts);
        assert_eq!(ledger.hours["2026-10-24T17Z"], 1080);
        assert_eq!(coverage["hourly_intervals"].as_array().unwrap().len(), 1);
        let mut peer = (*state.peers["peer-fixture"]).clone();
        peer.platform = "windows".into();
        peer.coverage["codex"]["hourly"]["since"] = json!("2026-10-01T00:00:00Z");
        let clipped = peer_hourly_coverage(&peer, Provider::Codex).unwrap();
        let cutoff = crate::util::parse_timestamp(&clipped["hourly_intervals"][0]["since"]).unwrap();
        assert_eq!(cutoff, now - 8.0 * 86400.0);
        peer.coverage["codex"]["hourly"]["through"] = json!("2026-10-24T18:01:00Z");
        assert!(peer_hourly_coverage(&peer, Provider::Codex).is_none());
        peer.coverage["codex"]["hourly"]["through"] = json!("2026-10-24T18:00:00Z");
        peer.doc["activity"]["hour_keys_inferred"] = json!(true);
        assert!(peer_hourly_coverage(&peer, Provider::Codex).is_none());
    }

    #[test]
    fn archive_identity_is_plan_independent_and_ambiguous_claude_cannot_fit() {
        let now = 1_800_000_000.0;
        let mut a = Archive::default();
        let owner = "claude-owner-v1:7:accountorganization";
        a.capture(&history("claude", "claude/weekly_all", vec![
            sample(now, Some(owner), Some("team / équipe")),
            sample(now, Some(owner), Some("max")),
            sample(now, Some(owner), None),
            sample(now, Some("fixture@example.invalid"), Some("team")),
        ]), now);
        let r = rows(a, Provider::Claude, true);
        assert_eq!(r.len(), 4);
        let eligible: Vec<_> = r.iter().filter(|r| r.can_historical_estimate).collect();
        assert_eq!(eligible.len(), 2);
        assert_ne!(eligible[0].id, eligible[1].id);
        assert_eq!(eligible[0].title.split(" · ").next(), eligible[1].title.split(" · ").next());
        assert!(r.iter().all(|row| !row.title.contains('@')));
        assert!(r.iter().any(|row| row.provenance.contains("plan unknown")));
        assert!(r.iter().any(|row| row.provenance.contains("account unverified")));
    }
}
