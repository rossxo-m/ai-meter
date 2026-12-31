//! The `ai-meter.snapshot/1` document (docs/SNAPSHOT.md), built from this PC's own readings and
//! written atomically to `%USERPROFILE%\.claude\ai-meter.json`. Credentials, cookies, CSRF tokens
//! and message text never appear in it.

use crate::activity::{CachedAccount, Ledger};
use crate::model::{Entry, Promotion, Provider, UsageReport, Window};
use crate::runway::Runway;
use crate::util::{ai_meter_dir, atomic_write, claude_config_dir, iso, parse_timestamp, round1};
use serde_json::{json, Map, Value};

pub const SCHEMA: &str = "ai-meter.snapshot/1";

pub fn file_path() -> std::path::PathBuf {
    claude_config_dir().join("ai-meter.json")
}

/// Stable random id per install, shared with the macOS app's format (`~/.ai-meter/device-id`).
pub fn device_id() -> String {
    let path = ai_meter_dir().join("device-id");
    if let Ok(text) = std::fs::read_to_string(&path) {
        let id = text.trim().to_string();
        if !id.is_empty() {
            return id;
        }
    }
    let id = uuid::Uuid::new_v4().to_string().to_uppercase();
    let _ = atomic_write(&path, id.as_bytes());
    id
}

pub fn device_name() -> String {
    std::env::var("COMPUTERNAME").map(|n| n.to_lowercase()).unwrap_or_else(|_| "windows-pc".into())
}

pub fn device(id: &str, name: &str) -> Value {
    json!({"id": id, "name": name, "platform": "windows", "app_version": crate::APP_VERSION, "build": crate::build_info::metadata()})
}

/// One provider's reading as the engine holds it.
pub struct MeterReading<'a> {
    pub provider: Provider,
    pub report: Option<&'a UsageReport>,
    pub updated_at: Option<f64>,
    pub error: Option<&'a str>,
}

impl MeterReading<'_> {
    /// Failed, older than ten minutes, or stamped in the future because the clock moved back.
    pub fn stale(&self, now: f64) -> bool {
        self.error.is_some() || self.report.is_some_and(|report| report.source_unavailable || report.quota_unconfirmed) || self.updated_at.is_some_and(|u| !(-crate::sync::PEER_CLOCK_SKEW..=600.0).contains(&(now - u)))
    }

    pub fn headline(&self) -> Option<&Entry> {
        self.report.and_then(UsageReport::preferred_entry)
    }

    /// Stale data or a passed reset makes runway and budget estimates unreliable.
    pub fn uncertain(&self, now: f64) -> bool {
        self.stale(now) || self.headline().and_then(|e| e.window.resets_at).map(|r| r <= now).unwrap_or(false)
    }

    pub fn status(&self, now: f64) -> &'static str {
        if self.error.is_some() {
            "error"
        } else if self.report.is_none() {
            "pending"
        } else if self.stale(now) {
            "stale"
        } else {
            "ok"
        }
    }
}

/// A short label for a window relative to the provider's main limit (ProviderMeter.label(for:)).
pub fn window_label(entry: &Entry, main_bucket: Option<&str>, headline: Option<&Entry>) -> String {
    if Some(entry.bucket_id.as_str()) == main_bucket {
        return entry.window.label();
    }
    if entry.window.period_name.is_some() || headline.map(|h| h.window.label() == entry.window.label()).unwrap_or(false) {
        return entry.bucket_name.clone();
    }
    format!("{} · {}", entry.bucket_name, entry.window.label())
}

pub fn window_json(entry: &Entry, label: &str) -> Value {
    json!({
        "id": entry.id, "bucket": entry.bucket_id, "label": label,
        "used_pct": entry.window.used.map(round1),
        "duration_min": entry.window.duration_min,
        "period_name": entry.window.period_name,
        "resets_at": entry.window.resets_at.map(iso),
    })
}

/// Parses a snapshot window back into an entry (for peers' readings).
pub fn window_from_json(value: &Value) -> Option<(Entry, String)> {
    let id = value.get("id")?.as_str()?.to_string();
    let bucket = value.get("bucket").and_then(Value::as_str).unwrap_or("").to_string();
    let label = value.get("label").and_then(Value::as_str).unwrap_or("").to_string();
    let window = Window::new(
        value.get("used_pct").and_then(Value::as_f64),
        value.get("duration_min").and_then(Value::as_i64),
        value.get("resets_at").and_then(parse_timestamp),
        None,
    );
    Some((Entry { id, bucket_id: bucket.clone(), bucket_name: bucket, window }, label))
}

/// New readers retain original evidence only with a valid invalidation marker. Older readers
/// see unknown current percentages in `windows`, including through a staggered app update.
pub fn quota_windows_from_json(value: &Value, observed_at: Option<f64>, now: f64) -> (Vec<(Entry, String)>, Option<f64>, bool, Option<f64>) {
    let marker = value.get("announced_reset_at").filter(|v| !v.is_null());
    let announced = marker.and_then(Value::as_f64)
        .filter(|date| date.is_finite() && observed_at.is_some_and(|at| *date > at) && *date <= now);
    let conflict = value.get("quota_unconfirmed").filter(|v| !v.is_null());
    let quota_unconfirmed = conflict.is_some_and(|v| v != &Value::Bool(false));
    let cutoff = value.get("quota_unconfirmed_at").and_then(Value::as_f64)
        .filter(|date| date.is_finite() && observed_at.is_some_and(|at| *date >= at) && *date <= now);
    let valid_conflict = conflict == Some(&Value::Bool(true)) && cutoff.is_some()
        && value.get("source_unavailable").and_then(Value::as_bool) == Some(true);
    let list = if announced.is_some() || valid_conflict { value.get("reported_windows").or_else(|| value.get("windows")) } else { value.get("windows") };
    let mut windows: Vec<_> = list.and_then(Value::as_array).into_iter().flatten().filter_map(window_from_json).collect();
    if (marker.is_some() && announced.is_none()) || (quota_unconfirmed && !valid_conflict) {
        for (entry, _) in &mut windows { entry.window.used = None; }
    }
    (windows, announced, quota_unconfirmed, valid_conflict.then_some(cutoff).flatten())
}

fn invalidate_wire_windows(value: &mut Value, announced_at: Option<f64>, quota_unconfirmed: bool, conflict_at: Option<f64>) {
    if let Some(date) = announced_at { value["announced_reset_at"] = json!(date); }
    if !quota_unconfirmed && announced_at.is_none() { return; }
    if quota_unconfirmed {
        value["quota_unconfirmed"] = json!(true);
        if let Some(date) = conflict_at { value["quota_unconfirmed_at"] = json!(date); }
        value["source_unavailable"] = json!(true);
    }
    value["reported_windows"] = value["windows"].clone();
    for window in value["windows"].as_array_mut().into_iter().flatten() { window["used_pct"] = Value::Null; }
}

pub fn runway_json(headline: &Entry, runway: &Runway) -> Value {
    json!({
        "window": headline.id,
        "remaining_pct": round1(runway.remaining_percent),
        "hours_to_reset": round1(runway.hours_to_reset),
        "hours_to_empty": runway.hours_to_empty.map(round1),
        "pace_ratio": runway.pace_ratio.map(|p| (p * 100.0).round() / 100.0),
        "state": runway.state.id(),
    })
}

pub fn provider_json(reading: &MeterReading, now: f64) -> Value {
    let report = reading.report;
    let headline = reading.headline();
    let main = report.and_then(|r| crate::model::main_bucket(&r.entries));
    let windows: Vec<Value> = report
        .map(|r| r.entries.iter().map(|e| window_json(e, &window_label(e, main, headline))).collect())
        .unwrap_or_default();
    let runway = match headline {
        Some(h) if !reading.uncertain(now) => Runway::new(&h.window, now).map(|r| runway_json(h, &r)).unwrap_or(Value::Null),
        _ => Value::Null,
    };
    let mut value = json!({
        "provider": reading.provider.id(),
        "status": reading.status(now),
        "error": reading.error,
        "updated_at": reading.updated_at.map(iso),
        "observed_at": report.and_then(|r| r.observed_at).or(reading.updated_at),
        "quota_source": report.and_then(|r| r.quota_source.clone()),
        "plan": report.and_then(|r| r.plan.clone()),
        "account": report.and_then(|r| r.account.clone()),
        "account_uuid": report.and_then(|r| r.account_uuid.clone()),
        // A synced reading shown here; peers skip it so their own reading is not echoed back.
        "source_device": report.and_then(|r| r.source_device.clone()),
        "account_type": report.and_then(|r| r.account_type.clone()),
        "workspace": report.and_then(|r| r.workspace.clone()),
        "codex_credits": report.and_then(|r| r.codex_credits.as_ref()),
        "headline": headline.map(|h| h.id.clone()),
        "windows": windows,
        "runway": runway,
        "details": report.map(|r| r.details.iter().map(|d| json!({"label": d.label, "value": d.value})).collect::<Vec<_>>()).unwrap_or_default(),
        "promotions": report.map(|r| r.promotions.iter().map(promotion_json).collect::<Vec<_>>()).unwrap_or_default(),
    });
    if let Some(identity) = report.and_then(|r| r.quota_identity.as_ref()).filter(|id| id.provider() == reading.provider && id.valid()) {
        value["account_identity"] = crate::typed_peer::identity_json(identity);
        value["source_unavailable"] = json!(reading.error.is_some() || report.is_some_and(|r| r.source_unavailable));
    }
    if let Some(org) = report.and_then(|r| r.organization_uuid.as_deref()) {
        value["organization_uuid"] = json!(org);
    }
    let announced = report.and_then(|r| r.announced_reset_at)
        .filter(|date| date.is_finite() && reading.updated_at.is_some_and(|at| *date > at) && *date <= now);
    let quota_unconfirmed = report.is_some_and(|report| report.quota_unconfirmed);
    invalidate_wire_windows(&mut value, announced, quota_unconfirmed, report.and_then(|report| report.quota_unconfirmed_at));
    if announced.is_some() || quota_unconfirmed { value["runway"] = Value::Null; }
    value
}

/// Preserve failed credit observations; legacy cached duplicates have no freshness flag.
/// Explicit cached freshness wins because serialized timestamps can lose subsecond precision.
pub fn mark_failed_codex_credits(doc: &mut Value) {
    let mut failed = Vec::new();
    let mut unavailable = false;
    for provider in doc.get_mut("providers").and_then(Value::as_array_mut).into_iter().flatten() {
        if provider.get("provider").and_then(Value::as_str) != Some("codex") { continue; }
        let failed_read = provider.get("status").and_then(Value::as_str) != Some("ok");
        let stale = failed_read || provider.pointer("/codex_credits/stale").and_then(Value::as_bool) == Some(true);
        if failed_read {
            if let (Some(email), Some(updated)) = (provider.get("account").and_then(Value::as_str), provider.get("updated_at").filter(|v| !v.is_null())) {
                failed.push((email.to_string(), updated.clone()));
            }
        }
        if stale {
            if let Some(credits) = provider.get_mut("codex_credits").and_then(Value::as_object_mut) {
                credits.insert("stale".into(), json!(true));
            }
        }
        if stale || provider.get("codex_credits").and_then(crate::model::CodexCredits::from_json).map_or(true, |c| !c.actionable()) {
            unavailable = true;
            disable_credit_promotion(provider.get_mut("promotions"));
        }
    }
    for account in doc.get_mut("codex_accounts").and_then(Value::as_array_mut).into_iter().flatten() {
        let matches = failed.iter().any(|(email, updated)| account.get("email").and_then(Value::as_str).is_some_and(|a| a.eq_ignore_ascii_case(email))
            && account.get("updated_at") == Some(updated));
        if matches {
            if let Some(credits) = account.get_mut("codex_credits").and_then(Value::as_object_mut) {
                if !credits.contains_key("stale") { credits.insert("stale".into(), json!(true)); }
            }
        }
    }
    if unavailable { disable_credit_promotion(doc.get_mut("promotions")); }
}

fn disable_credit_promotion(promotions: Option<&mut Value>) {
    for promotion in promotions.and_then(Value::as_array_mut).into_iter().flatten() {
        if matches!(promotion.get("id").and_then(Value::as_str), Some("codex/credits" | "codex/usage-credits")) {
            promotion["actionable"] = json!(false);
        }
    }
}

pub fn promotion_json(promotion: &Promotion) -> Value {
    json!({
        "id": promotion.id, "provider": promotion.provider.id(), "kind": promotion.kind.id(),
        "title": promotion.title, "value": promotion.value,
        "expires": promotion.expires.map(iso), "date": promotion.date.map(iso),
        "url": promotion.url, "actionable": promotion.actionable,
    })
}

/// A cached login (`codex_accounts` / `claude_accounts`). `device` is null for this PC's own reads.
pub fn account_json(account: &CachedAccount, with_history: bool) -> Value {
    let main = crate::model::main_bucket(&account.entries);
    let mut value = json!({
        "email": account.email,
        "plan": account.plan,
        "account_type": account.account_type,
        "workspace": account.workspace,
        "updated_at": iso(account.updated_at),
        "observed_at": account.updated_at,
        "quota_source": account.quota_source,
        "announced_reset_at": account.announced_reset_at,
        "device": account.device,
        "account_uuid": account.account_uuid,
        "source_unavailable": account.source_unavailable,
        "windows": account.entries.iter().map(|e| window_json(e, &window_label(e, main, None))).collect::<Vec<_>>(),
    });
    if let Some(org) = account.organization_uuid.as_deref() {
        value["organization_uuid"] = json!(org);
    }
    if with_history {
        value["codex_credits"] = json!(account.codex_credits);
        value["available_resets"] = json!(account.available_reset_count);
        value["history"] = json!(account.token_usage.as_ref().map(|u| json!({"lifetime_tokens": u.lifetime_tokens, "daily": u.daily})));
    }
    invalidate_wire_windows(&mut value, account.announced_reset_at.filter(|date| date.is_finite() && *date > account.updated_at), account.quota_unconfirmed, account.quota_unconfirmed_at);
    value
}

pub fn codex_account_json(account: &CachedAccount) -> Value {
    account_json(account, true)
}

/// `{ "2026-09-26T14Z": { provider: tokens } }` for the last eight days, in UTC hour keys.
pub fn device_hours(ledgers: &[(&str, &Ledger)], now: f64) -> Value {
    let cutoff = crate::util::utc_hour_key(now - 8.0 * 86_400.0);
    let mut hours: Map<String, Value> = Map::new();
    for (provider, ledger) in ledgers {
        for (hour, tokens) in ledger.hours.range(cutoff.clone()..) {
            let utc = if hour.ends_with('Z') { Some(hour.clone()) } else {
                crate::util::local_hour_secs(hour).map(crate::util::utc_hour_key)
            };
            let Some(utc) = utc else { continue };
            let slot = hours.entry(utc).or_insert_with(|| Value::Object(Map::new()));
            let entry = slot.as_object_mut().unwrap().entry(provider.to_string()).or_insert(json!(0));
            *entry = json!(entry.as_i64().unwrap_or(0) + tokens);
        }
    }
    Value::Object(hours)
}

/// `{ day: { model: counts } }`.
pub fn model_days(ledger: &Ledger) -> Value {
    let mut days = Map::new();
    for (day, models) in &ledger.days {
        let mut entry = Map::new();
        for (model, c) in models {
            entry.insert(model.clone(), json!({
                "input": c.input, "output": c.output, "cache_read": c.cache_read, "cache_write": c.cache_write,
                "requests": c.requests, "cents": round1(c.cents),
            }));
        }
        days.insert(day.clone(), Value::Object(entry));
    }
    Value::Object(days)
}

/// `{ day: { provider: { model: counts } } }` for this device's local transcripts.
pub fn device_days(claude: Option<&Ledger>, codex: Option<&Ledger>) -> Value {
    let mut days: Map<String, Value> = Map::new();
    for (provider, ledger) in [("claude", claude), ("codex", codex)] {
        let Some(ledger) = ledger else { continue };
        if let Value::Object(per_day) = model_days(ledger) {
            for (day, models) in per_day {
                let slot = days.entry(day).or_insert_with(|| Value::Object(Map::new()));
                slot.as_object_mut().unwrap().insert(provider.into(), models);
            }
        }
    }
    Value::Object(days)
}

/// `{ day: { provider: { working-folder: tokens } } }`, compatible with the macOS peer.
pub fn device_projects(ledgers: &[(&str, &Ledger)], now: f64) -> Value {
    let cutoff = crate::util::day_key(crate::util::midnight_days_before(now, 90));
    let mut days: Map<String, Value> = Map::new();
    for (provider, ledger) in ledgers {
        for (day, projects) in ledger.projects.range(cutoff.clone()..) {
            days.entry(day.clone()).or_insert_with(|| Value::Object(Map::new()))
                .as_object_mut().unwrap().insert(provider.to_string(), json!(projects));
        }
    }
    Value::Object(days)
}

/// Existing-wire corrections for buckets that have become empty after a rescan.
/// Daily keys use this producer's calendar; subday keys are UTC. Never retract an
/// unknown gap, a partial/open bucket, or history outside this export's retention.
pub fn verified_empty_buckets(activity: &mut Value, ledgers: &[(&str, &Ledger)], coverage: &Value, now: f64) {
    use chrono::{Local, TimeZone};
    for (provider, _) in ledgers {
        let Some(evidence) = coverage.get(*provider) else { continue };
        for (field, resolution, seconds, cutoff) in [
            ("device", "daily", 86_400.0, f64::NEG_INFINITY), // Daily export retains all available history.
            ("device_projects", "daily", 86_400.0, crate::util::midnight_days_before(now, 90)),
            ("device_hours", "hourly", 3_600.0, now - crate::activity::HOUR_DAYS as f64 * 86_400.0),
            ("device_fine", "fine", 300.0, now - crate::activity::FINE_HOURS * 3_600.0),
        ] {
            // Explicit arrays, including [], are authoritative even when status is partial.
            let ranges: Vec<&Value> = if let Some(intervals) = evidence.get(format!("{resolution}_intervals")) {
                intervals.as_array().map(|a| a.iter().collect()).unwrap_or_default()
            } else if evidence["status"] == "complete" {
                evidence.get(resolution).into_iter().collect()
            } else { vec![] };
            for range in ranges {
                let (Some(since), Some(through)) = (range.get("since").and_then(parse_timestamp), range.get("through").and_then(parse_timestamp)) else { continue };
                if since > through || through > now { continue; }
                let since = since.max(cutoff);
                let daily = resolution == "daily";
                let mut start = if daily { crate::util::midnight_days_before(since, 0) }
                    else { (since / seconds).floor() * seconds };
                while start < through {
                    let (key, end) = if daily {
                        let Some(date) = Local.timestamp_opt(start as i64, 0).single().and_then(|d| d.date_naive().succ_opt()) else { break };
                        let Some(next) = date.and_hms_opt(0, 0, 0).and_then(|d| Local.from_local_datetime(&d).earliest()) else { break };
                        (crate::util::day_key(start), next.timestamp() as f64)
                    } else {
                        (if resolution == "hourly" { crate::util::utc_hour_key(start) } else { crate::util::utc_fine_key(start) }, start + seconds)
                    };
                    if end <= start { break; }
                    if start >= since && end <= through {
                        if let Some(buckets) = activity.get_mut(field).and_then(Value::as_object_mut) {
                            // Observed values already exported above always win over placeholders.
                            buckets.entry(key).or_insert_with(|| json!({})).as_object_mut().unwrap()
                                .entry(provider.to_string()).or_insert_with(|| if resolution == "hourly" { json!(0) } else { json!({}) });
                        }
                    }
                    start = end;
                }
            }
        }
    }
}

/// Everything except `generated_at` is compared to decide whether a write is needed.
pub struct Document {
    pub body: Value,
}

impl Document {
    pub fn with_timestamp(&self, now: f64) -> Value {
        let mut body = self.body.clone();
        if let Some(object) = body.as_object_mut() {
            object.insert("generated_at".into(), Value::String(iso(now)));
        }
        body
    }
}

/// `{ "2026-09-26T14:35Z": { provider: { model: tokens } } }`: 5-minute buckets of the last
/// 48 hours from this device's local logs, in UTC keys.
pub fn device_fine(ledgers: &[(&str, &Ledger)], now: f64) -> Value {
    let cutoff = crate::util::utc_fine_key(now - crate::activity::FINE_HOURS * 3_600.0);
    let mut buckets: Map<String, Value> = Map::new();
    for (provider, ledger) in ledgers {
        for (key, models) in ledger.fine.range(cutoff.clone()..) {
            let utc = if key.ends_with('Z') { Some(key.clone()) } else {
                crate::util::local_fine_secs(key).map(crate::util::utc_fine_key)
            };
            let Some(utc) = utc else { continue };
            let slot = buckets.entry(utc).or_insert_with(|| Value::Object(Map::new()));
            let per_provider = slot.as_object_mut().unwrap().entry(provider.to_string()).or_insert_with(|| Value::Object(Map::new()));
            let map = per_provider.as_object_mut().unwrap();
            for (model, tokens) in models {
                let entry = map.entry(model.clone()).or_insert(json!(0));
                *entry = json!(entry.as_i64().unwrap_or(0) + tokens);
            }
        }
    }
    Value::Object(buckets)
}

/// Writes atomically, then limits the file to the signed-in user.
pub fn write(document: &Value) -> std::io::Result<()> {
    let data = serde_json::to_vec_pretty(document).map_err(std::io::Error::other)?;
    let path = file_path();
    atomic_write(&path, &data)?;
    crate::util::restrict_to_user(&path);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::Window;

    #[test]
    fn unconfirmed_quota_wire_preserves_raw_evidence_but_legacy_capacity_stays_unknown() {
        let mut cache = crate::activity::AccountCache::default();
        let report = UsageReport { account: Some("conflict@example.com".into()), observed_at: Some(9_990.0), quota_unconfirmed: true, quota_unconfirmed_at: Some(10_000.0),
            entries: vec![Entry { id: "claude/weekly_all".into(), bucket_id: "claude".into(), bucket_name: "Claude".into(),
                window: Window::new(Some(90.0), Some(10_080), Some(20_000.0), None) }], ..Default::default() };
        cache.record(&report, 10_000.0, None);
        let wire = account_json(&cache.accounts[0], false);
        assert_eq!(wire["quota_unconfirmed"], true);
        assert_eq!(wire["source_unavailable"], true);
        assert!(wire["windows"][0]["used_pct"].is_null());
        assert_eq!(wire["reported_windows"][0]["used_pct"], 90.0);
        let (windows, announced, conflict, cutoff) = quota_windows_from_json(&wire, Some(9_990.0), 10_000.0);
        assert_eq!(announced, None);
        assert!(conflict);
        assert_eq!(cutoff, Some(10_000.0));
        assert_eq!(windows[0].0.window.used, Some(90.0));
        for (flag, unavailable) in [(json!("true"), json!(true)), (json!(true), json!(false))] {
            let mut malformed = wire.clone();
            malformed["quota_unconfirmed"] = flag; malformed["source_unavailable"] = unavailable;
            malformed["windows"][0]["used_pct"] = json!(90.0);
            let (windows, _, conflict, _) = quota_windows_from_json(&malformed, Some(9_990.0), 10_000.0);
            assert!(conflict);
            assert_eq!(windows[0].0.window.used, None);
        }
        for cutoff in [Value::Null, json!("bad"), json!(9_989.0), json!(10_001.0)] {
            let mut malformed = wire.clone(); malformed["quota_unconfirmed_at"] = cutoff;
            malformed["windows"][0]["used_pct"] = json!(90.0);
            let (windows, _, conflict, restored_cutoff) = quota_windows_from_json(&malformed, Some(9_990.0), 10_000.0);
            assert!(conflict);
            assert_eq!(restored_cutoff, None);
            assert_eq!(windows[0].0.window.used, None);
        }
        let provider = provider_json(&MeterReading { provider: Provider::Claude, report: Some(&report),
            updated_at: Some(9_990.0), error: None }, 10_000.0);
        assert_eq!(provider["quota_unconfirmed_at"], 10_000.0);
        assert!(provider["windows"][0]["used_pct"].is_null());
        let peer = crate::sync::Peer::from_doc(json!({"schema": SCHEMA, "device": {"id": "synthetic"},
            "claude_accounts": [wire]}), 10_000.0).unwrap();
        assert_eq!(peer.accounts[0].1.entries[0].window, cache.accounts[0].entries[0].window);
        assert!(peer.accounts[0].1.quota_unconfirmed);
        assert_eq!(peer.accounts[0].1.quota_unconfirmed_at, Some(10_000.0));
        assert_eq!(peer.accounts[0].1.remaining(10_000.0), None);
    }

    #[test]
    fn announced_wire_capacity_is_unknown_for_legacy_readers_and_originals_are_separate() {
        let mut cache = crate::activity::AccountCache::default();
        let report = UsageReport { account: Some("saved@example.com".into()), observed_at: Some(1_000.25),
            quota_source: Some("claude_desktop".into()), entries: vec![Entry { id: "claude/weekly_all".into(),
                bucket_id: "claude".into(), bucket_name: "Claude".into(),
                window: Window::new(Some(70.0), Some(10_080), Some(20_000.0), None) }], ..Default::default() };
        cache.record(&report, 9_000.0, None);
        let account = &mut cache.accounts[0];
        account.announced_reset_at = Some(1_500.0);
        let wire = account_json(account, false);
        assert_eq!(wire["observed_at"], 1_000.25);
        assert_eq!(wire["quota_source"], "claude_desktop");
        assert!(wire["windows"][0]["used_pct"].is_null());
        assert_eq!(wire["windows"][0]["resets_at"], crate::util::iso(20_000.0));
        assert_eq!(wire["reported_windows"][0]["used_pct"], 70.0);
        let (windows, invalidation, unconfirmed, _) = quota_windows_from_json(&wire, Some(1_000.25), 2_000.0);
        assert_eq!(windows[0].0.window.used, Some(70.0));
        assert_eq!(invalidation, Some(1_500.0));
        assert!(!unconfirmed);
        for malformed in [json!("bad"), json!(999.0), json!(3_000.0)] {
            let mut invalid = wire.clone(); invalid["announced_reset_at"] = malformed;
            // Even a malformed peer with an unmasked legacy window cannot establish capacity.
            invalid["windows"][0]["used_pct"] = json!(70.0);
            let (entries, date, _, _) = quota_windows_from_json(&invalid, Some(1_000.25), 2_000.0);
            assert_eq!(date, None);
            assert_eq!(entries[0].0.window.used, None);
        }
        let report = UsageReport { announced_reset_at: Some(1_500.0), ..report };
        let provider = provider_json(&MeterReading { provider: Provider::Claude, report: Some(&report), updated_at: Some(1_000.25), error: None }, 2_000.0);
        assert!(provider["windows"][0]["used_pct"].is_null());
        assert_eq!(provider["reported_windows"][0]["used_pct"], 70.0);
        assert!(provider["runway"].is_null());
        let peer = crate::sync::Peer::from_doc(json!({"schema": SCHEMA, "device": {"id": "synthetic", "name": "Synthetic"},
            "claude_accounts": [wire]}), 2_000.0).unwrap();
        let account = &peer.accounts[0].1;
        assert_eq!(account.updated_at, 1_000.25);
        assert_eq!(account.quota_source.as_deref(), Some("claude_desktop"));
        assert_eq!(account.entries[0].window.used, Some(70.0));
        assert_eq!(account.entries[0].window.resets_at, Some(20_000.0));
        assert!(account.remaining(2_000.0).is_none());
    }

    #[test]
    fn provider_entry_follows_contract() {
        let entries = vec![
            Entry { id: "claude/session".into(), bucket_id: "claude".into(), bucket_name: "Claude".into(), window: Window::new(Some(62.0), Some(300), Some(2_000_000.0), None) },
            Entry { id: "claude/weekly_all".into(), bucket_id: "claude".into(), bucket_name: "Claude".into(), window: Window::new(Some(82.0), Some(10_080), Some(2_100_000.0), None) },
            Entry { id: "fable/weekly_scoped".into(), bucket_id: "fable".into(), bucket_name: "Fable".into(), window: Window::new(Some(100.0), Some(10_080), Some(2_100_000.0), None) },
        ];
        let report = UsageReport { entries, plan: Some("Max 20x".into()), ..Default::default() };
        let reading = MeterReading { provider: Provider::Claude, report: Some(&report), updated_at: Some(1_999_000.0), error: None };
        let value = provider_json(&reading, 1_999_100.0);
        assert_eq!(value["status"], "ok");
        assert_eq!(value["headline"], "claude/weekly_all");
        assert_eq!(value["windows"][0]["label"], "5 hours");
        assert_eq!(value["windows"][2]["label"], "Fable", "same period as the headline: bucket name only");
        assert_eq!(value["windows"][0]["resets_at"], iso(2_000_000.0));
        assert_eq!(value["runway"]["window"], "claude/weekly_all");
        let stale = MeterReading { provider: Provider::Claude, report: Some(&report), updated_at: Some(1_000.0), error: None };
        assert_eq!(provider_json(&stale, 1_999_100.0)["status"], "stale");
        assert!(provider_json(&stale, 1_999_100.0)["runway"].is_null());
        let pending = MeterReading { provider: Provider::Cursor, report: None, updated_at: None, error: None };
        assert_eq!(provider_json(&pending, 1.0)["status"], "pending");
        let (entry, label) = window_from_json(&value["windows"][1]).unwrap();
        assert_eq!(entry.window.used, Some(82.0));
        assert_eq!(label, "Week");
    }

    #[test]
    fn device_hours_use_utc_keys_for_the_last_eight_days() {
        let now = crate::util::now_secs();
        let mut ledger = Ledger::default();
        ledger.add_hour(&crate::util::utc_hour_key(now - 3_600.0), 500);
        ledger.add_hour(&crate::util::utc_hour_key(now - 72.0 * 3_600.0), 9);
        ledger.add_hour(&crate::util::utc_hour_key(now - 9.0 * 86_400.0), 1);
        let value = device_hours(&[("claude", &ledger)], now);
        let map = value.as_object().unwrap();
        assert_eq!(map.len(), 2);
        assert_eq!(map[&crate::util::utc_hour_key(now - 3_600.0)]["claude"], 500);
        assert_eq!(map[&crate::util::utc_hour_key(now - 72.0 * 3_600.0)]["claude"], 9);
    }

    #[test]
    fn device_fine_uses_utc_five_minute_keys() {
        let now = crate::util::now_secs();
        let mut ledger = Ledger::default();
        ledger.add_fine(&crate::util::utc_fine_key(now - 600.0), "m", 40);
        ledger.add_fine(&crate::util::utc_fine_key(now - 72.0 * 3_600.0), "m", 1);
        let value = device_fine(&[("codex", &ledger)], now);
        let map = value.as_object().unwrap();
        assert_eq!(map.len(), 1);
        assert_eq!(map[&crate::util::utc_fine_key(now - 600.0)]["codex"]["m"], 40);
    }

    #[test]
    fn device_projects_match_snapshot_v1_peer_layout() {
        let now = crate::util::now_secs();
        let day = crate::util::day_key(now);
        let mut ledger = Ledger::default();
        ledger.add_project(&day, "meter", 42);
        let value = device_projects(&[("codex", &ledger)], now);
        assert_eq!(value[day.as_str()]["codex"]["meter"], 42);
    }

    fn exported_peer(ledger: &Ledger, coverage: Value, now: f64) -> crate::sync::Peer {
        let ledgers = [("claude", ledger)];
        let mut activity = json!({
            "device": device_days(Some(ledger), None),
            "device_projects": device_projects(&ledgers, now),
            "device_hours": device_hours(&ledgers, now),
            "device_fine": device_fine(&ledgers, now),
            "device_coverage": {"claude": coverage.clone()},
        });
        verified_empty_buckets(&mut activity, &ledgers, &json!({"claude": coverage}), now);
        crate::sync::Peer::from_doc(json!({"schema": SCHEMA, "device": {"id": "synthetic-pc"},
            "generated_at": iso(now), "activity": activity}), now).unwrap()
    }

    #[test]
    fn exporter_to_receiver_retracts_last_event_moved_to_another_bucket() {
        let now = parse_timestamp(&json!("2026-01-15T18:00:00Z")).unwrap();
        let day_a = crate::util::midnight_days_before(now, 1);
        let day_b = crate::util::midnight_days_before(now, 0);
        let a = day_a + 3_600.0;
        let b = day_b + 3_600.0;
        let record = |at| {
            let mut ledger = Ledger::default();
            ledger.record(&mut crate::util::DayKeyer::default(), at, "m", &crate::activity::Counts {
                input: 42, requests: 1, ..Default::default()
            }, Some("work"), now - 8.0 * 86_400.0, now - 48.0 * 3_600.0);
            ledger
        };
        let previous = exported_peer(&record(a), json!({"status": "unknown"}), now - 60.0);
        let range = json!({"since": iso(day_a), "through": iso(now)});
        let corrected = exported_peer(&record(b), json!({"status": "complete",
            "daily": range, "hourly": range, "fine": range}), now).retaining_history(&previous);
        let hour_a = crate::util::utc_hour_key(a);
        let hour_b = crate::util::utc_hour_key(b);
        assert_eq!(corrected.hours["claude"][&hour_a], 0);
        assert_eq!(corrected.hours["claude"][&hour_b], 42);
        assert_eq!(corrected.hours["claude"].values().sum::<i64>(), 42, "moving the last event cannot duplicate its tokens");
        assert!(corrected.fine["claude"][&crate::util::utc_fine_key(a)].is_empty());
        assert_eq!(corrected.fine["claude"][&crate::util::utc_fine_key(b)]["m"], 42);
        let activity = &corrected.doc["activity"];
        assert_eq!(activity["device"][crate::util::day_key(a)]["claude"], json!({}));
        assert_eq!(activity["device"][crate::util::day_key(b)]["claude"]["m"]["input"], 42);
        assert_eq!(activity["device_projects"][crate::util::day_key(a)]["claude"], json!({}));
        assert_eq!(activity["device_projects"][crate::util::day_key(b)]["claude"]["work"], 42);
    }

    #[test]
    fn exporter_preserves_unknown_gaps_and_history_outside_each_retention() {
        let now = parse_timestamp(&json!("2026-01-15T18:00:00Z")).unwrap();
        let a = now - 3_600.0;
        let gap = now - 7_200.0;
        let old_hour = now - (crate::activity::HOUR_DAYS + 1) as f64 * 86_400.0;
        let old_fine = now - 49.0 * 3_600.0;
        let old_day = crate::util::midnight_days_before(now, 91);
        // The previous document retained these rows when they were still exportable.
        let previous = crate::sync::Peer::from_doc(json!({"schema": SCHEMA, "device": {"id": "synthetic-pc"},
            "generated_at": iso(now - 60.0), "activity": {
                "device_hours": {(crate::util::utc_hour_key(a)): {"claude": 42}, (crate::util::utc_hour_key(gap)): {"claude": 7}, (crate::util::utc_hour_key(old_hour)): {"claude": 9}},
                "device_fine": {(crate::util::utc_fine_key(old_fine)): {"claude": {"m": 11}}},
                "device_projects": {(crate::util::day_key(old_day)): {"claude": {"old": 13}}}
            }}), now - 60.0).unwrap();
        let wide = json!({"since": iso(old_day), "through": iso(now)});
        let coverage = json!({"status": "partial", "daily": wide, "hourly": wide, "fine": wide,
            "daily_intervals": [],
            "hourly_intervals": [{"since": iso(a), "through": iso(now)}, {"since": iso(old_hour), "through": iso(old_hour + 3_600.0)}],
            "fine_intervals": [{"since": iso(old_fine), "through": iso(old_fine + 300.0)}]});
        let current = exported_peer(&Ledger::default(), coverage, now);
        assert_eq!(current.hours["claude"][&crate::util::utc_hour_key(a)], 0);
        assert!(current.hours.get("claude").and_then(|h| h.get(&crate::util::utc_hour_key(gap))).is_none());
        assert!(current.hours.get("claude").and_then(|h| h.get(&crate::util::utc_hour_key(old_hour))).is_none());
        assert!(current.fine.get("claude").and_then(|f| f.get(&crate::util::utc_fine_key(old_fine))).is_none());
        assert!(current.doc["activity"]["device_projects"].get(crate::util::day_key(old_day)).is_none());
        let retained = current.retaining_history(&previous);
        assert_eq!(retained.hours["claude"][&crate::util::utc_hour_key(a)], 0);
        assert_eq!(retained.hours["claude"][&crate::util::utc_hour_key(gap)], 7);
        assert_eq!(retained.hours["claude"][&crate::util::utc_hour_key(old_hour)], 9);
        assert_eq!(retained.fine["claude"][&crate::util::utc_fine_key(old_fine)]["m"], 11);
        assert_eq!(retained.doc["activity"]["device_projects"][crate::util::day_key(old_day)]["claude"]["old"], 13);
    }

    #[test]
    fn verified_daily_corrections_follow_unbounded_daily_export_retention() {
        let now = parse_timestamp(&json!("2026-01-15T18:00:00Z")).unwrap();
        let day = crate::util::midnight_days_before(now, 450);
        let end = crate::util::midnight_days_before(now, 449);
        let range = json!({"since": iso(day), "through": iso(end)});
        let peer = exported_peer(&Ledger::default(), json!({"status": "complete", "daily": range}), now);
        assert_eq!(peer.doc["activity"]["device"][crate::util::day_key(day)]["claude"], json!({}));
        assert_eq!(peer.doc["activity"]["device"].as_object().unwrap().len(), 1);
        assert_eq!(peer.doc["activity"]["device_projects"], json!({}), "project export has its own 90-day retention");
    }

    #[test]
    fn empty_corrections_require_whole_verified_closed_buckets_and_initialized_ledgers() {
        let now = parse_timestamp(&json!("2026-01-15T18:02:00Z")).unwrap();
        let start = now - 3_720.0; // 17:00 UTC.
        let wide = json!({"since": iso(start), "through": iso(now)});
        let ranges = json!({"claude": {"status": "complete", "daily": wide, "hourly": wide, "fine": wide,
            "daily_intervals": [], "fine_intervals": [], "hourly_intervals": [
                {"since": iso(start + 1.0), "through": iso(start + 3_600.0)},
                {"since": iso(start), "through": iso(now + 3_600.0)},
                {"since": iso(start + 3_600.0), "through": iso(now)}
            ]}});
        let empty = || json!({"device": {}, "device_projects": {}, "device_hours": {}, "device_fine": {}});
        let mut activity = empty();
        verified_empty_buckets(&mut activity, &[("claude", &Ledger::default())], &ranges, now);
        assert_eq!(activity, empty(), "partial boundaries, open/future buckets and explicit [] do not retract history");
        let mut activity = empty();
        verified_empty_buckets(&mut activity, &[], &json!({"claude": {"status": "complete", "hourly": wide}}), now);
        assert_eq!(activity, empty(), "coverage without an initialized exported ledger cannot emit corrections");
    }

    #[test]
    fn accounts_carry_device() {
        let account = CachedAccount { email: "a@example.com".into(), plan: None, account_type: None, workspace: None,
            entries: vec![], available_reset_count: Some(1), codex_credits: None, updated_at: 1.0, token_usage: None, device: None,
            account_uuid: None, organization_uuid: None, source_unavailable: false, quota_source: None, quota_unconfirmed: false, quota_unconfirmed_at: None, announced_reset_at: None };
        let codex = account_json(&account, true);
        assert!(codex["device"].is_null() && codex.get("history").is_some());
        let claude = account_json(&CachedAccount { account_type: Some("claude_for_teams".into()),
            workspace: Some("Work team".into()), device: Some("laptop".into()), ..account.clone() }, false);
        assert_eq!(claude["device"], "laptop");
        assert_eq!(claude["account_type"], "claude_for_teams");
        assert_eq!(claude["workspace"], "Work team");
        assert!(claude.get("history").is_none());
        assert!(claude["account_uuid"].is_null());
        let identified = account_json(&CachedAccount { account_uuid: Some("uuid-1".into()), ..account }, false);
        assert_eq!(identified["account_uuid"], "uuid-1", "account UUIDs reach peers so Desktop's account can be matched");
    }
}

/// Full retained civil-day set. Wire counts use the Mac/iOS camelCase contract;
/// the older model_days helper deliberately retains its legacy snake_case contract.
pub fn day_history(ledger: &Ledger) -> Value {
    fn model_map(names: &std::collections::BTreeMap<String, crate::activity::Counts>) -> Value {
        Value::Object(names.iter().map(|(model, c)| (model.clone(), json!({
            "input":c.input,"output":c.output,"cacheRead":c.cache_read,"cacheWrite":c.cache_write,"requests":c.requests,"cents":c.cents
        }))).collect::<Map<String, Value>>())
    }
    fn models(rows: &std::collections::BTreeMap<String, std::collections::BTreeMap<String, crate::activity::Counts>>) -> Value {
        Value::Object(rows.iter().map(|(day, names)| (day.clone(), model_map(names))).collect::<Map<String, Value>>())
    }
    fn buckets(rows: &std::collections::BTreeMap<String, crate::activity::DayBucket>) -> Value {
        Value::Object(rows.iter().map(|(id, b)| (id.clone(), json!({
            "context": &b.context,
            "label": &b.label,
            "start": b.start,
            "end": b.end,
            "models": model_map(&b.models),
            "projects": &b.projects,
        }))).collect::<Map<String, Value>>())
    }
    let unresolved = ledger.unresolved();
    json!({"daySchema":1,"tokenAccountingBasis":ledger.token_accounting_basis,
        "accountingDetailUnavailable":ledger.accounting_detail_unavailable,
        "accountingRawEvidence":ledger.accounting_raw_evidence.as_ref().map(|rows| rows.iter().map(|raw| {
            let mut value = day_history(raw);
            value["hours"] = json!(raw.hours); value["fine"] = json!(raw.fine);
            value.as_object_mut().unwrap().remove("accountingRawEvidence"); value
        }).collect::<Vec<_>>()),
        "days":models(&ledger.days),"projects":ledger.projects,"dailyTotalsOnly":{},
        "legacyDayLabels":ledger.legacy_day_labels,"dayBuckets":buckets(&ledger.day_buckets),
        "unresolvedDays":models(&unresolved.days),"unresolvedProjects":unresolved.projects,"unresolvedTotals":{},
        "overlappingDayBuckets":buckets(&ledger.overlapping_day_buckets),
        "overlappingLegacyDays":models(&ledger.overlapping_legacy_days),"overlappingLegacyProjects":ledger.overlapping_legacy_projects,
        "overlappingLegacyTotals":{},"priorPublisherDays":{},"priorPublisherProjects":{},"priorPublisherTotals":{}})
}
