//! Independent usage facts. Imports never enter the activity ledger, forecasts or snapshots.
//! Only validated numeric/identity metadata is persisted; credentials and raw exports are refused.
use crate::activity::{Counts, Ledger};
use crate::engine::State;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::path::Path;

pub const SCHEMA: &str = "ai-meter.usage-report/1";
pub const VIEW_SCHEMA: &str = "ai-meter.usage-tracking/1";
pub const IMPORT_LIMIT: usize = 4 << 20;
pub const CACHE_LIMIT: usize = 64 << 20;
const MAX_INTEGER: u64 = 9_007_199_254_740_991;
const PROVIDERS: &[&str] = &[
    "codex",
    "claude",
    "cursor",
    "antigravity",
    "openai_api",
    "anthropic_api",
    "gemini_api",
];

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Account {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub email: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub subject: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub plan: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub plan_class: Option<String>,
}
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Period {
    pub start: Option<f64>,
    pub end: Option<f64>,
    pub label: Option<String>,
}
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Tokens {
    pub basis: String,
    pub input: Option<u64>,
    pub output: Option<u64>,
    pub cache_read: Option<u64>,
    pub cache_write: Option<u64>,
    pub total: Option<u64>,
}
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Money {
    pub currency: String,
    pub micros: u64,
}
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Report {
    pub report_id: String,
    pub provider: String,
    pub account: Account,
    pub lane: String,
    pub source_label: String,
    pub model: Option<String>,
    pub period: Period,
    pub observed_at: f64,
    pub tokens: Option<Tokens>,
    pub reported_cost: Option<Money>,
    pub estimated_cost: Option<Money>,
    pub credits_micros: Option<u64>,
    pub attribution: String,
    pub coverage: String,
}
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Reports {
    pub schema: String,
    pub reports: Vec<Report>,
}
impl Default for Reports {
    fn default() -> Self {
        Self {
            schema: SCHEMA.into(),
            reports: vec![],
        }
    }
}

fn text_ok(value: &str, max: usize) -> bool {
    !value.trim().is_empty() && value.len() <= max && !value.chars().any(char::is_control)
}
fn optional_text(value: &Option<String>, max: usize) -> bool {
    value.as_ref().map_or(true, |s| text_ok(s, max))
}
fn time_ok(time: f64) -> bool {
    time.is_finite() && (0.0..=1e11).contains(&time)
}
fn invalid() -> String {
    "Invalid normalized usage report. Check the documented schema, quantities and metadata fields."
        .into()
}
impl Tokens {
    fn valid(&self) -> bool {
        let parts = [self.input, self.output, self.cache_read, self.cache_write];
        if parts
            .iter()
            .chain([self.total].iter())
            .flatten()
            .any(|n| *n > MAX_INTEGER)
        {
            return false;
        }
        match self.basis.as_str() {
            "provider-total" => self.total.is_some() && parts.iter().all(Option::is_none),
            "unknown" => true,
            "disjoint-v1" => {
                let sum: u64 = parts.iter().flatten().copied().sum();
                sum <= MAX_INTEGER
                    && self.total.map_or(true, |total| {
                        if parts.iter().all(Option::is_some) {
                            sum == total
                        } else {
                            sum <= total
                        }
                    })
            }
            _ => false,
        }
    }
}
impl Money {
    fn valid(&self) -> bool {
        self.micros <= MAX_INTEGER
            && self.currency.len() == 3
            && self.currency.bytes().all(|c| c.is_ascii_uppercase())
    }
}
impl Report {
    fn valid(&self) -> bool {
        let a = &self.account;
        let identity = a.email.is_some() || a.subject.is_some();
        let codex = self.provider != "codex" || (a.email.is_some() && a.subject.is_none());
        let period = match (self.period.start, self.period.end) {
            (Some(start), Some(end)) => time_ok(start) && time_ok(end) && end > start,
            (None, None) => self.period.label.as_ref().is_some_and(|s| text_ok(s, 256)),
            _ => false,
        };
        PROVIDERS.contains(&self.provider.as_str())
            && text_ok(&self.report_id, 256)
            && ["local", "cloud", "account"].contains(&self.lane.as_str())
            && text_ok(&self.source_label, 120)
            && optional_text(&self.model, 256)
            && identity
            && codex
            && optional_text(&a.email, 320)
            && optional_text(&a.subject, 256)
            && optional_text(&a.plan, 120)
            && a.plan_class
                .as_ref()
                .map_or(true, |c| ["personal", "workspace"].contains(&c.as_str()))
            && period
            && optional_text(&self.period.label, 256)
            && time_ok(self.observed_at)
            && self.tokens.as_ref().map_or(true, Tokens::valid)
            && self.reported_cost.as_ref().map_or(true, Money::valid)
            && self.estimated_cost.as_ref().map_or(true, Money::valid)
            && self.credits_micros.map_or(true, |n| n <= MAX_INTEGER)
            && ["explicit", "cloud_agent", "unallocated"].contains(&self.attribution.as_str())
            && (self.lane != "cloud" || self.attribution != "unallocated")
            && ["observed", "partial", "complete"].contains(&self.coverage.as_str())
    }
    fn account_key(&self) -> String {
        // Namespace and plan class are identity. Equal emails never bind imported and native accounts.
        format!(
            "import/{}",
            json!([
                self.provider,
                self.account.email,
                self.account.subject,
                self.account.plan_class
            ])
        )
    }
    fn key(&self) -> String {
        let period = if self.period.start.is_some() {
            json!([self.period.start, self.period.end])
        } else {
            json!(self.period.label)
        };
        json!([self.account_key(), self.lane, self.report_id, period]).to_string()
    }
}
fn validate(reports: &Reports) -> Result<(), String> {
    if reports.schema != SCHEMA {
        return Err(invalid());
    }
    let mut seen = std::collections::BTreeSet::new();
    for report in &reports.reports {
        if !report.valid() || !seen.insert(report.key()) {
            return Err(invalid());
        }
    }
    Ok(())
}
fn decode(bytes: &[u8]) -> Result<Reports, String> {
    // The typed pass also rejects duplicate and unknown fields. The bounded raw pass
    // distinguishes an absent Codex subject from an explicitly supplied null key.
    let reports: Reports = serde_json::from_slice(bytes).map_err(|_| invalid())?;
    if reports.reports.iter().any(|r| r.provider == "codex") {
        let raw: Value = serde_json::from_slice(bytes).map_err(|_| invalid())?;
        if raw["reports"].as_array().into_iter().flatten().any(|r| {
            r["provider"] == "codex"
                && r["account"]
                    .as_object()
                    .is_some_and(|a| a.contains_key("subject"))
        }) {
            return Err(invalid());
        }
    }
    Ok(reports)
}
pub fn parse_import(bytes: &[u8]) -> Result<Reports, String> {
    if bytes.len() > IMPORT_LIMIT {
        return Err("Usage import exceeds 4 MiB. Split it into smaller normalized reports.".into());
    }
    let mut reports = decode(bytes)?;
    if reports.reports.len() > 1000 {
        return Err("A usage import may contain at most 1000 reports.".into());
    }
    validate(&reports)?;
    for report in &mut reports.reports {
        if let Some(email) = &mut report.account.email {
            *email = email.trim().to_lowercase();
        }
    }
    validate(&reports)?;
    Ok(reports)
}
fn read_bounded(path: &Path, limit: usize) -> Result<Vec<u8>, String> {
    use std::io::Read;
    let file = std::fs::File::open(path).map_err(|_| {
        "Usage report file cannot be read. Check file access and retry.".to_string()
    })?;
    if file
        .metadata()
        .map_err(|_| "Usage report metadata cannot be read".to_string())?
        .len()
        > limit as u64
    {
        return Err("Usage report file exceeds its size limit; previous reports were kept.".into());
    }
    let mut bytes = Vec::new();
    file.take(limit as u64 + 1)
        .read_to_end(&mut bytes)
        .map_err(|_| "Usage report file cannot be read".to_string())?;
    if bytes.len() > limit {
        return Err("Usage report file grew beyond its size limit".into());
    }
    Ok(bytes)
}
pub fn cache_path() -> std::path::PathBuf {
    crate::util::app_data_dir().join("usage-reports-v1.json")
}
pub fn load_at(path: &Path) -> Result<Reports, String> {
    match std::fs::metadata(path) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Reports::default()),
        Err(_) => return Err("Saved usage reports are unavailable; original file kept.".into()),
        _ => {}
    }
    let reports = decode(&read_bounded(path, CACHE_LIMIT)?)
        .map_err(|_| "Saved usage reports are invalid; original file kept.".to_string())?;
    validate(&reports)?;
    Ok(reports)
}
struct CacheLock {
    _file: std::fs::File,
}
impl CacheLock {
    fn acquire(path: &Path) -> Result<Self, String> {
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent)
                .map_err(|_| "Usage report cache directory unavailable".to_string())?;
        }
        let mut options = std::fs::OpenOptions::new();
        options.read(true).write(true).create(true);
        #[cfg(windows)]
        {
            use std::os::windows::fs::OpenOptionsExt;
            options.share_mode(0);
        }
        let file = options
            .open(path.with_extension("json.lock"))
            .map_err(|_| {
                "Usage report cache is busy or unavailable; retry the import.".to_string()
            })?;
        #[cfg(unix)]
        {
            use std::os::fd::AsRawFd;
            extern "C" {
                fn flock(fd: i32, operation: i32) -> i32;
            }
            if unsafe { flock(file.as_raw_fd(), 2 | 4) } != 0 {
                return Err("Usage report cache is busy; retry the import.".into());
            }
        }
        Ok(Self { _file: file })
    }
}
struct Prepared(std::path::PathBuf);
impl Drop for Prepared {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.0);
    }
}
fn merge(saved: Reports, incoming: Reports) -> Result<Reports, String> {
    let mut reports: BTreeMap<_, _> = saved.reports.into_iter().map(|r| (r.key(), r)).collect();
    for report in incoming.reports {
        match reports.get(&report.key()) {
            Some(old) if old == &report => {},
            Some(old) if report.observed_at <= old.observed_at => return Err("Usage report conflicts with a saved report. Corrections require a newer observed_at; previous reports were kept.".into()),
            _ => { reports.insert(report.key(), report); }
        }
    }
    Ok(Reports {
        schema: SCHEMA.into(),
        reports: reports.into_values().collect(),
    })
}
pub fn import_at(input: &Path, cache: &Path) -> Result<Reports, String> {
    let incoming = parse_import(&read_bounded(input, IMPORT_LIMIT)?)?;
    let _lock = CacheLock::acquire(cache)?;
    // Latest reread under the OS lock prevents two running app instances losing accepted reports.
    let merged = merge(load_at(cache)?, incoming)?;
    let bytes = serde_json::to_vec(&merged)
        .map_err(|_| "Usage report cache could not be encoded".to_string())?;
    if bytes.len() > CACHE_LIMIT {
        return Err("Usage report cache exceeds 64 MiB; previous reports were kept.".into());
    }
    let temporary = Prepared(cache.with_extension(format!("{}.tmp", uuid::Uuid::new_v4())));
    {
        use std::io::Write;
        let mut file = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&temporary.0)
            .map_err(|_| "Usage report temporary cache could not be created".to_string())?;
        file.write_all(&bytes)
            .and_then(|_| file.sync_all())
            .map_err(|_| {
                "Usage report cache could not be written; previous reports were kept.".to_string()
            })?;
    }
    std::fs::rename(&temporary.0, cache).map_err(|_| {
        "Usage report cache could not be saved; previous reports were kept.".to_string()
    })?;
    Ok(merged)
}

fn counts(counts: &Counts) -> Value {
    json!({"basis":"disjoint-v1", "input":counts.input, "output":counts.output,
        "cache_read":counts.cache_read,"cache_write":counts.cache_write,"total":counts.total()})
}
fn imported_row(report: &Report, hide: bool) -> Value {
    let mut row = serde_json::to_value(report).unwrap_or(Value::Null);
    row["id"] = json!(format!("import/{}", report.key()));
    row["account_key"] = json!(report.account_key());
    row["account_label"] = json!(if hide {
        "Imported account"
    } else {
        report
            .account
            .email
            .as_deref()
            .or(report.account.subject.as_deref())
            .unwrap_or("Imported account")
    });
    row["origin"] = json!("import");
    row["note"] = json!("Imported claim. This report is independent; potentially overlapping reports are never added together.");
    row
}
fn native_row(
    provider: &str,
    lane: &str,
    account_key: &str,
    account_label: &str,
    account: Value,
    report_id: &str,
    period: Value,
    observed_at: Option<f64>,
    model: Option<&str>,
    tokens: Value,
    origin: &str,
    note: &str,
) -> Value {
    json!({"id":format!("{account_key}/{lane}/{report_id}"),"report_id":report_id,"provider":provider,"lane":lane,
        "account_key":account_key,"account_label":account_label,"account":account,"source_label":match origin {
            "device"=>"Device ledger", _=>"Provider account history"},"model":model,"period":period,
        "observed_at":observed_at,"tokens":tokens,"reported_cost":null,"estimated_cost":null,"credits_micros":null,
        "attribution":match lane {"cloud"=>"cloud_agent","local"=>"explicit",_=>"unallocated"},"coverage":"observed","origin":origin,"note":note})
}
fn ledger_rows(
    rows: &mut Vec<Value>,
    ledger: &Ledger,
    provider: &str,
    lane: &str,
    key: &str,
    label: &str,
    account: &Value,
    read_at: Option<f64>,
    known_tokens: bool,
    origin: &str,
    note: &str,
) {
    for (bucket_id, bucket) in &ledger.day_buckets {
        for (model, amount) in &bucket.models {
            let report_id = format!("{bucket_id}/{model}");
            rows.push(native_row(
                provider,
                lane,
                key,
                label,
                account.clone(),
                &report_id,
                json!({"start":bucket.start,"end":bucket.end,"label":bucket.label}),
                read_at,
                (model != "unknown").then_some(model.as_str()),
                if known_tokens {
                    counts(amount)
                } else {
                    Value::Null
                },
                origin,
                note,
            ));
        }
    }
}
fn cost_rows(
    rows: &mut Vec<Value>,
    ledger: &Ledger,
    lane: &str,
    key: &str,
    label: &str,
    account: &Value,
    read_at: Option<f64>,
) {
    for (id, bucket) in &ledger.day_buckets {
        let known = bucket.models.get("reported");
        let missing = bucket.models.get("missing").map_or(0, |c| c.requests);
        let mut row=native_row("cursor",lane,key,label,account.clone(),&format!("charges/{id}"),
            json!({"start":bucket.start,"end":bucket.end,"label":bucket.label}),read_at,None,Value::Null,"provider",
            "Provider-reported charges only; independent of token quantities and estimates. Missing event charges remain unknown.");
        if let Some(cost) = known.filter(|c| c.requests > 0) {
            let micros = (cost.cents * 10000.0).round();
            if micros.is_finite() && micros >= 0.0 && micros <= MAX_INTEGER as f64 {
                row["reported_cost"] = json!({"currency":"USD","micros":micros as u64});
            }
        }
        row["coverage"] = json!(if missing > 0 { "partial" } else { "observed" });
        rows.push(row);
    }
}
/// Peer day buckets have already passed the snapshot's civil-boundary/count validation.
/// Keep every producing device separate and never substitute snapshot generation for source read time.
fn peer_rows(rows: &mut Vec<Value>, state: &State) {
    for (index, peer) in state.peers.values().enumerate() {
        for provider in ["claude", "codex"] {
            let Some(history) = peer
                .doc
                .pointer(&format!("/activity/device_day_history/{provider}"))
            else {
                continue;
            };
            let known = history["tokenAccountingBasis"] != "codex-accounting-unknown";
            let read_at = peer
                .doc
                .pointer(&format!(
                    "/activity/device_day_coverage/{provider}/daily/through"
                ))
                .and_then(crate::util::parse_timestamp);
            let key = format!("device/{}/{provider}/unassigned", peer.device_id);
            for (id, bucket) in history["dayBuckets"].as_object().into_iter().flatten() {
                for (model, amount) in bucket["models"].as_object().into_iter().flatten() {
                    let values: Option<Vec<u64>> = ["input", "output", "cacheRead", "cacheWrite"]
                        .iter()
                        .map(|field| amount[*field].as_u64().filter(|n| *n <= MAX_INTEGER))
                        .collect();
                    let tokens = if known {
                        values.and_then(|n| {
                        let total=n.iter().sum::<u64>();
                        (total<=MAX_INTEGER).then(||json!({"basis":"disjoint-v1","input":n[0],"output":n[1],"cache_read":n[2],"cache_write":n[3],"total":total}))
                    }).unwrap_or(Value::Null)
                    } else {
                        Value::Null
                    };
                    let mut row=native_row(provider,"local",&key,"Unassigned account",json!({}),&format!("{id}/{model}"),
                        json!({"start":bucket["start"],"end":bucket["end"],"label":bucket["label"]}),read_at,
                        (model!="unknown").then_some(model.as_str()),tokens,"device",
                        "Recorded on another device; account ownership is unassigned. Device sources are independent and may overlap other reports.");
                    row["source_label"] = json!(format!("Peer device {} ledger", index + 1));
                    rows.push(row);
                }
            }
        }
    }
}
fn status(provider: &str, lane: &str, state: &str, reason: &str) -> Value {
    json!({"provider":provider,"lane":lane,"state":state,"reason":reason})
}
pub fn view(state: &State) -> Value {
    let hide = state.settings.hide_emails;
    let mut rows: Vec<_> = state
        .usage_reports
        .reports
        .iter()
        .map(|r| imported_row(r, hide))
        .collect();
    let mut statuses = Vec::new();
    for (provider, ledger) in [("claude", &state.claude_log), ("codex", &state.codex_log)] {
        let read_at = state
            .scan_stats
            .get(provider)
            .and_then(|s| s.coverage_through);
        let key = format!("device/{}/{provider}/unassigned", state.device_id);
        let known_tokens =
            ledger.token_accounting_basis.as_deref() != Some("codex-accounting-unknown");
        ledger_rows(&mut rows,ledger,provider,"local",&key,"Unassigned account",&json!({}),read_at,known_tokens,"device",
            "Recorded on this device; account ownership is unassigned. Original unresolved evidence remains in retained observations.");
        statuses.push(status(
            provider,
            "local",
            if state.activity_errors.contains_key(provider) {
                "unavailable"
            } else if state.scanned.contains(provider) {
                "observed"
            } else {
                "unconfigured"
            },
            "Device observations only; missing intervals and account ownership remain unknown.",
        ));
    }
    peer_rows(&mut rows, state);
    for account in &state.accounts.accounts {
        let Some(usage) = &account.token_usage else {
            continue;
        };
        let key = format!("native/codex/{}", account.id());
        let label = if hide {
            format!(
                "Codex account · {}",
                account.account_type.as_deref().unwrap_or("Unclassified")
            )
        } else {
            format!(
                "{} · {}",
                account.email,
                account.account_type.as_deref().unwrap_or("Unclassified")
            )
        };
        let identity =
            json!({"email":account.email,"plan":account.plan,"plan_class":account.account_type});
        for (day, total) in &usage.daily {
            rows.push(native_row("codex","account",&key,&label,identity.clone(),&format!("day/{day}"),json!({"label":day}),None,None,
                json!({"basis":"provider-total","total":total}),"provider","Provider date label; absolute boundaries, timezone and token-history read time are unspecified. Independent of device logs."));
        }
        if let Some(total) = usage.lifetime_tokens {
            rows.push(native_row("codex","account",&key,&label,identity,"lifetime",json!({"label":"Lifetime"}),None,None,
                json!({"basis":"provider-total","total":total}),"provider","Lifetime and dated reports overlap; never add them. Token-history read time was not retained separately."));
        }
    }
    statuses.push(status(
        "codex",
        "account",
        if state.activity_errors.contains_key("codex-history") {
            "unavailable"
        } else if state
            .accounts
            .accounts
            .iter()
            .any(|a| a.token_usage.is_some())
        {
            "observed"
        } else {
            "unconfigured"
        },
        "Each saved account and plan class is independent; provider dates have unspecified bounds.",
    ));
    let cursor_labels = crate::view::quota_labels(state, None);
    for (subject, account) in &state.cursor_activity_accounts.accounts {
        let owner = crate::model::QuotaIdentity::Cursor(subject.clone());
        let key = crate::view::quota_display_id(&owner);
        let label = &cursor_labels[&owner];
        let identity = json!({});
        ledger_rows(&mut rows,&account.ledger,"cursor","account",&key,label,&identity,account.fetched_through,
            account.token_fields_complete==Some(true),"provider","Owned dashboard events across surfaces; missing execution markers are unallocated. Token fields absent in the source remain unknown.");
        cost_rows(
            &mut rows,
            &account.reported_cost,
            "account",
            &key,
            label,
            &identity,
            account.fetched_through,
        );
        if let (Some(cloud), Some(start), Some(end)) = (
            account
                .cloud_ledger
                .as_ref()
                .filter(|_| account.valid_cloud_subset()),
            account.cloud_classified_since,
            account.fetched_through,
        ) {
            let first = rows.len();
            ledger_rows(&mut rows,cloud,"cursor","cloud",&key,label,&identity,Some(end),account.cloud_token_fields_complete==Some(true),"provider",
                "Explicit cloudAgentId subset of this account's dashboard events. Physical hosting may be unknown or self-hosted; never add this subset to account totals.");
            if let Some(cost) = &account.cloud_reported_cost {
                cost_rows(&mut rows, cost, "cloud", &key, label, &identity, Some(end));
            }
            if first == rows.len() {
                let has_evidence = crate::cursor::cloud_ledger_has_evidence(cloud)
                    || account
                        .cloud_reported_cost
                        .as_ref()
                        .is_some_and(crate::cursor::cloud_ledger_has_evidence);
                let (tokens, note) = if has_evidence {
                    (Value::Null,"Retained cloud evidence has no qualified day rows. Raw, overlapping and recent-only observations remain excluded; usage is unknown, not zero.")
                } else {
                    (json!({"basis":"provider-total","total":0}),"No explicitly marked cloud-agent events in this captured interval. Unmarked remote execution remains unknown.")
                };
                let mut row = native_row(
                    "cursor",
                    "cloud",
                    &key,
                    label,
                    identity.clone(),
                    "marked-subset",
                    json!({"start":start,"end":end}),
                    Some(end),
                    None,
                    tokens,
                    "provider",
                    note,
                );
                row["coverage"] = json!("partial");
                rows.push(row);
            }
            if let Some(earlier) = account.covered_since.filter(|earlier| *earlier < start) {
                let mut row=native_row("cursor","cloud",&key,label,identity.clone(),"earlier-attribution-unknown",
                    json!({"start":earlier,"end":start}),Some(end),None,Value::Null,"provider",
                    "Earlier retained account events have unknown execution attribution. Explicit cloud classification covers only the later fetched interval.");
                row["coverage"] = json!("partial");
                row["attribution"] = json!("unallocated");
                rows.push(row);
            }
        } else {
            let mut row=native_row("cursor","cloud",&key,label,identity,"attribution-unknown",json!({"label":"Saved account history"}),account.fetched_through,None,
                Value::Null,"provider","Saved history predates cloud classification. Refresh this account to backfill explicit attribution; unknown is not zero.");
            row["coverage"] = json!("partial");
            rows.push(row);
        }
    }
    let cursor_known = state
        .cursor_activity_accounts
        .accounts
        .values()
        .any(|a| a.cloud_classified_since.is_some());
    let cursor_failed = state.activity_errors.contains_key("cursor")
        || state.activity_errors.contains_key("cursor-storage");
    statuses.push(status("cursor","cloud",if cursor_failed{"unavailable"}else if cursor_known{"partial"}else{"unconfigured"},"Explicit cloudAgentId only; this subset cannot measure unmarked remote execution or prove physical hosting."));
    statuses.push(status(
        "cursor",
        "account",
        if cursor_failed {
            "unavailable"
        } else if state.cursor_activity_accounts.accounts.is_empty() {
            "unconfigured"
        } else {
            "observed"
        },
        "Saved owned dashboard histories remain independent per captured account.",
    ));
    for (provider, lane) in [
        ("cursor", "local"),
        ("antigravity", "local"),
        ("antigravity", "cloud"),
        ("antigravity", "account"),
        ("claude", "cloud"),
        ("claude", "account"),
        ("codex", "cloud"),
    ] {
        statuses.push(status(provider,lane,"unsupported","Automatic token history for this source is unsupported. Import explicit normalized metadata to display an independent report."));
    }
    for provider in ["openai_api", "anthropic_api", "gemini_api"] {
        for lane in ["local", "cloud", "account"] {
            statuses.push(status(provider,lane,"unconfigured","Import your own normalized provider or runner metadata. API billing and consumer subscriptions remain separate."));
        }
    }
    let warning=state.usage_tracking_warning.clone().or_else(|| (!state.activity_errors.is_empty()).then(||
        "Some automatic usage sources could not be read or saved. Previous accepted observations remain visible; missing coverage stays unknown.".to_string()));
    json!({"schema":VIEW_SCHEMA,"rows":rows,"statuses":statuses,"warning":warning})
}

/// Lightweight availability stub embedded in `activity_view`; full rows load lazily via `get_usage_tracking`.
pub fn stub_view(state: &State) -> Value {
    let warning = state.usage_tracking_warning.clone().or_else(|| (!state.activity_errors.is_empty()).then(||
        "Some automatic usage sources could not be read or saved. Previous accepted observations remain visible; missing coverage stays unknown.".to_string()));
    json!({"schema":VIEW_SCHEMA,"stub":true,"warning":warning})
}

#[cfg(test)]
mod tests {
    use super::*;
    fn fixture() -> Value {
        json!({"schema":SCHEMA,"reports":[{"report_id":"synthetic-1","provider":"claude",
            "account":{"email":"person@example.test"},"lane":"cloud","source_label":"Runner export",
            "period":{"start":100,"end":200},"observed_at":210,"attribution":"explicit","coverage":"partial",
            "tokens":{"basis":"disjoint-v1","input":100,"output":10,"cache_read":20,"cache_write":5,"total":135},
            "reported_cost":{"currency":"USD","micros":0},"estimated_cost":{"currency":"EUR","micros":20},"credits_micros":7}]})
    }
    fn parse(value: &Value) -> Result<Reports, String> {
        parse_import(&serde_json::to_vec(value).unwrap())
    }
    fn temporary() -> std::path::PathBuf {
        let path = std::env::temp_dir().join(format!("usage-report-test-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir(&path).unwrap();
        path
    }
    #[test]
    fn all_providers_and_api_identities_keep_independent_namespaces_and_metrics() {
        for provider in PROVIDERS {
            let mut value = fixture();
            value["reports"][0]["provider"] = json!(provider);
            let reports = parse(&value).unwrap();
            let row = imported_row(&reports.reports[0], false);
            assert!(row["account_key"].as_str().unwrap().starts_with("import/"));
            assert_eq!(row["reported_cost"]["micros"], 0);
            assert_eq!(row["estimated_cost"]["currency"], "EUR");
            assert_eq!(row["credits_micros"], 7);
            assert_eq!(
                imported_row(&reports.reports[0], true)["account_label"],
                "Imported account"
            );
            assert_eq!(
                row["model"],
                Value::Null,
                "missing models never acquire a blended price"
            );
        }
    }
    #[test]
    fn strict_schema_refuses_raw_exports_credentials_bad_counts_and_periods() {
        for field in [
            "prompt",
            "messages",
            "access_token",
            "workspace",
            "organization",
        ] {
            let mut value = fixture();
            value["reports"][0][field] = json!("refused");
            assert!(parse(&value).is_err());
            let mut value = fixture();
            value["reports"][0]["account"][field] = json!("refused");
            assert!(parse(&value).is_err());
        }
        for bad in [json!(-1), json!(1.5), json!(MAX_INTEGER + 1), json!("20")] {
            let mut value = fixture();
            value["reports"][0]["tokens"]["input"] = bad;
            assert!(parse(&value).is_err());
        }
        for (field, bad) in [
            ("source_label", json!("bad\nmetadata")),
            ("report_id", json!("x".repeat(257))),
            ("attribution", json!("unallocated")),
            ("observed_at", json!(-1)),
        ] {
            let mut value = fixture();
            value["reports"][0][field] = bad;
            assert!(parse(&value).is_err());
        }
        let mut value = fixture();
        value["reports"][0]["tokens"]["total"] = json!(134);
        assert!(parse(&value).is_err());
        let mut value = fixture();
        value["reports"][0]["period"] = json!({"start":100});
        assert!(parse(&value).is_err());
        let mut value = fixture();
        value["reports"][0]["period"] = json!({"start":200,"end":100});
        assert!(parse(&value).is_err());
        let mut value = fixture();
        value["reports"][0]["account"]["email"] = json!("\nperson@example.test");
        assert!(parse(&value).is_err());
    }
    #[test]
    fn missing_is_not_zero_partial_counts_and_unknown_periods_survive() {
        let mut value = fixture();
        let report = &mut value["reports"][0];
        report["tokens"] = json!({"basis":"disjoint-v1","input":0});
        report["period"] = json!({"label":"Provider date without a timezone"});
        report["reported_cost"] = Value::Null;
        let reports = parse(&value).unwrap();
        let tokens = reports.reports[0].tokens.as_ref().unwrap();
        assert_eq!(tokens.input, Some(0));
        assert_eq!(tokens.total, None);
        assert_eq!(tokens.output, None);
        assert_eq!(reports.reports[0].period.start, None);
        assert_eq!(reports.reports[0].reported_cost, None);
        value["reports"][0]["tokens"] = Value::Null;
        assert_eq!(parse(&value).unwrap().reports[0].tokens, None);
    }
    #[test]
    fn duplicate_correction_and_overlapping_reports_are_transactional() {
        let first = parse(&fixture()).unwrap();
        let saved = merge(Reports::default(), first.clone()).unwrap();
        assert_eq!(merge(saved.clone(), first.clone()).unwrap(), saved);
        let mut changed = fixture();
        changed["reports"][0]["source_label"] = json!("Correction");
        assert!(merge(saved.clone(), parse(&changed).unwrap()).is_err());
        changed["reports"][0]["observed_at"] = json!(209);
        assert!(merge(saved.clone(), parse(&changed).unwrap()).is_err());
        changed["reports"][0]["observed_at"] = json!(211);
        let corrected = merge(saved.clone(), parse(&changed).unwrap()).unwrap();
        assert_eq!(corrected.reports.len(), 1);
        let mut other = fixture();
        other["reports"][0]["report_id"] = json!("overlapping");
        assert_eq!(
            merge(corrected, parse(&other).unwrap())
                .unwrap()
                .reports
                .len(),
            2
        );
        let mut duplicate = fixture();
        let row = duplicate["reports"][0].clone();
        duplicate["reports"].as_array_mut().unwrap().push(row);
        assert!(parse(&duplicate).is_err());
        let mut label = fixture();
        label["reports"][0]["period"]["label"] = json!("Display-only label");
        assert!(
            merge(saved, parse(&label).unwrap()).is_err(),
            "changing display label cannot bypass report identity"
        );
    }
    #[test]
    fn codex_plan_classes_and_imported_ownership_never_bind_native_logins() {
        let mut personal = fixture();
        personal["reports"][0]["provider"] = json!("codex");
        personal["reports"][0]["account"]["plan_class"] = json!("personal");
        let mut workspace = personal.clone();
        workspace["reports"][0]["account"]["plan_class"] = json!("workspace");
        let merged = merge(parse(&personal).unwrap(), parse(&workspace).unwrap()).unwrap();
        assert_eq!(merged.reports.len(), 2);
        assert_ne!(
            merged.reports[0].account_key(),
            merged.reports[1].account_key()
        );
        let encoded = serde_json::to_value(&merged).unwrap();
        assert!(encoded["reports"]
            .as_array()
            .unwrap()
            .iter()
            .all(|r| r["account"].get("subject").is_none()));
        personal["reports"][0]["account"]["subject"] = Value::Null;
        assert!(parse(&personal).is_err());
        personal["reports"][0]["account"]["subject"] = json!("opaque-id");
        assert!(parse(&personal).is_err());
        let mut cursor = fixture();
        cursor["reports"][0]["provider"] = json!("cursor");
        cursor["reports"][0]["account"] = json!({"subject":"opaque-id"});
        assert!(parse(&cursor).is_ok());
    }
    #[test]
    fn import_limits_os_lock_latest_reread_and_invalid_cache_preserve_prior_bytes() {
        let dir = temporary();
        let input = dir.join("input.json");
        let cache = dir.join("cache.json");
        std::fs::write(&input, serde_json::to_vec(&fixture()).unwrap()).unwrap();
        let initial = import_at(&input, &cache).unwrap();
        let original = std::fs::read(&cache).unwrap();
        let lock = CacheLock::acquire(&cache).unwrap();
        assert!(import_at(&input, &cache).is_err());
        drop(lock);
        assert_eq!(std::fs::read(&cache).unwrap(), original);
        let mut other = fixture();
        other["reports"][0]["report_id"] = json!("second");
        std::fs::write(&input, serde_json::to_vec(&other).unwrap()).unwrap();
        let merged = import_at(&input, &cache).unwrap();
        assert_eq!(merged.reports.len(), 2);
        assert_ne!(merged, initial);
        let saved = std::fs::read(&cache).unwrap();
        std::fs::write(&input, b"{\"messages\":[]}").unwrap();
        assert!(import_at(&input, &cache).is_err());
        assert_eq!(std::fs::read(&cache).unwrap(), saved);
        assert!(parse_import(&vec![b' '; IMPORT_LIMIT + 1]).is_err());
        let mut over = fixture();
        over["reports"] = json!(vec![over["reports"][0].clone(); 1001]);
        assert!(parse(&over).is_err());
        std::fs::write(&cache, b"malformed retained source").unwrap();
        std::fs::write(&input, serde_json::to_vec(&fixture()).unwrap()).unwrap();
        assert!(import_at(&input, &cache).is_err());
        assert_eq!(std::fs::read(&cache).unwrap(), b"malformed retained source");
        let file = std::fs::File::create(&cache).unwrap();
        file.set_len(CACHE_LIMIT as u64 + 1).unwrap();
        drop(file);
        assert!(import_at(&input, &cache).is_err());
        assert_eq!(
            std::fs::metadata(&cache).unwrap().len(),
            CACHE_LIMIT as u64 + 1
        );
        std::fs::remove_dir_all(dir).unwrap();
    }
    #[cfg(unix)]
    #[test]
    fn actual_failed_write_keeps_previous_saved_reports() {
        use std::os::unix::fs::PermissionsExt;
        let dir = temporary();
        let input = dir.join("input.json");
        let inner = dir.join("readonly");
        std::fs::create_dir(&inner).unwrap();
        let cache = inner.join("cache.json");
        std::fs::write(&input, serde_json::to_vec(&fixture()).unwrap()).unwrap();
        import_at(&input, &cache).unwrap();
        let original = std::fs::read(&cache).unwrap();
        std::fs::set_permissions(&inner, std::fs::Permissions::from_mode(0o555)).unwrap();
        let failed = import_at(&input, &cache);
        std::fs::set_permissions(&inner, std::fs::Permissions::from_mode(0o755)).unwrap();
        assert!(failed.is_err());
        assert_eq!(std::fs::read(&cache).unwrap(), original);
        std::fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn native_lanes_remain_separate_and_new_identities_do_not_export() {
        let mut state = crate::engine::test_state();
        let at = 1_800_000_000.0;
        let ledger = |n| {
            let mut l = Ledger::default();
            l.record(
                &mut crate::util::DayKeyer::default(),
                at,
                "synthetic",
                &Counts {
                    input: n,
                    ..Default::default()
                },
                None,
                0.0,
                0.0,
            );
            l
        };
        state.claude_log = std::sync::Arc::new(ledger(100));
        state.scanned.insert("claude");
        let subject = "private-issuer|synthetic-account-tail";
        let account = crate::cursor::ActivityAccount {
            subject: subject.into(),
            ledger: ledger(160),
            cloud_ledger: Some(ledger(40)),
            cloud_reported_cost: Some(Ledger::default()),
            cloud_classified_since: Some(at - 86400.0),
            fetched_through: Some(at),
            covered_since: Some(at - 86400.0),
            token_fields_complete: Some(true),
            cloud_token_fields_complete: Some(true),
            ..Default::default()
        };
        state.cursor_activity_accounts = std::sync::Arc::new(crate::cursor::ActivityAccounts {
            version: 1,
            accounts: [(account.subject.clone(), account)].into(),
            last_selected_subject: Some(subject.into()),
        });
        state.usage_reports = std::sync::Arc::new(parse(&fixture()).unwrap());
        let result = view(&state);
        let rows = result["rows"].as_array().unwrap();
        assert!(rows
            .iter()
            .any(|r| r["lane"] == "local" && r["tokens"]["total"] == 100));
        assert!(rows
            .iter()
            .any(|r| r["lane"] == "cloud" && r["tokens"]["total"] == 40));
        assert!(rows
            .iter()
            .any(|r| r["lane"] == "account" && r["tokens"]["total"] == 160));
        assert!(!rows.iter().any(|r| r["tokens"]["total"] == 300));
        let activity = crate::view::activity_view(&state);
        let key = activity["cursor_activity_owner"].as_str().unwrap();
        let cursor_rows = |doc: &Value| doc["rows"].as_array().unwrap().iter()
            .filter(|row| row["provider"] == "cursor").cloned().collect::<Vec<_>>();
        let unmasked = cursor_rows(&result);
        assert_eq!(unmasked.len(), 2);
        assert!(!result.to_string().contains(subject));
        for row in &unmasked {
            assert_eq!(row["account_key"], key);
            assert_eq!(row["account"], json!({}));
            assert_eq!(row["account_label"], activity["cursor_owned_histories"][key]["label"]);
        }
        let snapshot = state.snapshot_body(at).to_string();
        assert!(!snapshot.contains("synthetic-1"));
        assert!(!snapshot.contains("person@example.test"));
        assert!(!snapshot.contains(subject) && !snapshot.contains(key));
        state.settings.hide_emails = true;
        let masked = view(&state);
        assert!(!masked.to_string().contains(subject) && !masked.to_string().contains("count-tail"));
        for (before, after) in unmasked.iter().zip(cursor_rows(&masked)) {
            assert_eq!(before["id"], after["id"]);
            assert_eq!(after["account_key"], key);
            assert_eq!(after["account_label"], "Cursor account 1");
        }
    }
    #[test]
    fn earlier_cloud_gap_and_unknown_local_basis_remain_unknown() {
        let mut state = crate::engine::test_state();
        let at = 1_800_000_000.0;
        let mut ledger = Ledger::default();
        ledger.record(
            &mut crate::util::DayKeyer::default(),
            at,
            "synthetic",
            &Counts {
                input: 100,
                ..Default::default()
            },
            None,
            0.0,
            0.0,
        );
        ledger.token_accounting_basis = Some("codex-accounting-unknown".into());
        state.codex_log = std::sync::Arc::new(ledger);
        let account = crate::cursor::ActivityAccount {
            subject: "history".into(),
            covered_since: Some(100.0),
            cloud_classified_since: Some(200.0),
            fetched_through: Some(300.0),
            cloud_ledger: Some(Ledger::default()),
            cloud_reported_cost: Some(Ledger::default()),
            token_fields_complete: Some(true),
            cloud_token_fields_complete: Some(true),
            ..Default::default()
        };
        state.cursor_activity_accounts = std::sync::Arc::new(crate::cursor::ActivityAccounts {
            version: 1,
            accounts: [("history".into(), account)].into(),
            last_selected_subject: Some("history".into()),
        });
        let result = view(&state);
        let rows = result["rows"].as_array().unwrap();
        assert!(rows
            .iter()
            .any(|r| r["lane"] == "local" && r["provider"] == "codex" && r["tokens"].is_null()));
        let gap = rows
            .iter()
            .find(|r| r["report_id"] == "earlier-attribution-unknown")
            .unwrap();
        assert_eq!(gap["period"], json!({"start":100.0,"end":200.0}));
        assert!(gap["tokens"].is_null());
        assert!(rows.iter().any(|r| r["lane"] == "cloud"
            && r["period"]["start"] == 200.0
            && r["tokens"]["total"] == 0));
    }
    #[test]
    fn peer_device_qualified_buckets_stay_separate_and_use_source_read_time() {
        let mut state = crate::engine::test_state();
        let at = 1_800_000_000.0;
        for (id, total) in [("device-a", 100), ("device-b", 100)] {
            let mut producer = crate::engine::test_state();
            producer.device_id = id.into();
            let mut ledger = Ledger::default();
            ledger.record(
                &mut crate::util::DayKeyer::default(),
                at,
                "synthetic",
                &Counts {
                    input: total,
                    ..Default::default()
                },
                None,
                0.0,
                0.0,
            );
            producer.claude_log = std::sync::Arc::new(ledger);
            producer.scanned.insert("claude");
            let peer = crate::sync::Peer::from_doc(producer.snapshot_body(at), at + 10.0).unwrap();
            state.peers.insert(id.into(), std::sync::Arc::new(peer));
        }
        let result = view(&state);
        let rows = result["rows"].as_array().unwrap();
        assert_eq!(rows.len(), 2);
        assert_ne!(rows[0]["account_key"], rows[1]["account_key"]);
        assert!(rows.iter().all(|r| r["account"] == json!({})
            && r["tokens"]["total"] == 100
            && r["observed_at"].is_null()));
    }
    #[test]
    fn same_imported_account_three_lanes_are_three_independent_facts() {
        let mut state = crate::engine::test_state();
        let mut value = fixture();
        let mut reports = Vec::new();
        for (lane, total) in [("local", 100), ("cloud", 40), ("account", 160)] {
            let mut report = value["reports"][0].clone();
            report["lane"] = json!(lane);
            report["tokens"] = json!({"basis":"provider-total","total":total});
            reports.push(report);
        }
        value["reports"] = json!(reports);
        state.usage_reports = std::sync::Arc::new(parse(&value).unwrap());
        let result = view(&state);
        let rows = result["rows"].as_array().unwrap();
        assert_eq!(rows.len(), 3);
        assert!(rows
            .windows(2)
            .all(|pair| pair[0]["account_key"] == pair[1]["account_key"]));
        assert_eq!(
            rows.iter()
                .map(|r| r["tokens"]["total"].as_i64().unwrap())
                .collect::<Vec<_>>(),
            vec![100, 40, 160]
        );
        assert!(result.get("total").is_none());
    }
    #[test]
    fn failed_codex_history_keeps_saved_totals_with_unknown_read_time() {
        let mut state = crate::engine::test_state();
        let account=serde_json::from_value(json!({"email":"person@example.test","plan":"Pro","account_type":"personal",
            "entries":[],"available_reset_count":null,"updated_at":999,"token_usage":{"daily":{"Provider date":50},
            "lifetime_tokens":null,"peak_daily_tokens":null,"current_streak_days":null,"longest_streak_days":null,"longest_turn_seconds":null}})).unwrap();
        state.accounts = std::sync::Arc::new(crate::activity::AccountCache::from_accounts(vec![account]));
        state
            .activity_errors
            .insert("codex-history", "Synthetic source failure".into());
        let result = view(&state);
        let row = &result["rows"][0];
        assert_eq!(row["tokens"]["total"], 50);
        assert!(row["observed_at"].is_null());
        assert!(row["account_label"].as_str().unwrap().contains("personal"));
        assert!(result["statuses"]
            .as_array()
            .unwrap()
            .iter()
            .any(|s| s["provider"] == "codex"
                && s["lane"] == "account"
                && s["state"] == "unavailable"));
        let local = native_row(
            "claude",
            "local",
            "device",
            "Unassigned account",
            json!({}),
            "row",
            json!({"label":"Recorded"}),
            None,
            None,
            Value::Null,
            "device",
            "Account is unassigned.",
        );
        assert_eq!(local["attribution"], "explicit");
        assert_eq!(local["account"], json!({}));
    }
    #[test]
    fn excluded_only_cloud_histories_and_uncovered_intervals_never_render_as_zero() {
        let now = 1_800_000_000.0;
        let mut observed = Ledger::default();
        observed.record(
            &mut crate::util::DayKeyer::default(),
            now - 300.0,
            "synthetic",
            &Counts {
                input: 20,
                requests: 1,
                ..Default::default()
            },
            None,
            0.0,
            0.0,
        );
        let mut overlap = Ledger::default();
        overlap.overlapping_day_buckets = observed.day_buckets.clone();
        let mut raw = Ledger::default();
        raw.add(
            "undated",
            "synthetic",
            &Counts {
                input: 20,
                ..Default::default()
            },
        );
        let mut legacy = Ledger::default();
        legacy.overlapping_legacy_days = raw.days.clone();
        let mut recent = Ledger::default();
        recent
            .hours
            .insert(crate::util::utc_hour_key(now - 300.0), 20);
        for evidence in [overlap, raw, legacy, recent] {
            let mut state = crate::engine::test_state();
            let account = crate::cursor::ActivityAccount {
                subject: "A".into(),
                ledger: evidence.clone(),
                cloud_ledger: Some(evidence),
                cloud_reported_cost: Some(Ledger::default()),
                cloud_classified_since: Some(now - 86400.0),
                covered_since: Some(now - 86400.0),
                fetched_through: Some(now),
                token_fields_complete: Some(true),
                cloud_token_fields_complete: Some(true),
                ..Default::default()
            };
            let accounts = crate::cursor::ActivityAccounts {
                version: 1,
                accounts: [("A".into(), account)].into(),
                last_selected_subject: Some("A".into()),
            };
            assert!(accounts.valid());
            state.cursor_activity_accounts = std::sync::Arc::new(accounts);
            let wire = view(&state);
            let rows: Vec<_> = wire["rows"]
                .as_array()
                .unwrap()
                .iter()
                .filter(|r| r["lane"] == "cloud")
                .collect();
            assert!(!rows.is_empty());
            assert!(
                rows.iter().all(|r| r["tokens"].is_null()),
                "excluded evidence is neither a primary total nor proof of zero"
            );
        }
        let mut state = crate::engine::test_state();
        let account = crate::cursor::ActivityAccount {
            subject: "invalid".into(),
            cloud_ledger: Some(Ledger::default()),
            cloud_reported_cost: Some(Ledger::default()),
            covered_since: Some(100.0),
            cloud_classified_since: Some(0.0),
            fetched_through: Some(200.0),
            token_fields_complete: Some(true),
            cloud_token_fields_complete: Some(true),
            ..Default::default()
        };
        state.cursor_activity_accounts = std::sync::Arc::new(crate::cursor::ActivityAccounts {
            version: 1,
            accounts: [("invalid".into(), account)].into(),
            last_selected_subject: Some("invalid".into()),
        });
        assert!(!state.cursor_activity_accounts.valid());
        let wire = view(&state);
        assert!(wire["rows"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|r| r["lane"] == "cloud")
            .all(|r| r["tokens"].is_null()));
    }
    #[test]
    fn legacy_cursor_classification_stays_unknown_not_zero() {
        let mut state = crate::engine::test_state();
        let account = crate::cursor::ActivityAccount {
            subject: "legacy".into(),
            fetched_through: Some(500.0),
            ..Default::default()
        };
        state.cursor_activity_accounts = std::sync::Arc::new(crate::cursor::ActivityAccounts {
            version: 1,
            accounts: [("legacy".into(), account)].into(),
            last_selected_subject: Some("legacy".into()),
        });
        let result = view(&state);
        let row = result["rows"]
            .as_array()
            .unwrap()
            .iter()
            .find(|r| r["lane"] == "cloud")
            .unwrap();
        assert!(row["tokens"].is_null());
        assert_eq!(row["coverage"], "partial");
    }
}
