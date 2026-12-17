//! Read-only peer quota evidence. Never converted into a local account, routing seat,
//! burn sample or calibration observation. Activity archives deliberately omit this lane.
use crate::model::{Entry, Provider, QuotaIdentity, Window};
use crate::util::iso;
use serde_json::{json, Value};
use std::collections::{BTreeMap, BTreeSet};

#[derive(Clone, Debug, PartialEq)]
pub struct Reading {
    pub identity: QuotaIdentity,
    pub plan: Option<String>,
    pub entries: Vec<Entry>,
    pub observed_at: f64,
    pub source_unavailable: bool,
}

pub fn identity_json(identity: &QuotaIdentity) -> Value {
    let (kind, value) = match identity {
        QuotaIdentity::Cursor(value) => ("cursor_jwt_subject", value),
        QuotaIdentity::Antigravity(value) => ("antigravity_user_status_email", value),
    };
    json!({"provider":identity.provider().id(), "kind":kind, "value":value})
}

fn identity(value: &Value, provider: Provider) -> Option<QuotaIdentity> {
    if value.get("provider")?.as_str()? != provider.id() { return None; }
    let raw = value.get("value")?.as_str()?.to_owned();
    let identity = match (provider, value.get("kind")?.as_str()?) {
        (Provider::Cursor, "cursor_jwt_subject") => QuotaIdentity::Cursor(raw),
        (Provider::Antigravity, "antigravity_user_status_email") =>
            QuotaIdentity::Antigravity(crate::model::antigravity_email(&raw)?),
        _ => return None,
    };
    identity.valid().then_some(identity)
}

fn text(value: &str, limit: usize) -> bool {
    !value.trim().is_empty() && value.len() <= limit && !value.chars().any(char::is_control)
}

fn wire_time(value: &Value) -> Option<f64> {
    let text = value.as_str()?;
    if !(20..=35).contains(&text.len()) || text.as_bytes().get(10) != Some(&b'T') { return None; }
    let parsed = chrono::DateTime::parse_from_rfc3339(text).ok()?;
    let seconds = parsed.timestamp() as f64 + parsed.timestamp_subsec_nanos() as f64 / 1e9;
    (seconds > 0.0 && seconds <= 253_402_300_799.0).then_some(seconds)
}

fn optional_number(value: &Value, key: &str) -> Option<Option<f64>> {
    match value.get(key) {
        None | Some(Value::Null) => Some(None),
        Some(value) => value.as_f64().filter(|v| v.is_finite()).map(Some),
    }
}

fn window(value: &Value, provider: Provider) -> Option<Entry> {
    let id = value.get("id")?.as_str()?;
    let bucket = value.get("bucket")?.as_str()?;
    let label = value.get("label")?.as_str()?;
    if !text(id, 536) || !text(label, 512) { return None; }
    let used = optional_number(value, "used_pct")?;
    if used.is_some_and(|v| !(0.0..=100.0).contains(&v)) { return None; }
    let duration = match value.get("duration_min") {
        None | Some(Value::Null) => None,
        Some(v) => Some(v.as_i64().filter(|v| (1..=525_600).contains(v))?),
    };
    let reset = match value.get("resets_at") {
        None | Some(Value::Null) => None,
        Some(v) if v.is_string() => Some(wire_time(v)?),
        Some(_) => return None,
    };
    let period = match value.get("period_name") {
        None | Some(Value::Null) => None,
        Some(v) => Some(v.as_str().filter(|v| text(v, 512))?.to_owned()),
    };
    let (name, period) = match provider {
        Provider::Cursor => {
            let (scope, name) = match id {
                "cursor/plan" | "cursor/requests" => ("cursor", "Cursor"),
                "auto/plan" => ("auto", "Auto"), "api/plan" => ("api", "API"),
                "on_demand/plan" => ("on_demand", "On demand"), _ => return None,
            };
            if bucket != scope { return None; }
            (name, period)
        }
        Provider::Antigravity => {
            let exact = period.as_deref()?;
            if bucket != "antigravity" || duration.is_some() || id != format!("antigravity/model-v2/{exact}") { return None; }
            ("Antigravity", Some(exact.to_owned()))
        }
        _ => return None,
    };
    Some(Entry { id: id.into(), bucket_id: bucket.into(), bucket_name: name.into(),
        window: Window::new(used, duration, reset, period) })
}

fn parse(value: &Value, provider: Provider, generated: f64, received: f64, skew: f64, direct: bool) -> Option<Reading> {
    if ["device", "source_device"].iter().any(|key| value.get(key).is_some_and(|v| !v.is_null())) { return None; }
    let identity = identity(value.get("account_identity")?, provider)?;
    if value.get("provider").is_some_and(|v| !v.is_null() && v.as_str() != Some(provider.id())) { return None; }
    let updated = value.get("updated_at").and_then(wire_time)?;
    let observed = match value.get("observed_at") {
        Some(Value::Null) | None => updated,
        Some(v) => v.as_f64()?,
    };
    // ISO generation dates lose subseconds; original provider timestamps must not.
    if !observed.is_finite() || observed <= 0.0 || (observed - updated).abs() > 1.0 { return None; }
    let observed = observed - skew;
    if observed > received.min(generated + 1.0) { return None; }
    let plan = match value.get("plan") {
        None | Some(Value::Null) => None,
        Some(v) => Some(v.as_str().filter(|v| text(v, 128))?.to_owned()),
    };
    let invalidated = ["quota_unconfirmed", "reset_unconfirmed"].iter()
        .any(|key| value.get(key).is_some_and(|v| !v.is_null() && v != &Value::Bool(false)))
        || value.get("announced_reset_at").is_some_and(|v| !v.is_null());
    let unavailable = match value.get("source_unavailable") {
        None | Some(Value::Null) => false,
        Some(v) => v.as_bool()?,
    } || invalidated
      || (direct && (value.get("status").and_then(Value::as_str) != Some("ok")
          || value.get("error").is_some_and(|v| !v.is_null())));
    let windows = if invalidated && value.get("reported_windows").is_some() { "reported_windows" } else { "windows" };
    let values = value.get(windows)?.as_array()?;
    if values.is_empty() || values.len() > 64 { return None; }
    let entries: Vec<_> = values.iter().map(|v| window(v, provider)).collect::<Option<_>>()?;
    if entries.iter().map(|e| &e.id).collect::<BTreeSet<_>>().len() != entries.len() { return None; }
    Some(Reading { identity, plan, entries, observed_at: observed, source_unavailable: unavailable })
}

/// Decode independently from legacy account/activity lanes. A malformed typed row cannot
/// discard good evidence for another account. Tied failure beats a cached success.
pub fn from_document(doc: &Value, received: f64) -> Vec<Reading> {
    let Some(generated) = doc.get("generated_at").and_then(wire_time) else { return vec![]; };
    if !received.is_finite() || !generated.is_finite() { return vec![]; }
    // A publisher clock running ahead by up to PEER_CLOCK_SKEW has its own stamps shifted back by that offset.
    let skew = (generated - received).max(0.0);
    if skew > crate::sync::PEER_CLOCK_SKEW { return vec![]; }
    let mut rows = BTreeMap::<QuotaIdentity, Reading>::new();
    for (field, expected) in [("providers", None), ("cursor_accounts", Some(Provider::Cursor)),
                              ("antigravity_accounts", Some(Provider::Antigravity))] {
        for value in doc.get(field).and_then(Value::as_array).into_iter().flatten().take(64) {
            let provider = expected.or_else(|| value.get("provider").and_then(Value::as_str).and_then(Provider::from_id));
            let Some(row) = provider.and_then(|p| parse(value, p, generated - skew, received, skew, expected.is_none())) else { continue; };
            if rows.get(&row.identity).is_some_and(|old| old.observed_at > row.observed_at
                || (old.observed_at == row.observed_at && (old.source_unavailable || !row.source_unavailable))) { continue; }
            rows.insert(row.identity.clone(), row);
        }
    }
    rows.into_values().collect()
}

pub fn observation_json(row: &crate::quota_accounts::Observation) -> Value {
    let entries = row.entries();
    json!({"account_identity":identity_json(&row.identity), "plan":row.plan,
        "observed_at":row.observed_at, "updated_at":iso(row.observed_at),
        "source_unavailable":!row.available,
        "windows":entries.iter().map(|e| crate::snapshot::window_json(e, &e.window.label())).collect::<Vec<_>>()})
}

pub fn saved_json(accounts: &crate::quota_accounts::QuotaAccounts, provider: Provider) -> Vec<Value> {
    let mut rows: Vec<_> = accounts.rows().filter(|row| row.identity.provider() == provider).collect();
    rows.sort_by(|a, b| b.observed_at.total_cmp(&a.observed_at).then_with(|| a.identity.cmp(&b.identity)));
    rows.into_iter().take(64).map(observation_json).collect()
}

impl Reading {
    /// Reported numbers remain inspectable after expiry; never imply refill at a reset.
    pub fn current_remaining(&self, entry: &Entry, now: f64, transport_healthy: bool) -> Option<f64> {
        if !transport_healthy || self.source_unavailable || now < self.observed_at || now - self.observed_at > 600.0
            || entry.window.resets_at.is_some_and(|reset| reset <= now) { return None; }
        entry.window.used.map(|used| 100.0 - used)
    }
}

/// A view-only projection deliberately omits the raw typed account identity. There are
/// no action tokens because a remote observation cannot edit local account settings.
pub fn view_rows(peer: &crate::sync::Peer, device_index: usize, now: f64,
                 transport_healthy: bool, hide_accounts: bool) -> Vec<Value> {
    peer.typed_quota_accounts.iter().enumerate().map(|(index, row)| {
        let label = match &row.identity {
            QuotaIdentity::Antigravity(email) if !hide_accounts => email.clone(),
            _ => format!("Account {}", index + 1),
        };
        let state = if !transport_healthy { "Device unavailable · retained reading" }
            else if row.source_unavailable { "Source unavailable · retained reading" }
            else if now < row.observed_at || now - row.observed_at > 600.0 { "Stale provider reading" }
            else { "Recent provider reading" };
        let windows: Vec<_> = row.entries.iter().map(|entry| json!({
            "label": if row.identity.provider() == Provider::Antigravity { entry.window.label() }
                else { format!("{} · {}", entry.bucket_name, entry.window.label()) },
            "remaining_pct": row.current_remaining(entry, now, transport_healthy),
            "reported_used_pct": entry.window.used, "resets_at": entry.window.resets_at,
            "reset_passed": entry.window.resets_at.is_some_and(|reset| reset <= now),
        })).collect();
        json!({"provider":row.identity.provider().id(),"provider_name":row.identity.provider().name(),
            "label":label,"plan":row.plan,"observed_at":row.observed_at,"state":state,"windows":windows,
            "device_name":peer.name,"device_label":format!("Device {}",device_index+1)})
    }).collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    fn row(subject: &str) -> Value {
        json!({"account_identity":{"provider":"cursor","kind":"cursor_jwt_subject","value":subject},
            "updated_at":iso(1000.0),"observed_at":1000.25,"plan":"Pro","source_unavailable":false,
            "windows":[{"id":"cursor/plan","bucket":"cursor","label":"Month","used_pct":25,
                "duration_min":43200,"resets_at":iso(3000.0)}]})
    }
    fn doc(rows: Vec<Value>) -> Value { json!({"generated_at":iso(1001.0),"cursor_accounts":rows}) }
    #[test]
    fn typed_identity_keeps_case_and_full_subject_and_rejects_relay() {
        let mut relayed = row("another|same"); relayed["source_device"] = json!("relay");
        let values = from_document(&doc(vec![row("left|Same"),row("right|Same"),row("left|same"),relayed]),1002.0);
        assert_eq!(values.len(),3); assert!(values.iter().all(|v| v.observed_at == 1000.25));
    }
    #[test]
    fn publisher_clock_within_skew_is_shifted_back_and_beyond_it_refused() {
        // generated_at is 1001; a receiver two minutes behind sees the publisher as 120 s ahead.
        let values = from_document(&doc(vec![row("left|Same")]), 881.0);
        assert_eq!(values.len(), 1);
        assert_eq!(values[0].observed_at, 880.25);
        assert!(from_document(&doc(vec![row("left|Same")]), 1001.0 - crate::sync::PEER_CLOCK_SKEW - 1.0).is_empty());
    }
    #[test]
    fn malformed_future_and_wrong_provider_do_not_poison_valid_rows() {
        let mut future=row("future"); future["observed_at"]=json!(1003.0);
        let mut wrong=row("wrong");wrong["account_identity"]["kind"]=json!("email");
        let mut empty=row("empty");empty["windows"]=json!([]);
        let mut huge=row("huge");huge["windows"][0]["used_pct"]=json!(101);
        let mut duration=row("fraction");duration["windows"][0]["duration_min"]=json!(1.5);
        assert_eq!(from_document(&doc(vec![future,wrong,empty,huge,duration,row("ok")]),1002.0).len(),1);
        assert!(from_document(&json!({}),1002.0).is_empty());
        for stamp in ["1000", "2026-02-30T12:00:00Z", "1970-01-01T00:16:40Zjunk"] {
            let mut malformed=row("bad-date"); malformed["updated_at"]=json!(stamp);
            assert!(from_document(&doc(vec![malformed]),1002.0).is_empty());
        }
        let mut conflict=row("conflict"); conflict["provider"]=json!("antigravity");
        assert!(from_document(&doc(vec![conflict]),1002.0).is_empty());
        let mut reset=row("reset"); reset["reset_unconfirmed"]=json!(true);
        reset["reported_windows"]=reset["windows"].clone(); reset["windows"][0]["used_pct"]=json!(0);
        let reset=from_document(&doc(vec![reset]),1002.0).pop().unwrap();
        assert_eq!(reset.entries[0].window.used,Some(25.0));
        assert_eq!(reset.current_remaining(&reset.entries[0],1002.0,true),None);
    }
    #[test]
    fn tied_failure_wins_in_both_orders_and_current_headroom_expires() {
        let ok=row("owner");let mut failed=ok.clone();failed["source_unavailable"]=json!(true);
        for rows in [vec![ok.clone(),failed.clone()],vec![failed.clone(),ok.clone()]] {
            let parsed=from_document(&doc(rows),1002.0);let r=&parsed[0];
            assert!(r.source_unavailable);assert_eq!(r.entries[0].window.used,Some(25.0));
            assert_eq!(r.current_remaining(&r.entries[0],1002.0,true),None);
        }
        let parsed=from_document(&doc(vec![ok]),1002.0);let r=&parsed[0];
        assert_eq!(r.current_remaining(&r.entries[0],1002.0,true),Some(75.0));
        for (now,health) in [(1002.0,false),(1000.0,true),(1601.0,true),(3000.0,true)] {
            assert_eq!(r.current_remaining(&r.entries[0],now,health),None);
        }
    }
    #[test]
    fn antigravity_roundtrip_retains_exact_models_and_does_not_guess_duration() {
        let mut ag=row("ignored");ag["account_identity"]=json!({"provider":"antigravity","kind":"antigravity_user_status_email","value":"Case@Example.test"});
        ag["windows"]=json!([{"id":"antigravity/model-v2/Exact (Low)","bucket":"antigravity","label":"Exact (Low)","period_name":"Exact (Low)","used_pct":null,"duration_min":null,"resets_at":null}]);
        let document=json!({"generated_at":iso(1001.0),"antigravity_accounts":[ag.clone()]});
        let parsed=from_document(&document,1002.0);assert_eq!(parsed.len(),1);
        assert_eq!(parsed[0].identity,QuotaIdentity::Antigravity("case@example.test".into()));
        assert_eq!(parsed[0].entries[0].window.period_name.as_deref(),Some("Exact (Low)"));
        assert_eq!(parsed[0].current_remaining(&parsed[0].entries[0],1002.0,true),None);
        ag["windows"][0]["duration_min"]=json!(60);
        assert!(from_document(&json!({"generated_at":iso(1001.0),"antigravity_accounts":[ag]}),1002.0).is_empty());
    }

    #[test]
    fn saved_observation_and_direct_provider_export_use_same_contract() {
        let parsed=from_document(&doc(vec![row("exact|subject")]),1002.0).pop().unwrap();
        let report=crate::model::UsageReport { entries:parsed.entries,plan:parsed.plan,
            quota_identity:Some(parsed.identity),observed_at:Some(1000.25),..Default::default() };
        let saved=crate::quota_accounts::Observation::from_report(Provider::Cursor,&report).unwrap();
        let direct=crate::snapshot::provider_json(&crate::snapshot::MeterReading {
            provider:Provider::Cursor,report:Some(&report),updated_at:Some(1000.25),error:Some("Unavailable") },1002.0);
        let wire=json!({"generated_at":iso(1002.0),"providers":[direct],"cursor_accounts":[observation_json(&saved)]});
        let result=from_document(&wire,1002.5);assert_eq!(result.len(),1);
        assert!(result[0].source_unavailable);assert_eq!(result[0].observed_at,1000.25);
    }

    #[test]
    fn peer_activity_retention_cannot_revive_omitted_typed_accounts() {
        let mut wire=doc(vec![row("owner")]);wire["schema"]=json!(crate::snapshot::SCHEMA);
        wire["device"]=json!({"id":"synthetic-device","name":"Same name","platform":"macos"});
        let before=crate::sync::Peer::from_doc(wire.clone(),1002.0).unwrap();
        assert_eq!(before.typed_quota_accounts.len(),1);assert!(before.accounts.is_empty());
        wire["generated_at"]=json!(iso(1003.0));wire.as_object_mut().unwrap().remove("cursor_accounts");
        let after=crate::sync::Peer::from_doc(wire,1004.0).unwrap().retaining_history(&before);
        assert!(after.typed_quota_accounts.is_empty());assert!(after.accounts.is_empty());
    }

    #[test]
    fn view_never_exposes_cursor_subject_or_identity_key_and_keeps_contact_health() {
        let mut wire=doc(vec![row("private|canary-subject")]);wire["schema"]=json!(crate::snapshot::SCHEMA);
        wire["device"]=json!({"id":"synthetic-device","name":"Same name","platform":"macos"});
        let peer=crate::sync::Peer::from_doc(wire,1002.0).unwrap();
        let live=view_rows(&peer,1,1002.0,true,false);
        assert_eq!(live[0]["windows"][0]["remaining_pct"],json!(75.0));
        assert_eq!(live[0]["device_label"],json!("Device 2"));
        assert!(!serde_json::to_string(&live).unwrap().contains("canary-subject"));
        let failed=view_rows(&peer,1,1002.0,false,false);
        assert!(failed[0]["windows"][0]["remaining_pct"].is_null());
        assert_eq!(failed[0]["windows"][0]["reported_used_pct"],json!(25.0));
    }
}
