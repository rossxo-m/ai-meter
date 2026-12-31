//! Cursor plan usage with the Cursor app's own sign-in (the session its dashboard uses), read from
//! `%APPDATA%\Cursor\User\globalStorage\state.vscdb`. The token stays in memory for one request.

use crate::activity::{Counts, Ledger};
use crate::calibration::cursor::{self as calibration, CursorCollector};
use crate::http;
use crate::model::{plan_label, Detail, Entry, Fix, PromoKind, Promotion, Provider, QuotaIdentity, ReadError, UsageReport, Window};
use crate::util::{json_number, json_number_or_string, now_secs, parse_timestamp, roaming_app_data, DayKeyer};
use serde_json::{json, Value};
use std::borrow::Cow;
use std::path::PathBuf;

pub const SUMMARY: &str = "https://cursor.com/api/usage-summary";
pub const EVENTS: &str = "https://cursor.com/api/dashboard/get-filtered-usage-events";
pub const DASHBOARD: &str = "https://cursor.com/dashboard?tab=usage";

#[derive(Clone, PartialEq)]
pub struct Session {
    pub subject: String,
    access_token: String,
    user_id: String,
    pub expires_at: Option<f64>,
}

pub fn database_path() -> PathBuf {
    roaming_app_data().join("Cursor").join("User").join("globalStorage").join("state.vscdb")
}

fn not_signed_in() -> ReadError {
    ReadError::new("Sign in to the Cursor app to read plan usage.").with_fix(Fix::OpenApp("Cursor".into()))
}

fn login_expired() -> ReadError {
    ReadError { login_expired: true, ..ReadError::new("Cursor sign-in expired. Open Cursor to renew it, then refresh.")
        .with_fix(Fix::OpenApp("Cursor".into())) }
}

pub(crate) fn login_changed() -> ReadError {
    ReadError { login_expired: true, ..ReadError::new("Cursor sign-in changed or could not be verified. Refresh to read the current account.")
        .with_fix(Fix::OpenApp("Cursor".into())) }
}

impl Session {
    /// The dashboard cookie is `<user id>::<access token>`; the user id is the JWT subject's last part.
    fn cookie(&self) -> String {
        format!("WorkosCursorSessionToken={}%3A%3A{}", self.user_id, self.access_token)
    }

    pub fn from_token(token: &str) -> Option<Session> {
        #[derive(serde::Deserialize)]
        struct JwtClaims<'a> {
            #[serde(borrow)]
            sub: Cow<'a, str>,
            #[serde(default, deserialize_with = "present_jwt_field")]
            exp: Option<Value>,
        }
        fn present_jwt_field<'de, D: serde::Deserializer<'de>>(decoder: D) -> Result<Option<Value>, D::Error> {
            serde::Deserialize::deserialize(decoder).map(Some)
        }
        let mut parts = token.split('.');
        let (Some(_), Some(payload_b64), Some(_), None) = (parts.next(), parts.next(), parts.next(), parts.next()) else {
            return None;
        };
        let payload = base64url_decode(payload_b64)?;
        let claims: JwtClaims = serde_json::from_slice(&payload).ok()?;
        let subject = claims.sub.as_ref();
        if !QuotaIdentity::Cursor(subject.to_owned()).valid() { return None; }
        let user = subject.rsplit('|').next()?.to_string();
        if user.is_empty() {
            return None;
        }
        let expires_at = claims.exp.as_ref().and_then(parse_timestamp);
        if claims.exp.is_some() && expires_at.is_none() { return None; }
        Some(Session { subject: claims.sub.into_owned(), access_token: token.to_string(), user_id: user, expires_at })
    }

    pub fn load() -> Result<Session, ReadError> {
        Self::load_at(&database_path(), std::time::Duration::from_secs(2))
    }

    /// Publication runs under the engine lock. A busy SQLite database cannot authorize it.
    pub(crate) fn load_for_publication() -> Result<Session, ReadError> {
        Self::load_at(&database_path(), std::time::Duration::ZERO)
    }

    fn load_at(path: &std::path::Path, wait: std::time::Duration) -> Result<Session, ReadError> {
        let token = read_value_at(path, "cursorAuth/accessToken", wait).map_err(|_| login_changed())?
            .ok_or_else(not_signed_in)?;
        let session = Session::from_token(&token).ok_or_else(not_signed_in)?;
        if session.expires_at.map(|e| e <= now_secs()).unwrap_or(false) {
            return Err(login_expired());
        }
        Ok(session)
    }

    pub fn quota_identity(&self) -> QuotaIdentity {
        QuotaIdentity::Cursor(self.subject.clone())
    }

    pub(crate) fn calibration_fingerprint(&self) -> Option<String> {
        calibration::session_fingerprint(self.access_token.as_bytes())
    }

    fn headers(&self) -> Vec<(&'static str, String)> {
        vec![
            ("Cookie", self.cookie()),
            ("Accept", "application/json".into()),
            ("Origin", "https://cursor.com".into()),
            ("Referer", "https://cursor.com/dashboard".into()),
        ]
    }
}

/// Reads one key from Cursor's settings database without modifying it.
pub fn read_value(key: &str) -> Option<String> {
    read_value_at(&database_path(), key, std::time::Duration::from_secs(2)).ok().flatten()
}

fn read_value_at(path: &std::path::Path, key: &str, wait: std::time::Duration) -> rusqlite::Result<Option<String>> {
    use rusqlite::{types::ValueRef, OpenFlags};
    if !path.is_file() { return Ok(None); }
    let connection = rusqlite::Connection::open_with_flags(path, OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX)?;
    connection.set_prepared_statement_cache_capacity(0);
    connection.busy_timeout(wait)?;
    let mut statement = connection.prepare("SELECT value FROM ItemTable WHERE key = ?1")?;
    let mut rows = statement.query([key])?;
    let Some(row) = rows.next()? else { return Ok(None) };
    let text = match row.get_ref(0)? {
        ValueRef::Text(bytes) | ValueRef::Blob(bytes) => String::from_utf8_lossy(bytes),
        _ => return Ok(None),
    };
    let value = text.trim().trim_matches('"').trim();
    Ok((!value.is_empty()).then(|| value.to_owned()))
}

fn base64url_decode(text: &str) -> Option<Vec<u8>> {
    let mut output = Vec::with_capacity(text.len() * 3 / 4);
    let mut buffer = 0u32;
    let mut bits = 0;
    for c in text.bytes() {
        let value = match c {
            b'A'..=b'Z' => c - b'A',
            b'a'..=b'z' => c - b'a' + 26,
            b'0'..=b'9' => c - b'0' + 52,
            b'-' | b'+' => 62,
            b'_' | b'/' => 63,
            b'=' => break,
            _ => return None,
        } as u32;
        buffer = (buffer << 6) | value;
        bits += 6;
        if bits >= 8 {
            bits -= 8;
            output.push((buffer >> bits) as u8);
            buffer &= (1 << bits) - 1;
        }
    }
    Some(output)
}

fn header_refs<'a>(headers: &'a [(&'static str, String)]) -> Vec<(&'static str, &'a str)> {
    headers.iter().map(|(k, v)| (*k, v.as_str())).collect()
}

pub fn read_usage() -> Result<UsageReport, ReadError> {
    read_owned_usage(&Session::load()?)
}

pub fn read_owned_usage(session: &Session) -> Result<UsageReport, ReadError> {
    let result = fetch_usage(session);
    // Check even on failure: an error from a replaced credential does not describe a new login.
    validate_quota_publication(session, Session::load, now_secs())?;
    result.map(|mut report| {
        report.quota_identity = Some(session.quota_identity());
        report.observed_at = Some(now_secs());
        report
    })
}

/// Measure only the prospective interval for this credential. The caller supplies a
/// tentative collector and still validates the captured session at final publication.
pub(crate) fn read_owned_calibration(session: &Session, collector: &mut CursorCollector) -> Result<UsageReport, ReadError> {
    let result = calibrate_with(session, collector, now_secs(), || read_owned_usage(session), |body, limit| {
        validate_quota_publication(session, Session::load_for_publication, now_secs())?;
        let headers = session.headers();
        http::post_json(EVENTS, body, &header_refs(&headers), limit)
            .map_err(|_| ReadError::network("Cursor"))
    }).and_then(|report| {
        validate_quota_publication(session, Session::load, now_secs())?;
        Ok(report)
    });
    if result.is_err() { collector.invalidate(); }
    result
}

fn calibrate_with(session: &Session, collector: &mut CursorCollector, cutoff: f64,
    read_quota: impl Fn() -> Result<UsageReport, ReadError>,
    mut fetch_events: impl FnMut(&Value, usize) -> Result<http::Response, ReadError>,
) -> Result<UsageReport, ReadError> {
    let before = read_quota()?;
    let Some(fingerprint) = session.calibration_fingerprint() else {
        collector.invalidate();
        let mut report = before;
        report.calibration_reading = Some(calibration::scoped(&report));
        return Ok(report);
    };
    let mut after = None;
    let event_login_error = std::cell::RefCell::new(None);
    let mut quota_login_error = None;
    let mut remaining = calibration::MAX_BYTES;
    let reading = collector.sample(&before, &fingerprint, cutoff, |body| {
        if remaining == 0 { return Err(()); }
        match fetch_events(body, remaining) {
            Ok(response) if response.status == 200 && response.body.len() <= remaining => {
                remaining -= response.body.len();
                Ok(response.body)
            }
            Ok(response) if matches!(response.status, 401 | 403) => {
                *event_login_error.borrow_mut() = Some(login_expired());
                Err(())
            }
            Err(error) if error.login_expired => {
                *event_login_error.borrow_mut() = Some(error);
                Err(())
            }
            _ => Err(()),
        }
    }, || {
        if event_login_error.borrow().is_some() { return Err(()); }
        match read_quota() {
        Ok(report) => {
            after = Some(report.clone());
            Ok(report)
        }
        Err(error) => {
            if error.login_expired { quota_login_error = Some(error); }
            Err(())
        }
        }
    });
    if let Some(error) = quota_login_error.or(event_login_error.into_inner()) {
        collector.invalidate();
        return Err(error);
    }
    let mut report = after.unwrap_or(before);
    report.calibration_reading = Some(reading);
    Ok(report)
}

pub(crate) fn validate_quota_publication(session: &Session,
    load: impl FnOnce() -> Result<Session, ReadError>, now: f64) -> Result<(), ReadError> {
    let current = load().map_err(|_| login_changed())?;
    if current != *session || current.expires_at.is_some_and(|expiry| expiry <= now) { return Err(login_changed()); }
    Ok(())
}

fn fetch_usage(session: &Session) -> Result<UsageReport, ReadError> {
    let headers = session.headers();
    let response = http::get(SUMMARY, &header_refs(&headers), 1 << 20).map_err(|_| ReadError::network("Cursor"))?;
    match response.status {
        200 => return report(&response.body),
        401 | 403 => return Err(login_expired()),
        404 => {}
        _ => return Err(ReadError::failed("Cursor")),
    }
    // Accounts on request-based plans only have the older per-model counter.
    let url = format!("https://cursor.com/api/usage?user={}", session.user_id);
    let legacy = http::get(&url, &header_refs(&headers), 1 << 20).map_err(|_| ReadError::network("Cursor"))?;
    match legacy.status {
        200 => legacy_report(&legacy.body),
        401 | 403 => Err(login_expired()),
        _ => Err(ReadError::failed("Cursor")),
    }
}

/// Raw bodies for `--probe`.
pub fn probe() -> Result<Vec<(String, u16, Vec<u8>)>, ReadError> {
    let session = Session::load()?;
    let headers = session.headers();
    let mut out = Vec::new();
    let summary = http::get(SUMMARY, &header_refs(&headers), 1 << 20).map_err(|_| ReadError::network("Cursor"))?;
    out.push(("usage-summary".into(), summary.status, summary.body));
    let now = now_secs();
    let body = json!({"teamId": 0, "startDate": format!("{}", ((now - 7.0 * 86_400.0) * 1000.0) as i64), "endDate": format!("{}", (now * 1000.0) as i64), "page": 1, "pageSize": 2});
    let events = http::post_json(EVENTS, &body, &header_refs(&headers), 1 << 20).map_err(|_| ReadError::network("Cursor"))?;
    out.push(("filtered-usage-events".into(), events.status, events.body));
    Ok(out)
}

/// Included plan usage for the billing cycle, its Auto/API split, and on-demand spend when enabled.
pub fn report(data: &[u8]) -> Result<UsageReport, ReadError> {
    let root: Value = serde_json::from_slice(data).map_err(|_| ReadError::invalid("Cursor"))?;
    let start = root.get("billingCycleStart").and_then(parse_timestamp);
    let end = root.get("billingCycleEnd").and_then(parse_timestamp);
    let minutes = match (start, end) {
        (Some(s), Some(e)) if e > s => Some(((e - s) / 60.0) as i64),
        _ => None,
    };
    let window = |used: Option<f64>| Window::new(used, minutes, end, Some("Billing cycle".into()));
    let individual = root.get("individualUsage");
    let plan = individual.and_then(|i| i.get("plan")).filter(|p| p.is_object());
    let mut entries = Vec::new();
    if let Some(plan) = plan.filter(|p| p.get("enabled").and_then(Value::as_bool) != Some(false)) {
        let total = plan.get("totalPercentUsed").and_then(json_number).or_else(|| ratio(plan.get("used"), plan.get("limit")));
        if total.is_some() || plan.get("limit").map(|l| !l.is_null()).unwrap_or(false) {
            entries.push(Entry { id: "cursor/plan".into(), bucket_id: "cursor".into(), bucket_name: "Included".into(), window: window(total) });
        }
        if let Some(auto) = plan.get("autoPercentUsed").and_then(json_number) {
            entries.push(Entry { id: "auto/plan".into(), bucket_id: "auto".into(), bucket_name: "Auto".into(), window: window(Some(auto)) });
        }
        if let Some(api) = plan.get("apiPercentUsed").and_then(json_number) {
            entries.push(Entry { id: "api/plan".into(), bucket_id: "api".into(), bucket_name: "API".into(), window: window(Some(api)) });
        }
    }
    let on_demand = individual.and_then(|i| i.get("onDemand")).filter(|o| o.is_object());
    if let Some(demand) = on_demand.filter(|o| o.get("enabled").and_then(Value::as_bool) == Some(true)) {
        if let Some(used) = ratio(demand.get("used"), demand.get("limit")) {
            entries.push(Entry { id: "on_demand/plan".into(), bucket_id: "on_demand".into(), bucket_name: "On-demand".into(), window: window(Some(used)) });
        }
    }
    if entries.is_empty() {
        return Err(ReadError::invalid("Cursor"));
    }
    // Past 100%, Cursor keeps serving requests as bonus usage; show how much beyond the plan.
    let mut details = Vec::new();
    let mut promotions = Vec::new();
    let breakdown = plan.and_then(|p| p.get("breakdown"));
    if let Some(bonus) = breakdown.and_then(|b| b.get("bonus")).and_then(json_number).filter(|b| *b > 0.0) {
        let included = breakdown.and_then(|b| b.get("included")).and_then(json_number).or_else(|| plan.and_then(|p| p.get("limit")).and_then(json_number));
        let multiple = included.filter(|i| *i > 0.0).map(|i| (bonus + i) / i);
        let mut value = dollars(bonus);
        if let Some(multiple) = multiple {
            value += &format!(" · {:.1}× included", multiple);
        }
        details.push(Detail {
            label: "Bonus beyond plan".into(),
            value,
            highlight: true,
            help: Some(format!(
                "Usage Cursor served after included usage ran out, at no extra charge. Included: {}; total value: {}. The multiple compares total usage value with the included usage allowance, not the subscription price.",
                included.map(dollars).unwrap_or_else(|| "—".into()),
                dollars(bonus + included.unwrap_or(0.0))
            )),
        });
        promotions.push(Promotion {
            id: "cursor/bonus".into(),
            provider: Provider::Cursor,
            kind: PromoKind::Bonus,
            title: "Bonus usage".into(),
            value: format!("{} beyond plan", dollars(bonus)),
            expires: end,
            date: None,
            url: Some(DASHBOARD.into()),
            actionable: false,
        });
    }
    if let Some(demand) = on_demand {
        if let Some(used) = demand.get("used").and_then(json_number).filter(|u| *u > 0.0) {
            let mut value = dollars(used);
            if let Some(limit) = demand.get("limit").and_then(json_number) {
                value += &format!(" of {}", dollars(limit));
            }
            details.push(Detail { label: "On-demand spend".into(), value, highlight: false, help: Some("Usage billed beyond the plan this cycle.".into()) });
        }
    }
    Ok(UsageReport {
        entries,
        plan: plan_label(root.get("membershipType").and_then(Value::as_str)),
        details,
        promotions,
        ..Default::default()
    })
}

/// Request-based plans: `{"gpt-4": {"numRequests": n, "maxRequestUsage": m}, "startOfMonth": ...}`.
pub fn legacy_report(data: &[u8]) -> Result<UsageReport, ReadError> {
    let root: Value = serde_json::from_slice(data).map_err(|_| ReadError::invalid("Cursor"))?;
    let requests = root.get("gpt-4").ok_or_else(|| ReadError::invalid("Cursor"))?;
    let used = ratio(requests.get("numRequests"), requests.get("maxRequestUsage")).ok_or_else(|| ReadError::invalid("Cursor"))?;
    let start = root.get("startOfMonth").and_then(parse_timestamp);
    let end = start.map(|s| {
        use chrono::{Months, TimeZone, Utc};
        Utc.timestamp_opt(s as i64, 0).single().and_then(|d| d.checked_add_months(Months::new(1))).map(|d| d.timestamp() as f64).unwrap_or(s + 30.0 * 86_400.0)
    });
    let minutes = match (start, end) {
        (Some(s), Some(e)) => Some(((e - s) / 60.0) as i64),
        _ => None,
    };
    Ok(UsageReport {
        entries: vec![Entry {
            id: "cursor/requests".into(),
            bucket_id: "cursor".into(),
            bucket_name: "Requests".into(),
            window: Window::new(Some(used), minutes, end, Some("Billing cycle".into())),
        }],
        ..Default::default()
    })
}

pub fn dollars(cents: f64) -> String {
    let value = cents / 100.0;
    if value >= 1_000.0 {
        format!("${:.0}", value)
    } else {
        format!("${:.2}", value)
    }
}

fn ratio(used: Option<&Value>, limit: Option<&Value>) -> Option<f64> {
    let used = used.and_then(json_number)?;
    let limit = limit.and_then(json_number).filter(|l| *l > 0.0)?;
    Some(used / limit * 100.0)
}

pub struct Event {
    pub time: f64,
    pub model: String,
    pub counts: Counts,
    pub charged_cents: Option<f64>,
    pub cloud_agent: bool,
    pub token_fields_complete: bool,
}

/// `usageEventsDisplay` rows: millisecond timestamp, model and `tokenUsage` counts.
pub fn events(data: &[u8]) -> Result<(Vec<Event>, usize), ReadError> {
    let invalid = || ReadError::invalid("Cursor");
    let root: Value = serde_json::from_slice(data).map_err(|_| invalid())?;
    let rows = root.get("usageEventsDisplay").and_then(Value::as_array).ok_or_else(invalid)?;
    fn count(value: &Value) -> Option<i64> {
        let n = json_number_or_string(value)?;
        (n.is_finite() && n >= 0.0 && n.fract() == 0.0 && n < i64::MAX as f64).then_some(n as i64)
    }
    let total = root.get("totalUsageEventsCount").and_then(count).and_then(|n|usize::try_from(n).ok()).ok_or_else(invalid)?;
    if total < rows.len() { return Err(invalid()); }
    let mut events = Vec::with_capacity(rows.len());
    for row in rows {
        let time = row.get("timestamp").and_then(parse_timestamp).ok_or_else(invalid)?;
        let usage = row.get("tokenUsage").unwrap_or(&Value::Null);
        if !usage.is_null() && !usage.is_object() { return Err(invalid()); }
        let tokens = |key:&str| -> Result<i64,ReadError> { usage.get(key).map_or(Ok(0),|v|count(v).ok_or_else(invalid)) };
        let charged = row.get("chargedCents").filter(|v|!v.is_null()).map(|v|json_number(v).filter(|n|n.is_finite() && *n >= 0.0).ok_or_else(invalid)).transpose()?;
        if row.get("model").is_some_and(|v|!v.is_string()) { return Err(invalid()); }
        let counts = Counts { input:tokens("inputTokens")?, output:tokens("outputTokens")?, cache_read:tokens("cacheReadTokens")?,
            cache_write:tokens("cacheWriteTokens")?, requests:1, cents:charged.unwrap_or(0.0) };
        if !counts.valid() { return Err(invalid()); }
        // Only the installed schema's explicit cloudAgentId proves product attribution.
        // Missing markers, headless flags and billing kinds never establish local execution.
        let cloud_agent = match row.get("cloudAgentId") {
            None | Some(Value::Null) => false,
            Some(Value::String(id)) if id.len() <= 1024 && !id.chars().any(char::is_control) => !id.trim().is_empty(),
            _ => return Err(invalid()),
        };
        let token_fields_complete = ["inputTokens", "outputTokens", "cacheReadTokens", "cacheWriteTokens"]
            .iter().all(|key| usage.get(key).is_some_and(|v| count(v).is_some()));
        events.push(Event { time, cloud_agent, token_fields_complete, model:row.get("model").and_then(Value::as_str).filter(|m|!m.is_empty()).unwrap_or("unknown").into(), counts, charged_cents:charged });
    }
    Ok((events,total))
}

#[derive(Clone, serde::Serialize, serde::Deserialize, Default)]
pub struct ActivityAccount {
    pub subject: String,
    pub ledger: Ledger,
    pub reported_cost: Ledger,
    /// None on old caches: attribution and token decomposition remain unknown until backfill.
    #[serde(default)] pub cloud_ledger: Option<Ledger>,
    #[serde(default)] pub cloud_reported_cost: Option<Ledger>,
    #[serde(default)] pub cloud_classified_since: Option<f64>,
    #[serde(default)] pub token_fields_complete: Option<bool>,
    #[serde(default)] pub cloud_token_fields_complete: Option<bool>,
    pub fetched_through: Option<f64>,
    pub covered_since: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hourly_covered_since: Option<f64>,
    pub day_coverage: Option<crate::scanner::DayCoverage>,
}
impl ActivityAccount {
    /// Older caches kept only eight days of the hourly detail from a successful fetch.
    pub(crate) fn hourly_covered_since(&self) -> Option<f64> {
        let (since, through) = self.covered_since.zip(self.fetched_through)?;
        Some(self.hourly_covered_since.unwrap_or(through - 8.0 * 86_400.0).max(since))
    }

    pub(crate) fn valid_cloud_subset(&self) -> bool {
        let (Some(cloud), Some(costs), Some(since)) =
            (&self.cloud_ledger, &self.cloud_reported_cost, self.cloud_classified_since) else {
            return self.cloud_ledger.is_none() && self.cloud_reported_cost.is_none()
                && self.cloud_classified_since.is_none() && self.token_fields_complete.is_none()
                && self.cloud_token_fields_complete.is_none();
        };
        let Some((lower, through)) = self.covered_since.zip(self.fetched_through) else { return false };
        [lower,since,through].iter().all(|t|t.is_finite() && (0.0..=1e11).contains(t))
            && lower <= since && since < through
            && self.token_fields_complete.is_some() && self.cloud_token_fields_complete.is_some()
            && contained_cloud_ledger(cloud, &self.ledger, since, through)
            && contained_cloud_ledger(costs, &self.reported_cost, since, through)
    }
}
fn contained_models(child: &std::collections::BTreeMap<String, Counts>,
                    parent: &std::collections::BTreeMap<String, Counts>) -> bool {
    child.iter().all(|(model,count)| count.valid() && parent.get(model).is_some_and(|known|known.covers(count)))
}
fn contained_projects(child: &std::collections::BTreeMap<String,i64>,
                      parent: &std::collections::BTreeMap<String,i64>) -> bool {
    child.iter().all(|(name,count)| *count>=0 && parent.get(name).is_some_and(|known|known>=count))
}
fn contained_buckets(child: &std::collections::BTreeMap<String,crate::activity::DayBucket>,
                     parent: &std::collections::BTreeMap<String,crate::activity::DayBucket>) -> bool {
    child.iter().all(|(id,bucket)| parent.get(id).is_some_and(|known| {
        bucket.context==known.context && bucket.start==known.start && bucket.end==known.end && bucket.label==known.label
            && contained_models(&bucket.models,&known.models) && contained_projects(&bucket.projects,&known.projects)
    }))
}
/// Each evidence domain stays independent. A partial-day refetch preserves the previous
/// primary bucket as excluded overlap in both ledgers; it must not be erased or compared
/// against the corrected primary generation. Excluded evidence never certifies a zero.
fn contained_cloud_ledger(child: &Ledger, parent: &Ledger, since: f64, through: f64) -> bool {
    if !child.valid_day_evidence() || !parent.valid_day_evidence()
        || child.accounting_raw_evidence.is_some() || child.token_accounting_basis.is_some()
        || child.accounting_detail_unavailable.is_some() { return false; }
    let raw=child.unresolved();let parent_raw=parent.unresolved();
    child.day_buckets.values().all(|bucket|bucket.end>since && bucket.start<through)
        && contained_buckets(&child.day_buckets,&parent.day_buckets)
        && contained_buckets(&child.overlapping_day_buckets,&parent.overlapping_day_buckets)
        && child.legacy_day_labels.is_subset(&parent.legacy_day_labels)
        && raw.days.iter().all(|(day,rows)|parent_raw.days.get(day).is_some_and(|known|contained_models(rows,known)))
        && raw.projects.iter().all(|(day,rows)|parent_raw.projects.get(day).is_some_and(|known|contained_projects(rows,known)))
        && child.overlapping_legacy_days.iter().all(|(day,rows)|parent.overlapping_legacy_days.get(day).is_some_and(|known|contained_models(rows,known)))
        && child.overlapping_legacy_projects.iter().all(|(day,rows)|parent.overlapping_legacy_projects.get(day).is_some_and(|known|contained_projects(rows,known)))
        && child.hours.iter().all(|(hour,count)| *count>=0 && parent.hours.get(hour).is_some_and(|known|known>=count))
        && child.fine.iter().all(|(time,rows)|contained_projects(rows,parent.fine.get(time).unwrap_or(&Default::default())))
}
/// Equality includes original/raw maps, excluded overlaps and recent detail. `is_empty()`
/// only inspects primary days and is insufficient evidence for an observed cloud zero.
pub(crate) fn cloud_ledger_has_evidence(ledger: &Ledger) -> bool { ledger != &Ledger::default() }

impl PartialEq for ActivityAccount {
    fn eq(&self, other:&Self)->bool {
        let coverage=|value:&Option<crate::scanner::DayCoverage>|value.as_ref().map(|c|(c.context.clone(),c.since,c.through));
        self.subject==other.subject && self.ledger==other.ledger && self.reported_cost==other.reported_cost
            && self.cloud_ledger==other.cloud_ledger && self.cloud_reported_cost==other.cloud_reported_cost
            && self.cloud_classified_since==other.cloud_classified_since && self.token_fields_complete==other.token_fields_complete
            && self.cloud_token_fields_complete==other.cloud_token_fields_complete
            && self.fetched_through==other.fetched_through && self.covered_since==other.covered_since
            && self.hourly_covered_since==other.hourly_covered_since
            && coverage(&self.day_coverage)==coverage(&other.day_coverage)
    }
}
#[derive(Clone, serde::Serialize, serde::Deserialize)]
pub struct ActivityAccounts {
    pub version: u32,
    pub accounts: std::collections::BTreeMap<String,ActivityAccount>,
    pub last_selected_subject: Option<String>,
}
impl Default for ActivityAccounts { fn default() -> Self { Self{version:1,accounts:Default::default(),last_selected_subject:None} } }
impl ActivityAccounts {
    pub fn refresh_start(&self, subject: &str, now: f64) -> f64 {
        let required = crate::util::midnight_days_before(now, 89);
        match self.accounts.get(subject).filter(|row| row.cloud_classified_since.is_some_and(|s| s <= required) && row.token_fields_complete.is_some()).and_then(|row| row.fetched_through.zip(row.covered_since)) {
            Some((through, lower)) if lower <= required && through <= now => crate::util::midnight_days_before(through, 1),
            _ => required,
        }
    }
    /// Replaces only this verified owner's fetched interval; other accounts are immutable.
    pub fn applying(&self, read: &ActivityRead, context: Option<crate::activity::DayContext>) -> Self {
        let mut account = self.accounts.get(&read.subject).cloned().unwrap_or_else(|| ActivityAccount {
            subject: read.subject.clone(), ..Default::default()
        });
        account.ledger.replace_interval(read.since, read.through, &read.ledger);
        account.reported_cost.replace_interval(read.since, read.through, &read.reported_cost);
        account.cloud_ledger.get_or_insert_with(Ledger::default).replace_interval(read.since, read.through, &read.cloud_ledger);
        account.cloud_reported_cost.get_or_insert_with(Ledger::default).replace_interval(read.since, read.through, &read.cloud_reported_cost);
        account.cloud_token_fields_complete = Some(read.cloud_token_fields_complete &&
            (account.cloud_classified_since.map_or(true, |since|read.since<=since) || account.cloud_token_fields_complete==Some(true)));
        account.cloud_classified_since = Some(account.cloud_classified_since.unwrap_or(read.since).min(read.since));
        // A later incremental read cannot certify missing historical decomposition.
        account.token_fields_complete = Some(read.token_fields_complete &&
            (account.covered_since.map_or(true, |since| read.since <= since) || account.token_fields_complete == Some(true)));
        let hour_floor = read.through - crate::activity::HOUR_DAYS as f64 * 86_400.0;
        let fetched_hours = read.since.max(hour_floor);
        let prior = account.hourly_covered_since().filter(|_| {
            account.fetched_through.is_some_and(|through| fetched_hours <= through && through <= read.through)
        });
        account.hourly_covered_since = Some(prior.map_or(fetched_hours, |since| since.min(fetched_hours)).max(hour_floor));
        let first_hour = crate::util::utc_hour_key(hour_floor);
        let first_fine = crate::util::utc_fine_key(read.through - crate::activity::FINE_HOURS * 3_600.0);
        for ledger in std::iter::once(&mut account.ledger)
            .chain(std::iter::once(&mut account.reported_cost))
            .chain([&mut account.cloud_ledger, &mut account.cloud_reported_cost].into_iter().flatten()) {
            ledger.trim_recent(&first_hour, &first_fine);
        }
        account.fetched_through = Some(read.through);
        account.covered_since = Some(account.covered_since.unwrap_or(read.since).min(read.since));
        account.day_coverage = context.map(|context| {
            let lower = account.day_coverage.as_ref().filter(|p|p.context==context && read.since<=p.through && p.through<=read.through)
                .map(|p|p.since.min(read.since)).unwrap_or(read.since);
            crate::scanner::DayCoverage { context, since:lower, through:read.through }
        });
        let mut result = self.clone();
        result.accounts.insert(read.subject.clone(), account);
        result.last_selected_subject = Some(read.subject.clone());
        result
    }
    pub fn valid(&self) -> bool {
        self.version == 1 && self.accounts.iter().all(|(key,row)| key == &row.subject && !key.trim().is_empty() && key.len() <= 1024
            && !key.chars().any(char::is_control) && row.ledger.valid_day_evidence() && row.reported_cost.valid_day_evidence()
            && row.valid_cloud_subset()
            && row.fetched_through.map_or(true,|t|t.is_finite())
            && row.covered_since.map_or(true,|since|since.is_finite() && row.fetched_through.is_some_and(|through|since<=through))
            && row.hourly_covered_since.map_or(true, |hourly| hourly.is_finite()
                && row.covered_since.zip(row.fetched_through).is_some_and(|(since, through)| since <= hourly && hourly <= through))
            && row.day_coverage.as_ref().map_or(true,|coverage|coverage.since.is_finite() && coverage.through.is_finite()
                && coverage.since<=coverage.through && row.fetched_through.is_some_and(|through|coverage.through<=through)
                && jiff::tz::TimeZone::get(&coverage.context.time_zone).is_ok()))
            && self.last_selected_subject.as_ref().map_or(true,|key|self.accounts.contains_key(key))
    }
}

/// Owns the ephemeral captured session only until publication; never serializable.
pub struct ActivityRead {
    pub subject:String, pub ledger:Ledger, pub reported_cost:Ledger, pub cloud_ledger:Ledger, pub cloud_reported_cost:Ledger, pub token_fields_complete:bool, pub cloud_token_fields_complete:bool, pub since:f64, pub through:f64,
    session:Session,
}
impl ActivityRead {
    pub fn validate_publication(&self) -> Result<(),ReadError> { self.validate_with(Session::load,now_secs()) }
    fn validate_with(&self, load: impl FnOnce()->Result<Session,ReadError>, now:f64) -> Result<(),ReadError> {
        let current = load().map_err(|_|ReadError::new("Cursor sign-in changed; event history was not published."))?;
        if current != self.session || current.expires_at.is_some_and(|t|t<=now) {
            return Err(ReadError::new("Cursor sign-in changed; event history was not published."));
        }
        Ok(())
    }
}

pub fn read_activity(start:f64,max_pages:usize)->Result<Ledger,ReadError> {
    read_activity_in_context(start,max_pages,DayKeyer::default())
}
pub fn read_activity_in_context(start:f64,max_pages:usize,keyer:DayKeyer)->Result<Ledger,ReadError> {
    let read = read_owned_activity(Session::load()?,start,max_pages,keyer)?;
    read.validate_publication()?; Ok(read.ledger)
}
pub fn read_owned_activity(session:Session,start:f64,max_pages:usize,keyer:DayKeyer)->Result<ActivityRead,ReadError> {
    let read = fetch_unless_too_many(session,start,max_pages,keyer,now_secs(),|body,headers| {
        let response=http::post_json(EVENTS,body,&header_refs(headers),4<<20).map_err(|_|ReadError::network("Cursor"))?;
        Ok((response.body,response.status))
    })?;
    read.validate_publication()?; Ok(read)
}

const EVENTS_PER_PAGE: usize = 100;
/// The total falls slowly, as days leave the 90-day window, so asking again sooner is wasted.
const TOO_MANY_EVENTS_WAIT: f64 = 86_400.0;

fn too_many_events(retry_at: f64) -> ReadError {
    ReadError { retry_at:Some(retry_at), ..ReadError::new("Cursor has more activity than this app can read, so its event history is unavailable. Previous totals were kept; checked again once a day.") }
}

/// Remembers, for this run, an account whose history is over the page limit.
fn fetch_unless_too_many(session:Session,start:f64,max_pages:usize,keyer:DayKeyer,now:f64,
                         transport:impl FnMut(&Value,&[(&'static str,String)])->Result<(Vec<u8>,u16),ReadError>)->Result<ActivityRead,ReadError> {
    static WAITING: std::sync::Mutex<std::collections::BTreeMap<String,f64>> = std::sync::Mutex::new(std::collections::BTreeMap::new());
    let subject = session.subject.clone();
    let waiting = WAITING.lock().unwrap_or_else(|p|p.into_inner()).get(&subject).copied();
    if let Some(at) = waiting.filter(|at| now < *at && *at - now <= TOO_MANY_EVENTS_WAIT) { return Err(too_many_events(at)); }
    let result = fetch_activity(session,start,max_pages,keyer,now,transport);
    if let Some(at) = result.as_ref().err().and_then(|error| error.retry_at) {
        WAITING.lock().unwrap_or_else(|p|p.into_inner()).insert(subject,at);
    }
    result
}
fn fetch_activity(session:Session,start:f64,max_pages:usize,mut keyer:DayKeyer,now:f64,
                  mut transport:impl FnMut(&Value,&[(&'static str,String)])->Result<(Vec<u8>,u16),ReadError>)->Result<ActivityRead,ReadError> {
    let incomplete=||ReadError::new("Cursor returned incomplete activity; previous totals were kept.");
    if max_pages == 0 || start > now || !start.is_finite() || session.expires_at.is_some_and(|t|t<=now) { return Err(incomplete()); }
    let query_start=(start/3600.0).floor()*3600.0; let headers=session.headers();
    let mut ledger=Ledger::default(); let mut costs=Ledger::default(); let mut seen=0usize; let mut expected=0usize;
    let mut aggregate=Counts::default();
    let mut cloud=Ledger::default(); let mut cloud_costs=Ledger::default(); let mut token_fields_complete=true; let mut cloud_token_fields_complete=true;
    for page in 1..=max_pages {
        let body=json!({"teamId":0,"startDate":format!("{}",(query_start*1000.0) as i64),"endDate":format!("{}",(now*1000.0) as i64),"page":page,"pageSize":EVENTS_PER_PAGE});
        let (bytes,status)=transport(&body,&headers)?;
        match status { 200=>{},401|403=>return Err(login_expired()),_=>return Err(ReadError::failed("Cursor")) }
        let (events,total)=events(&bytes)?;
        if page==1 {
            expected=total;
            if total.div_ceil(EVENTS_PER_PAGE) > max_pages { return Err(too_many_events(now+TOO_MANY_EVENTS_WAIT)); }
        }
        if total!=expected || events.len()>expected-seen { return Err(incomplete()); }
        for event in &events {
            if event.time<query_start || event.time>now { return Err(incomplete()); }
            if !aggregate.checked_add(&event.counts) || aggregate.total()>9_000_000_000_000_000 { return Err(incomplete()); }
            let hours_since=now-crate::activity::HOUR_DAYS as f64*86400.0;
            let fine_since=now-crate::activity::FINE_HOURS*3600.0;
            record_fetched_event(&mut ledger,&mut keyer,event,start,hours_since,fine_since);
            if event.time >= start { token_fields_complete &= event.token_fields_complete; }
            if event.cloud_agent {
                if event.time>=start { cloud_token_fields_complete &= event.token_fields_complete; }
                record_fetched_event(&mut cloud,&mut keyer,event,start,hours_since,fine_since);
                if event.time>=start { cloud_costs.record(&mut keyer,event.time,if event.charged_cents.is_some(){"reported"}else{"missing"},
                    &Counts{requests:1,cents:event.charged_cents.unwrap_or(0.0),..Counts::default()},None,hours_since,fine_since); }
            }
            if event.time>=start { costs.record(&mut keyer,event.time,if event.charged_cents.is_some(){"reported"}else{"missing"},
                &Counts{requests:1,cents:event.charged_cents.unwrap_or(0.0),..Counts::default()},None,hours_since,fine_since); }
        }
        seen+=events.len();
        if seen==total { return Ok(ActivityRead{subject:session.subject.clone(),ledger,reported_cost:costs,cloud_ledger:cloud,cloud_reported_cost:cloud_costs,token_fields_complete,cloud_token_fields_complete,since:start,through:now,session}); }
        if events.is_empty() { return Err(incomplete()); }
    }
    Err(incomplete())
}

// The leading UTC-hour overlap repairs detail without adding an extra civil day.
fn record_fetched_event(ledger: &mut Ledger, keyer: &mut DayKeyer, event: &Event, day_start: f64, hours_since: f64, fine_since: f64) {
    if event.time >= day_start {
        ledger.record(keyer, event.time, &event.model, &event.counts, None, hours_since, fine_since);
    } else {
        if event.time >= hours_since { ledger.add_hour(&keyer.hour(event.time), event.counts.total()); }
        if event.time >= fine_since { ledger.add_fine(&keyer.fine(event.time), &event.model, event.counts.total()); }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn synthetic_session(subject: &str) -> Session {
        Session { subject:subject.into(),user_id:"same-user".into(),access_token:format!("synthetic-{subject}"),expires_at:Some(1_800_086_400.0) }
    }
    fn event_row(charge: Option<f64>) -> Value {
        let mut row=json!({"timestamp":"1799996400000","model":"synthetic","tokenUsage":{"inputTokens":100,"outputTokens":10,"totalCents":999}});
        if let Some(charge)=charge { row["chargedCents"]=json!(charge); }
        row
    }
    fn synthetic_read(subject: &str, since:f64) -> ActivityRead {
        fetch_activity(synthetic_session(subject),since,2,DayKeyer::default(),1_800_000_000.0,|_,_| {
            Ok((serde_json::to_vec(&json!({"totalUsageEventsCount":2,"usageEventsDisplay":[event_row(Some(0.0)),event_row(None)]})).unwrap(),200))
        }).unwrap()
    }
    #[test]
    fn owned_calibration_uses_a_prospective_bracket_and_rejects_expired_events() {
        use std::cell::Cell;

        let start = 1_800_000_000.0;
        let session = synthetic_session("issuer|fixture-user");
        let report = UsageReport {
            quota_identity: Some(session.quota_identity()),
            plan: Some("Pro".into()),
            entries: vec![Entry { id: "cursor/plan".into(), bucket_id: "cursor".into(), bucket_name: "Plan".into(),
                window: Window::new(Some(40.0), None, Some(start + 3_600.0), None) }],
            ..Default::default()
        };
        let mut collector = CursorCollector::default();
        let calls = Cell::new(0);
        let quota = || {
            calls.set(calls.get() + 1);
            Ok(report.clone())
        };
        let baseline = calibrate_with(&session, &mut collector, start, quota, |_, _| {
            panic!("a new session starts from the current cutoff");
        }).unwrap();
        assert_eq!(calls.get(), 1);
        assert_eq!(baseline.calibration_reading.unwrap().counters["cursor/plan"].total, 0);
        let next = calibrate_with(&session, &mut collector, start + 60.0, quota, |request, limit| {
            assert_eq!(request["startDate"], "1800000000000");
            assert_eq!(request["endDate"], "1800000060000");
            assert_eq!(limit, calibration::MAX_BYTES);
            let body = serde_json::to_vec(&json!({"totalUsageEventsCount":1, "usageEventsDisplay":[{
                "timestamp":"1800000030000", "model":"synthetic", "kind":"USAGE_EVENT_KIND_INCLUDED_IN_PRO",
                "tokenUsage":{"inputTokens":23,"outputTokens":7}
            }]})).unwrap();
            Ok(http::Response { status: 200, body })
        }).unwrap();
        assert_eq!(calls.get(), 3);
        assert_eq!(next.calibration_reading.unwrap().counters["cursor/plan"].total, 30);
        let expired = calibrate_with(&session, &mut collector, start + 120.0, quota, |_, _| {
            Ok(http::Response { status: 401, body: vec![] })
        }).unwrap_err();
        assert!(expired.login_expired);
        assert_eq!(calls.get(), 4, "authentication failure must not trigger another quota request");
        let mut rotated = session.clone();
        rotated.access_token = "rotated-synthetic".into();
        assert_ne!(rotated.calibration_fingerprint(), session.calibration_fingerprint());
        let fresh = calibrate_with(&rotated, &mut collector, start + 180.0, quota, |_, _| {
            panic!("a failed bracket leaves no coverage baseline");
        }).unwrap();
        assert_eq!(fresh.calibration_reading.unwrap().counters["cursor/plan"].total, 0);
    }

    #[test]
    fn hourly_coverage_grows_only_from_completed_owned_fetches() {
        let now = 1_800_000_000.0;
        let day = 86_400.0;
        let start = crate::util::midnight_days_before(now, 89);
        let fetched_through = now - day;
        let mut legacy = synthetic_read("A", start);
        legacy.through = fetched_through;
        legacy.ledger = Ledger::default();
        legacy.reported_cost = Ledger::default();
        let mut history = ActivityAccounts::default().applying(&legacy, None);
        history.accounts.get_mut("A").unwrap().hourly_covered_since = None;
        let saved = serde_json::to_vec(&history).unwrap();
        let history: ActivityAccounts = serde_json::from_slice(&saved).unwrap();
        let legacy_floor = fetched_through - 8.0 * day;
        assert_eq!(history.accounts["A"].hourly_covered_since(), Some(legacy_floor));

        let incremental_start = history.refresh_start("A", now);
        assert!(incremental_start > legacy_floor, "normal refresh does not repeat the full fetch");
        let read = synthetic_read("A", incremental_start);
        let updated = history.applying(&read, None);
        assert!(updated.valid());
        assert_eq!(updated.accounts["A"].hourly_covered_since(), Some(legacy_floor));
        let restored: ActivityAccounts = serde_json::from_slice(&serde_json::to_vec(&updated).unwrap()).unwrap();
        assert_eq!(restored.accounts["A"].hourly_covered_since(), Some(legacy_floor));

        let full = synthetic_read("B", start);
        let full_history = updated.applying(&full, None);
        assert_eq!(full_history.accounts["B"].hourly_covered_since(), Some(start));
        assert_eq!(full_history.accounts["A"].hourly_covered_since(), Some(legacy_floor));

        let gapped = history.applying(&synthetic_read("A", fetched_through + 60.0), None);
        assert_eq!(gapped.accounts["A"].hourly_covered_since(), Some(fetched_through + 60.0));
    }

    #[test]
    fn exact_session_validates_after_pagination_and_again_before_publication() {
        let a=synthetic_session("issuer-A|same-user"); let b=synthetic_session("issuer-B|same-user");
        let mut current=a.clone(); let mut cookies=Vec::new();
        let read=fetch_activity(a.clone(),1_799_900_000.0,2,DayKeyer::default(),1_800_000_000.0,|body,headers| {
            cookies.push(headers.iter().find(|(name,_)|*name=="Cookie").unwrap().1.clone());
            if body["page"]==2 {current=b.clone();}
            Ok((serde_json::to_vec(&json!({"totalUsageEventsCount":2,"usageEventsDisplay":[event_row(None)]})).unwrap(),200))
        }).unwrap();
        assert_eq!(cookies.len(),2); assert_eq!(cookies[0],cookies[1]);
        assert!(read.validate_with(||Ok(current),1_800_000_000.0).is_err());
        assert!(read.validate_with(||Err(not_signed_in()),1_800_000_000.0).is_err());
        let mut rotated=a.clone(); rotated.access_token="rotated".into();
        assert!(read.validate_with(||Ok(rotated),1_800_000_000.0).is_err());
        assert!(read.validate_with(||Ok(a.clone()),1_800_000_000.0).is_ok());
        assert!(read.validate_with(||Ok(a),1_800_086_400.0).is_err());
    }
    #[test]
    fn account_watermarks_and_cost_presence_survive_switch_and_replay() {
        let now=1_800_000_000.0; let history=ActivityAccounts::default();
        let start=history.refresh_start("issuer-A|same-user",now);
        let a=synthetic_read("issuer-A|same-user",start);
        let first=history.applying(&a,DayKeyer::default().context());
        assert!(first.valid());
        assert!(first.refresh_start(&a.subject,now)>start);
        assert_eq!(first.refresh_start("issuer-B|same-user",now),start);
        let b=synthetic_read("issuer-B|same-user",start);
        let second=first.applying(&b,DayKeyer::default().context());
        let third=second.applying(&a,DayKeyer::default().context());
        assert_eq!(third.accounts.len(),2);
        assert_eq!(third.accounts[&a.subject].ledger.days,first.accounts[&a.subject].ledger.days);
        assert_eq!(third.accounts[&a.subject].ledger,third.applying(&a,DayKeyer::default().context()).accounts[&a.subject].ledger);
        assert_eq!(third.accounts[&b.subject].ledger,second.accounts[&b.subject].ledger);
        assert_eq!(third.accounts[&a.subject].ledger.daily_totals().values().sum::<i64>(),220);
        let costs=&third.accounts[&a.subject].reported_cost;
        assert_eq!(costs.days.values().map(|rows|rows["reported"].requests).sum::<i64>(),1);
        assert_eq!(costs.days.values().map(|rows|rows["missing"].requests).sum::<i64>(),1);
        assert_eq!(costs.days.values().map(|rows|rows["reported"].cents).sum::<f64>(),0.0);
        let bytes=serde_json::to_vec(&third).unwrap();
        assert!(!String::from_utf8_lossy(&bytes).contains("synthetic-issuer"),"credentials never persist");
        let restored:ActivityAccounts=serde_json::from_slice(&bytes).unwrap(); assert!(restored.valid());
        assert_eq!(restored.last_selected_subject,Some(a.subject));
    }
    #[test]
    fn malformed_or_incomplete_events_never_earn_cost_coverage() {
        let mut unreported=event_row(None);unreported["chargedCents"]=Value::Null;
        let parsed=events(&serde_json::to_vec(&json!({"totalUsageEventsCount":1,"usageEventsDisplay":[unreported]})).unwrap()).unwrap();
        assert_eq!(parsed.0[0].charged_cents,None);
        for key in ["inputTokens","outputTokens","cacheReadTokens","cacheWriteTokens"] {
            let mut row=event_row(None); row["tokenUsage"][key]=json!(-1);
            assert!(events(&serde_json::to_vec(&json!({"totalUsageEventsCount":1,"usageEventsDisplay":[row]})).unwrap()).is_err());
        }
        let mut row=event_row(None);row["chargedCents"]=json!("invalid");
        assert!(events(&serde_json::to_vec(&json!({"totalUsageEventsCount":1,"usageEventsDisplay":[row]})).unwrap()).is_err());
        let incomplete=fetch_activity(synthetic_session("A"),1_799_900_000.0,1,DayKeyer::default(),1_800_000_000.0,|_,_| {
            Ok((serde_json::to_vec(&json!({"totalUsageEventsCount":2,"usageEventsDisplay":[event_row(None)]})).unwrap(),200))
        }); assert!(incomplete.is_err());
    }

    #[test]
    fn a_total_over_the_page_limit_costs_one_request_a_day() {
        let now=1_800_000_000.0;
        let requests=std::cell::Cell::new(0);
        let read=|subject:&str,total:usize,at:f64| fetch_unless_too_many(Session{expires_at:None,..synthetic_session(subject)},1_799_900_000.0,3,DayKeyer::default(),at,|_,_| {
            requests.set(requests.get()+1);
            let rows:Vec<_>=(0..100).map(|_|event_row(None)).collect();
            Ok((serde_json::to_vec(&json!({"totalUsageEventsCount":total,"usageEventsDisplay":rows})).unwrap(),200))
        });
        let error=read("too-many",301,now).err().unwrap();
        assert_eq!((requests.get(),error.retry_at),(1,Some(now+86_400.0)));
        for quarter in 1..96 { assert!(read("too-many",301,now+quarter as f64*900.0).is_err()); }
        assert_eq!(requests.get(),1,"no request until the wait ends");
        assert!(read("too-many",301,now+86_401.0).is_err());
        assert_eq!(requests.get(),2);
        assert_eq!(read("other",300,now).unwrap().ledger.days.values().flat_map(|m|m.values()).map(|c|c.requests).sum::<i64>(),300,"exactly the limit is still read, and other accounts do not wait");
        assert_eq!(requests.get(),5);
    }

    #[test]
    fn fractional_day_refetch_replaces_complete_utc_detail_without_duplicate_day() {
        let start = crate::util::parse_timestamp_str("2026-10-12T18:15:00Z").unwrap();
        let mut keyer = DayKeyer::with_zone(Some(jiff::tz::TimeZone::get("Asia/Kathmandu").unwrap()));
        let event = |time| Event { time, model: "synthetic".into(), counts: Counts { input: 7, ..Default::default() }, charged_cents:None,cloud_agent:false,token_fields_complete:true };
        let earlier = event(start - 300.0);
        let later = event(start + 300.0);
        let mut old = Ledger::default();
        old.record(&mut keyer, earlier.time, &earlier.model, &earlier.counts, None, 0.0, 0.0);
        let mut fetched = Ledger::default();
        record_fetched_event(&mut fetched, &mut keyer, &earlier, start, 0.0, 0.0);
        record_fetched_event(&mut fetched, &mut keyer, &later, start, 0.0, 0.0);
        assert_eq!(fetched.daily_totals().values().sum::<i64>(), 7);
        assert_eq!(fetched.hours.values().sum::<i64>(), 14);
        old.replace_interval(start, start + 86400.0, &fetched);
        assert_eq!(old.daily_totals().values().sum::<i64>(), 14);
        assert_eq!(old.hours.values().sum::<i64>(), 14);
        assert_eq!(old.fine.values().flat_map(|rows| rows.values()).sum::<i64>(), 14);
        assert!(old.valid_day_evidence());
    }


    #[test]
    fn explicit_cloud_marker_is_independent_of_headless_billing_and_missing_tokens() {
        for marker in [Value::Null,json!(""),json!("   "),json!("agent-1")] {
            let mut row=event_row(None);row["cloudAgentId"]=marker.clone();row["isHeadless"]=json!(true);
            row["kind"]=json!("USAGE_BASED");row["hostingType"]=json!("CLOUD");
            let (parsed,_)=events(&serde_json::to_vec(&json!({"totalUsageEventsCount":1,"usageEventsDisplay":[row]})).unwrap()).unwrap();
            assert_eq!(parsed[0].cloud_agent,marker==json!("agent-1"));
            assert!(!parsed[0].token_fields_complete,"absent categories remain unknown in usage-source wire");
        }
    }
    #[test]
    fn missing_noncloud_tokens_cannot_erase_complete_cloud_subset() {
        let now=1_800_000_000.0;let start=crate::util::midnight_days_before(now,89);
        let read=fetch_activity(synthetic_session("A"),start,1,DayKeyer::default(),now,|_,_| {
            let mut cloud=event_row(None);cloud["cloudAgentId"]=json!("agent-1");
            cloud["tokenUsage"]["cacheReadTokens"]=json!(0);cloud["tokenUsage"]["cacheWriteTokens"]=json!(0);
            Ok((serde_json::to_vec(&json!({"totalUsageEventsCount":2,"usageEventsDisplay":[cloud,event_row(None)]})).unwrap(),200))
        }).unwrap();
        let result=ActivityAccounts::default().applying(&read,DayKeyer::default().context());
        assert_eq!(result.accounts["A"].token_fields_complete,Some(false));
        assert_eq!(result.accounts["A"].cloud_token_fields_complete,Some(true));
        assert_eq!(result.accounts["A"].cloud_ledger.as_ref().unwrap().daily_totals().values().sum::<i64>(),110);
    }
    #[test]
    fn cloud_subset_stays_owned_across_account_switch_restart_and_legacy_backfill() {
        let now=1_800_000_000.0;let start=crate::util::midnight_days_before(now,89);
        let read=|subject:&str|fetch_activity(synthetic_session(subject),start,1,DayKeyer::default(),now,|_,_| {
            let mut cloud=event_row(Some(0.0));cloud["cloudAgentId"]=json!("agent-1");
            Ok((serde_json::to_vec(&json!({"totalUsageEventsCount":2,"usageEventsDisplay":[cloud,event_row(None)]})).unwrap(),200))
        }).unwrap();
        let a=read("A");let b=read("B");
        let first=ActivityAccounts::default().applying(&a,DayKeyer::default().context());
        let next=first.applying(&b,DayKeyer::default().context()).applying(&a,DayKeyer::default().context());
        let restored:ActivityAccounts=serde_json::from_slice(&serde_json::to_vec(&next).unwrap()).unwrap();
        assert!(restored.valid());assert_eq!(restored.accounts.len(),2);
        assert_eq!(restored.accounts["A"].cloud_ledger.as_ref().unwrap().daily_totals().values().sum::<i64>(),110);
        assert_eq!(restored.accounts["A"].ledger.daily_totals().values().sum::<i64>(),220);
        assert!(restored.refresh_start("A",now)>start);
        let mut old=serde_json::to_value(&restored).unwrap();
        for field in ["cloud_ledger","cloud_reported_cost","cloud_classified_since","token_fields_complete","cloud_token_fields_complete"] { old["accounts"]["A"].as_object_mut().unwrap().remove(field); }
        let legacy:ActivityAccounts=serde_json::from_value(old).unwrap();assert!(legacy.valid());
        assert_eq!(legacy.accounts["A"].cloud_ledger,None);assert_eq!(legacy.refresh_start("A",now),start);
        assert_eq!(legacy.accounts["B"].cloud_ledger,restored.accounts["B"].cloud_ledger);
    }

    #[test]
    fn corrected_partial_day_keeps_contained_prior_generation_and_survives_exact_refetch() {
        let now=1_800_000_000.0;let start=crate::util::midnight_days_before(now,89);
        let read=|cloud_input:i64,other_input:i64,through:f64| {
            fetch_activity(synthetic_session("A"),start,1,DayKeyer::default(),through,|_,_| {
                let mut cloud=event_row(Some(cloud_input as f64/100.0));cloud["cloudAgentId"]=json!("agent-1");
                cloud["tokenUsage"]=json!({"inputTokens":cloud_input,"outputTokens":0,"cacheReadTokens":0,"cacheWriteTokens":0});
                let mut other=event_row(Some(0.0));other["tokenUsage"]=json!({"inputTokens":other_input,"outputTokens":0,"cacheReadTokens":0,"cacheWriteTokens":0});
                Ok((serde_json::to_vec(&json!({"totalUsageEventsCount":2,"usageEventsDisplay":[cloud,other]})).unwrap(),200))
            }).unwrap()
        };
        let initial=read(100,20,now);let corrected=read(50,40,now+600.0);
        let first=ActivityAccounts::default().applying(&initial,DayKeyer::default().context());
        let next=first.applying(&corrected,DayKeyer::default().context());
        assert!(next.valid());let account=&next.accounts["A"];
        assert_eq!(account.cloud_ledger.as_ref().unwrap().qualified().daily_totals().values().sum::<i64>(),50);
        assert_eq!(account.cloud_ledger.as_ref().unwrap().overlapping_day_buckets.values().map(|b|b.models["synthetic"].input).sum::<i64>(),100,
            "previous partial-day cloud observations remain excluded evidence");
        assert_eq!(account.ledger.overlapping_day_buckets.values().map(|b|b.models["synthetic"].input).sum::<i64>(),120,
            "excluded cloud is bounded by its corresponding prior parent, not the corrected parent amount 90");
        let restored:ActivityAccounts=serde_json::from_slice(&serde_json::to_vec(&next).unwrap()).unwrap();
        let repeated=restored.applying(&corrected,DayKeyer::default().context());
        assert!(repeated.valid());assert_eq!(repeated.accounts["A"].cloud_ledger.as_ref().unwrap().qualified(),account.cloud_ledger.as_ref().unwrap().qualified());
        for charges in [false,true] {
            let mut invalid=restored.clone();let row=invalid.accounts.get_mut("A").unwrap();
            let ledger=if charges{row.cloud_reported_cost.as_mut().unwrap()}else{row.cloud_ledger.as_mut().unwrap()};
            let count=ledger.overlapping_day_buckets.values_mut().next().unwrap().models.values_mut().next().unwrap();
            if charges{count.cents+=1.0;}else{count.input=121;}
            assert!(!invalid.valid(),"excluded tokens and charges must remain contained in their same-generation parent");
        }
    }
    #[test]
    fn timezone_border_refetch_keeps_both_contexts_contained_without_rebucketing() {
        let first_start=crate::util::parse_timestamp_str("2026-10-12T18:15:00Z").unwrap();
        let through=first_start+7200.0;
        let read=|start:f64,zone:&str,end:f64|fetch_activity(synthetic_session("A"),start,1,
            DayKeyer::with_zone(Some(jiff::tz::TimeZone::get(zone).unwrap())),end,|_,_| {
                let mut row=event_row(Some(0.0));row["timestamp"]=json!(((first_start+300.0)*1000.0) as i64);row["cloudAgentId"]=json!("agent-1");
                Ok((serde_json::to_vec(&json!({"totalUsageEventsCount":1,"usageEventsDisplay":[row]})).unwrap(),200))
            }).unwrap();
        let nepali=read(first_start,"Asia/Kathmandu",through);
        let initial=ActivityAccounts::default().applying(&nepali,DayKeyer::with_zone(Some(jiff::tz::TimeZone::get("Asia/Kathmandu").unwrap())).context());
        let utc_start=(first_start/86400.0).floor()*86400.0;
        let utc=read(utc_start,"UTC",through+600.0);
        let changed=initial.applying(&utc,DayKeyer::with_zone(Some(jiff::tz::TimeZone::UTC)).context());
        assert!(changed.valid());let row=&changed.accounts["A"];
        assert!(row.cloud_ledger.as_ref().unwrap().overlapping_day_buckets.values().any(|b|b.context.time_zone=="Asia/Kathmandu"));
        assert!(row.cloud_ledger.as_ref().unwrap().day_buckets.values().all(|b|b.context.time_zone=="UTC"));
        let restored:ActivityAccounts=serde_json::from_slice(&serde_json::to_vec(&changed).unwrap()).unwrap();assert!(restored.valid());
        assert_eq!(restored.accounts["A"].cloud_ledger.as_ref().unwrap().qualified().daily_totals().values().sum::<i64>(),110);
    }
    #[test]
    fn fractional_leading_hour_is_preserved_as_unqualified_detail_and_never_zero_proof() {
        let start=crate::util::parse_timestamp_str("2026-10-12T18:15:00Z").unwrap();
        let through=start+600.0;
        let read=fetch_activity(synthetic_session("A"),start,1,DayKeyer::with_zone(Some(jiff::tz::TimeZone::get("Asia/Kathmandu").unwrap())),through,|_,_| {
            let mut row=event_row(Some(0.0));row["timestamp"]=json!(((start-300.0)*1000.0) as i64);row["cloudAgentId"]=json!("agent-1");
            Ok((serde_json::to_vec(&json!({"totalUsageEventsCount":1,"usageEventsDisplay":[row]})).unwrap(),200))
        }).unwrap();
        let accounts=ActivityAccounts::default().applying(&read,DayKeyer::with_zone(Some(jiff::tz::TimeZone::get("Asia/Kathmandu").unwrap())).context());
        assert!(accounts.valid());let cloud=accounts.accounts["A"].cloud_ledger.as_ref().unwrap();
        assert!(cloud.day_buckets.is_empty());assert_eq!(cloud.hours.values().sum::<i64>(),110);
        assert!(cloud_ledger_has_evidence(cloud));
        let mut state=crate::engine::test_state();state.cursor_activity_accounts=std::sync::Arc::new(accounts);
        let wire=crate::usage_tracking::view(&state);let row=wire["rows"].as_array().unwrap().iter().find(|r|r["lane"]=="cloud").unwrap();
        assert!(row["tokens"].is_null(),"the leading UTC hour must not become a fabricated dated zero");
    }
    #[test]
    fn excluded_cloud_evidence_must_match_the_same_parent_evidence_domain() {
        let now=1_800_000_000.0;
        let ledger=|n| {let mut l=Ledger::default();l.record(&mut DayKeyer::default(),now-300.0,"synthetic",&Counts{input:n,requests:1,..Default::default()},None,0.0,0.0);l};
        let parent=ledger(20);let mut child=ledger(10);
        let primary=ActivityAccount{subject:"A".into(),ledger:parent.clone(),cloud_ledger:Some(child.clone()),
            reported_cost:Ledger::default(),cloud_reported_cost:Some(Ledger::default()),cloud_classified_since:Some(now-86400.0),
            covered_since:Some(now-86400.0),fetched_through:Some(now),token_fields_complete:Some(true),cloud_token_fields_complete:Some(true),hourly_covered_since:None,day_coverage:None};
        assert!(primary.valid_cloud_subset());
        child.overlapping_day_buckets=std::mem::take(&mut child.day_buckets);child.days.clear();
        let mut mismatched=primary.clone();mismatched.cloud_ledger=Some(child.clone());
        assert!(!mismatched.valid_cloud_subset(),"primary parent counts cannot certify an excluded child generation");
        mismatched.ledger.overlapping_day_buckets=parent.day_buckets.clone();assert!(mismatched.valid_cloud_subset());
        let mut raw=Ledger::default();raw.add("unresolved date","synthetic",&Counts{input:10,..Default::default()});
        mismatched.cloud_ledger=Some(raw.clone());assert!(!mismatched.valid_cloud_subset());
        mismatched.ledger.add("unresolved date","synthetic",&Counts{input:20,..Default::default()});assert!(mismatched.valid_cloud_subset());
        let mut excluded=Ledger::default();excluded.overlapping_legacy_days=raw.days;
        mismatched.cloud_ledger=Some(excluded.clone());assert!(!mismatched.valid_cloud_subset());
        mismatched.ledger.overlapping_legacy_days=excluded.overlapping_legacy_days;assert!(mismatched.valid_cloud_subset());
        let mut malformed=primary;let child=malformed.cloud_ledger.as_mut().unwrap();let bucket=child.day_buckets.values_mut().next().unwrap();
        let known=*bucket.models.get("synthetic").unwrap();bucket.models.insert("different model".into(),known);
        child.days.get_mut(&bucket.label).unwrap().insert("different model".into(),known);
        assert!(!malformed.valid_cloud_subset(),"an equal-sized different model is not a contained subset");
    }

    #[test]
    fn saved_cloud_subset_cannot_exceed_parent_counts_charges_or_coverage() {
        let now=1_800_000_000.0;let start=crate::util::midnight_days_before(now,89);
        let read=fetch_activity(synthetic_session("A"),start,1,DayKeyer::default(),now,|_,_| {
            let mut event=event_row(Some(2.0));event["cloudAgentId"]=json!("agent-1");
            Ok((serde_json::to_vec(&json!({"totalUsageEventsCount":1,"usageEventsDisplay":[event]})).unwrap(),200))
        }).unwrap();
        let saved=ActivityAccounts::default().applying(&read,DayKeyer::default().context());
        let reload=|state:&ActivityAccounts|serde_json::from_slice::<ActivityAccounts>(&serde_json::to_vec(state).unwrap()).unwrap();
        assert!(reload(&saved).valid(),"valid partial-day subsets survive serialization");
        let mut early=saved.clone();early.accounts.get_mut("A").unwrap().cloud_classified_since=Some(start-1.0);
        assert!(!reload(&early).valid(),"no zero may certify time before parent coverage");
        let mut empty=saved.clone();empty.accounts.get_mut("A").unwrap().cloud_classified_since=Some(now);
        assert!(!reload(&empty).valid(),"an empty interval cannot certify a cloud zero");
        for cost in [false,true] {
            let mut bad=saved.clone();let account=bad.accounts.get_mut("A").unwrap();
            let ledger=if cost {account.cloud_reported_cost.as_mut().unwrap()}else{account.cloud_ledger.as_mut().unwrap()};
            let bucket=ledger.day_buckets.values_mut().next().unwrap();
            let model=bucket.models.keys().next().unwrap().clone();
            let count=bucket.models.get_mut(&model).unwrap();
            if cost {count.cents+=1.0;}else{count.input+=1;}
            let raw=ledger.days.get_mut(&bucket.label).unwrap().get_mut(&model).unwrap();
            if cost {raw.cents+=1.0;}else{raw.input+=1;}
            assert!(ledger.valid_day_evidence(),"corruption is internally valid but not a parent subset");
            assert!(!reload(&bad).valid(),"cloud token/charge amounts may never exceed this account's parent");
        }
        let mut legacy=saved;let account=legacy.accounts.get_mut("A").unwrap();
        account.cloud_ledger=None;account.cloud_reported_cost=None;account.cloud_classified_since=None;
        account.token_fields_complete=None;account.cloud_token_fields_complete=None;
        assert!(reload(&legacy).valid(),"legacy unknown attribution remains readable");
    }

    #[test]
    fn summary_with_bonus_beyond_plan() {
        let report = report(include_bytes!("../fixtures/cursor-usage-summary.json")).unwrap();
        let ids: Vec<&str> = report.entries.iter().map(|e| e.id.as_str()).collect();
        assert_eq!(ids, ["cursor/plan", "auto/plan", "api/plan"]);
        assert_eq!(report.entries[0].window.used, Some(100.0));
        assert_eq!(report.entries[0].window.label(), "Billing cycle");
        assert_eq!(report.plan.as_deref(), Some("Pro+"));
        assert_eq!(report.details[0].value, "$100.00 · 3.5× included");
        assert!(report.details[0].help.as_deref().unwrap().contains("not the subscription price"));
        assert_eq!(report.details[1].value, "$12.50");
        assert_eq!(report.promotions[0].kind, PromoKind::Bonus);
        assert!(!report.promotions[0].actionable);
    }

    #[test]
    fn ratio_only_and_unrecognized() {
        let report = report(br#"{"individualUsage":{"plan":{"used":250,"limit":1000}}}"#).unwrap();
        assert_eq!(report.entries[0].window.used, Some(25.0));
        assert!(super::report(br#"{"individualUsage":{}}"#).is_err());
        let demand = super::report(br#"{"individualUsage":{"plan":{"used":1,"limit":4},"onDemand":{"enabled":true,"used":5,"limit":10}}}"#).unwrap();
        assert_eq!(demand.entries.last().unwrap().id, "on_demand/plan");
    }

    #[test]
    fn usage_events() {
        let bytes = include_bytes!("../fixtures/cursor-events.json");
        assert!(events(bytes).is_err(), "malformed events cannot silently become complete coverage");
        let mut fixture:Value=serde_json::from_slice(bytes).unwrap();
        fixture["usageEventsDisplay"].as_array_mut().unwrap().pop(); fixture["totalUsageEventsCount"]=json!(2);
        let (events, total) = events(&serde_json::to_vec(&fixture).unwrap()).unwrap();
        assert_eq!(total, 2);
        assert_eq!(events.len(), 2);
        assert_eq!(events[0].model, "example-model");
        assert_eq!(events[0].counts.cache_read, 100);
        assert_eq!(events[0].counts.cents, 2.5);
        assert_eq!(events[1].model, "unknown");
        assert_eq!(events[1].counts.input, 40);
    }

    #[test]
    fn sqlite_busy_cannot_hold_up_the_publication_check() {
        let path = std::env::temp_dir().join(format!("meter-cursor-lock-{}.db", uuid::Uuid::new_v4()));
        let writer = rusqlite::Connection::open(&path).unwrap();
        writer.execute_batch("CREATE TABLE ItemTable (key TEXT PRIMARY KEY, value TEXT);
            INSERT INTO ItemTable VALUES ('cursorAuth/accessToken', 'x.eyJzdWIiOiJpc3N1ZXJ8c3ViamVjdCJ9.y');
            BEGIN EXCLUSIVE;").unwrap();
        let started = std::time::Instant::now();
        assert!(Session::load_at(&path, std::time::Duration::ZERO).is_err());
        assert!(started.elapsed() < std::time::Duration::from_secs(1), "busy publication check must not use the normal 2-second retry");
        writer.execute_batch("ROLLBACK").unwrap();
        assert_eq!(Session::load_at(&path, std::time::Duration::ZERO).unwrap().subject, "issuer|subject");
        drop(writer);
        let _ = std::fs::remove_file(path);
    }

    #[test]
    fn cursor_quota_receipt_rejects_rotation_signout_and_expiry_even_for_same_subject() {
        let original = Session { subject: "issuer|same-suffix".into(), user_id: "same-suffix".into(),
            access_token: "synthetic-original".into(), expires_at: Some(1200.0) };
        let rotated = Session { access_token: "synthetic-rotated".into(), ..original.clone() };
        let other = Session { subject: "other|same-suffix".into(), ..original.clone() };
        assert_eq!(original.quota_identity(), rotated.quota_identity());
        assert_ne!(original.quota_identity().key(), other.quota_identity().key());
        assert!(validate_quota_publication(&original, || Ok(original.clone()), 1000.0).is_ok());
        assert!(validate_quota_publication(&original, || Ok(rotated), 1000.0).is_err());
        assert!(validate_quota_publication(&original, || Ok(other), 1000.0).is_err());
        assert!(validate_quota_publication(&original, || Err(not_signed_in()), 1000.0).is_err());
        assert!(validate_quota_publication(&original, || Ok(original.clone()), 1200.0).is_err());
    }

    #[test]
    fn session_from_jwt() {
        // {"sub":"auth0|user_abc","exp":1790000000}
        let payload = "eyJzdWIiOiJhdXRoMHx1c2VyX2FiYyIsImV4cCI6MTc5MDAwMDAwMH0";
        let session = Session::from_token(&format!("h.{payload}.s")).unwrap();
        assert_eq!(session.user_id, "user_abc");
        assert_eq!(session.expires_at, Some(1_790_000_000.0));
        assert!(session.cookie().starts_with("WorkosCursorSessionToken=user_abc%3A%3A"));
        assert!(Session::from_token("not-a-jwt").is_none());
        assert!(Session::from_token(&format!("h.{payload}.s.extra")).is_none());
        // {"sub":"auth0|user_abc","exp":null} -> explicit null exp must still be rejected
        let null_exp = "eyJzdWIiOiJhdXRoMHx1c2VyX2FiYyIsImV4cCI6bnVsbH0";
        assert!(Session::from_token(&format!("h.{null_exp}.s")).is_none());
    }
}
