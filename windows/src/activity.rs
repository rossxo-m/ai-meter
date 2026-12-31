//! Token ledgers (day → model → counts, plus recent hours) and the per-account caches for Codex
//! and Claude logins (Activity.swift, CodexAccounts.swift). Only usage metadata is kept.

use crate::model::{Entry, UsageReport};
use crate::util::{app_data_dir, atomic_write};
use serde::{Deserialize, Serialize, Serializer, Deserializer};
use std::collections::BTreeMap;

/// Token counts for one model on one day. `input` excludes cached input; `output` includes reasoning.
#[derive(Clone, Copy, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct Counts {
    pub input: i64,
    pub output: i64,
    #[serde(alias = "cacheRead")]
    pub cache_read: i64,
    #[serde(alias = "cacheWrite")]
    pub cache_write: i64,
    pub requests: i64,
    /// Charged value in cents, when the provider reports it (Cursor).
    pub cents: f64,
}

impl Counts {
    pub fn total(&self) -> i64 {
        self.input + self.output + self.cache_read + self.cache_write
    }

    pub fn valid(&self) -> bool {
        [self.input,self.output,self.cache_read,self.cache_write,self.requests].iter().all(|n| *n >= 0)
            && self.cents.is_finite() && self.cents >= 0.0
            && self.input.checked_add(self.output).and_then(|n| n.checked_add(self.cache_read)).and_then(|n| n.checked_add(self.cache_write)).is_some()
    }
    pub fn is_zero(&self) -> bool { *self == Counts::default() }
    pub fn covers(&self, o: &Counts) -> bool { self.input >= o.input && self.output >= o.output && self.cache_read >= o.cache_read && self.cache_write >= o.cache_write && self.requests >= o.requests && self.cents + 1e-8 >= o.cents }
    pub fn subtract(&mut self, o: &Counts) { self.input -= o.input; self.output -= o.output; self.cache_read -= o.cache_read; self.cache_write -= o.cache_write; self.requests -= o.requests; self.cents = (self.cents - o.cents).max(0.0); }
    pub fn checked_add(&mut self, o: &Counts) -> bool {
        let mut result = *self;
        for (a,b) in [(&mut result.input,o.input),(&mut result.output,o.output),(&mut result.cache_read,o.cache_read),(&mut result.cache_write,o.cache_write),(&mut result.requests,o.requests)] {
            let Some(sum) = a.checked_add(b) else { return false }; *a = sum;
        }
        result.cents += o.cents; if !result.valid() { return false; } *self = result; true
    }

    pub fn add(&mut self, other: &Counts) {
        self.input += other.input;
        self.output += other.output;
        self.cache_read += other.cache_read;
        self.cache_write += other.cache_write;
        self.requests += other.requests;
        self.cents += other.cents;
    }
}

/// Days of history kept at hour resolution.
pub const HOUR_DAYS: i64 = 90;

/// Tokens by local day and model, with recent subday buckets keyed in UTC.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Ledger {
    pub days: BTreeMap<String, BTreeMap<String, Counts>>,
    /// Output-only metadata; scanner storage retains the frozen inclusive-write basis.
    pub token_accounting_basis: Option<String>,
    pub accounting_detail_unavailable: Option<bool>,
    pub accounting_raw_evidence: Option<Vec<Ledger>>,
    /// UTC hour key ("2026-09-26T14Z") → tokens; UTC distinguishes repeated DST hours.
    pub hours: BTreeMap<String, i64>,
    /// UTC 5-minute key ("2026-09-26T14:35Z") → model → tokens, for the last 48 hours.
    pub fine: BTreeMap<String, BTreeMap<String, i64>>,
    /// Local day → working-folder name → tokens.
    pub projects: BTreeMap<String, BTreeMap<String, i64>>,
    pub day_buckets: BTreeMap<String, DayBucket>,
    pub legacy_day_labels: std::collections::BTreeSet<String>,
    pub overlapping_day_buckets: BTreeMap<String, DayBucket>,
    pub overlapping_legacy_days: BTreeMap<String, BTreeMap<String, Counts>>,
    pub overlapping_legacy_projects: BTreeMap<String, BTreeMap<String, i64>>,

}

/// Gregorian civil context captured once per transaction. No preference-based reconstruction.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DayContext { pub time_zone: String, pub reconstruction: bool }

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct DayBucket {
    pub context: DayContext, pub label: String, pub start: f64, pub end: f64,
    pub models: BTreeMap<String, Counts>, pub projects: BTreeMap<String, i64>,
}
impl DayBucket {
    pub fn id(&self) -> String {
        format!("gregorian/{}/{}/{}/{:.1}", self.context.time_zone,
            if self.context.reconstruction { "reconstructed" } else { "recorded" }, self.label, self.start)
    }
    fn matches_id(&self, id: &str) -> bool {
        use std::fmt::Write;
        struct StackBuf { buf: [u8; 48], len: usize }
        impl Write for StackBuf {
            fn write_str(&mut self, s: &str) -> std::fmt::Result {
                let bytes = s.as_bytes();
                if self.len + bytes.len() > self.buf.len() { return Err(std::fmt::Error); }
                self.buf[self.len..self.len + bytes.len()].copy_from_slice(bytes);
                self.len += bytes.len();
                Ok(())
            }
        }
        let Some(rest) = id.strip_prefix("gregorian/") else { return false };
        let Some(rest) = rest.strip_prefix(&self.context.time_zone).and_then(|s| s.strip_prefix('/')) else { return false };
        let kind = if self.context.reconstruction { "reconstructed/" } else { "recorded/" };
        let Some(rest) = rest.strip_prefix(kind) else { return false };
        let Some(rest) = rest.strip_prefix(&self.label).and_then(|s| s.strip_prefix('/')) else { return false };
        let mut num = StackBuf { buf: [0u8; 48], len: 0 };
        if write!(&mut num, "{:.1}", self.start).is_err() {
            return id == self.id();
        }
        rest.as_bytes() == &num.buf[..num.len]
    }
    pub fn valid(&self) -> bool {
        use std::collections::HashMap;
        use std::sync::{Mutex, OnceLock};
        struct CachedZone {
            zone: jiff::tz::TimeZone,
            days: HashMap<i64, Option<(String, f64, f64)>>,
        }
        static CACHE: OnceLock<Mutex<HashMap<String, Option<CachedZone>>>> = OnceLock::new();
        if !self.start.is_finite() || !self.end.is_finite() || self.start >= self.end {
            return false;
        }
        let start_sec = self.start.floor() as i64;
        let cache = CACHE.get_or_init(|| Mutex::new(HashMap::new()));
        let mut guard = cache.lock().unwrap_or_else(|e| e.into_inner());
        if !guard.contains_key(self.context.time_zone.as_str()) {
            if guard.len() >= 64 { guard.clear(); }
            let entry = jiff::tz::TimeZone::get(&self.context.time_zone).ok()
                .filter(|z| z.iana_name().is_some())
                .map(|zone| CachedZone { zone, days: HashMap::new() });
            guard.insert(self.context.time_zone.clone(), entry);
        }
        let Some(Some(cached)) = guard.get_mut(self.context.time_zone.as_str()) else { return false };
        if !cached.days.contains_key(&start_sec) {
            if cached.days.len() >= 2048 { cached.days.clear(); }
            let computed = (|| -> Option<(String, f64, f64)> {
                let zoned = jiff::Timestamp::from_second(start_sec).ok()?.to_zoned(cached.zone.clone());
                if !(1..=9999).contains(&zoned.year()) { return None; }
                let label = zoned.date().to_string();
                let start = zoned.start_of_day().ok()?;
                let end = zoned.end_of_day().ok()?.timestamp().checked_add(std::time::Duration::from_nanos(1)).ok()?;
                Some((label, start.timestamp().as_second() as f64, end.as_second() as f64))
            })();
            cached.days.insert(start_sec, computed);
        }
        cached.days.get(&start_sec).and_then(|v| v.as_ref())
            .is_some_and(|(label, start, end)| *label == self.label && *start == self.start && *end == self.end)
    }
}

/// Frozen binary layout: never append fields here. Every nested v5-v10 bincode ledger
/// deliberately encodes legacy-only raw maps; provenance is canonical only in day-v1 JSON.
#[derive(Serialize, Deserialize)]
struct BinaryLedger {
    days: BTreeMap<String, BTreeMap<String, Counts>>, hours: BTreeMap<String, i64>,
    fine: BTreeMap<String, BTreeMap<String, i64>>, projects: BTreeMap<String, BTreeMap<String, i64>>,
}
#[derive(Serialize)]
struct BinaryLedgerRef<'a> {
    days: &'a BTreeMap<String, BTreeMap<String, Counts>>, hours: &'a BTreeMap<String, i64>,
    fine: &'a BTreeMap<String, BTreeMap<String, i64>>, projects: &'a BTreeMap<String, BTreeMap<String, i64>>,
}
#[derive(Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct DayLedger {
    #[serde(default)] token_accounting_basis: Option<String>,
    #[serde(default)] accounting_detail_unavailable: Option<bool>,
    #[serde(default)] accounting_raw_evidence: Option<Vec<Ledger>>,
    days: BTreeMap<String, BTreeMap<String, Counts>>,
    #[serde(default)] hours: BTreeMap<String, i64>,
    #[serde(default)] fine: BTreeMap<String, BTreeMap<String, i64>>,
    #[serde(default)] projects: BTreeMap<String, BTreeMap<String, i64>>,
    #[serde(default)] day_schema: u32,
    #[serde(default)] day_buckets: Option<BTreeMap<String, DayBucket>>,
    #[serde(default)] legacy_day_labels: std::collections::BTreeSet<String>,
    #[serde(default)] overlapping_day_buckets: BTreeMap<String, DayBucket>,
    #[serde(default)] overlapping_legacy_days: BTreeMap<String, BTreeMap<String, Counts>>,
    #[serde(default)] overlapping_legacy_projects: BTreeMap<String, BTreeMap<String, i64>>,
}
// JSON publication borrows retained maps; serializing a cache must not clone history.
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct DayLedgerRef<'a> {
    #[serde(skip_serializing_if = "Option::is_none")]
    token_accounting_basis: &'a Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    accounting_detail_unavailable: &'a Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    accounting_raw_evidence: &'a Option<Vec<Ledger>>,
    days: &'a BTreeMap<String, BTreeMap<String, Counts>>,
    hours: &'a BTreeMap<String, i64>,
    fine: &'a BTreeMap<String, BTreeMap<String, i64>>,
    projects: &'a BTreeMap<String, BTreeMap<String, i64>>,
    day_schema: u32,
    day_buckets: &'a BTreeMap<String, DayBucket>,
    legacy_day_labels: &'a std::collections::BTreeSet<String>,
    overlapping_day_buckets: &'a BTreeMap<String, DayBucket>,
    overlapping_legacy_days: &'a BTreeMap<String, BTreeMap<String, Counts>>,
    overlapping_legacy_projects: &'a BTreeMap<String, BTreeMap<String, i64>>,
}

impl Serialize for Ledger {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        if !serializer.is_human_readable() {
            return BinaryLedgerRef { days: &self.days, hours: &self.hours, fine: &self.fine, projects: &self.projects }.serialize(serializer);
        }
        DayLedgerRef {
            token_accounting_basis: &self.token_accounting_basis,
            accounting_detail_unavailable: &self.accounting_detail_unavailable,
            accounting_raw_evidence: &self.accounting_raw_evidence,
            days: &self.days, hours: &self.hours, fine: &self.fine, projects: &self.projects,
            day_schema: 1, day_buckets: &self.day_buckets, legacy_day_labels: &self.legacy_day_labels,
            overlapping_day_buckets: &self.overlapping_day_buckets,
            overlapping_legacy_days: &self.overlapping_legacy_days,
            overlapping_legacy_projects: &self.overlapping_legacy_projects,
        }.serialize(serializer)
    }
}
impl<'de> Deserialize<'de> for Ledger {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let value = if !deserializer.is_human_readable() {
            let old = BinaryLedger::deserialize(deserializer)?;
            Ledger { legacy_day_labels: old.days.keys().chain(old.projects.keys()).cloned().collect(),
                days: old.days, hours: old.hours, fine: old.fine, projects: old.projects, ..Default::default() }
        } else {
            let old = DayLedger::deserialize(deserializer)?;
            if old.token_accounting_basis.as_deref().is_some_and(|basis| !["codex-input-disjoint-v1", "codex-accounting-unknown"].contains(&basis))
                || (old.token_accounting_basis.as_deref() == Some("codex-accounting-unknown") && old.accounting_detail_unavailable != Some(true))
                || old.accounting_raw_evidence.as_ref().is_some_and(|rows| rows.len() > 1 || rows.iter().any(|row| row.accounting_raw_evidence.is_some())) {
                return Err(serde::de::Error::custom("Unsupported token accounting basis"));
            }
            if old.day_schema > 1 || (old.day_schema == 1 && old.day_buckets.is_none())
                || (old.day_schema == 0 && old.day_buckets.as_ref().is_some_and(|b| !b.is_empty())) {
                return Err(serde::de::Error::custom("Unsupported or incomplete civil-day metadata"));
            }
            Ledger { token_accounting_basis: old.token_accounting_basis, accounting_detail_unavailable: old.accounting_detail_unavailable,
                accounting_raw_evidence: old.accounting_raw_evidence, legacy_day_labels: if old.day_schema == 0 { old.days.keys().chain(old.projects.keys()).cloned().collect() } else { old.legacy_day_labels },
                days: old.days, hours: old.hours, fine: old.fine, projects: old.projects,
                day_buckets: old.day_buckets.unwrap_or_default(), overlapping_day_buckets: old.overlapping_day_buckets,
                overlapping_legacy_days: old.overlapping_legacy_days, overlapping_legacy_projects: old.overlapping_legacy_projects }
        };
        if !value.valid_day_evidence() { return Err(serde::de::Error::custom("Inconsistent civil-day ownership")); }
        Ok(value)
    }
}

/// Hours of history kept at 5-minute resolution.
pub const FINE_HOURS: f64 = 48.0;

impl Ledger {
    /// Project the known scanner cache basis exactly once. Unknown write allocation in
    /// derived dimensions is withheld; its original observations remain separate evidence.
    pub fn codex_accounting_projection(&self) -> Self {
        if self.token_accounting_basis.is_some() { return self.clone(); }
        let mut result = self.clone();
        let mut writes = false;
        fn normalize(rows: &mut BTreeMap<String, BTreeMap<String, Counts>>, writes: &mut bool) -> bool {
            for models in rows.values_mut() {
                for counts in models.values_mut() {
                    if counts.input < counts.cache_write { return false; }
                    *writes |= counts.cache_write > 0;
                    counts.input -= counts.cache_write;
                }
            }
            true
        }
        if !normalize(&mut result.days, &mut writes) || !normalize(&mut result.overlapping_legacy_days, &mut writes) {
            return self.unknown_codex_accounting();
        }
        for bucket in result.day_buckets.values_mut().chain(result.overlapping_day_buckets.values_mut()) {
            for counts in bucket.models.values_mut() {
                if counts.input < counts.cache_write { return self.unknown_codex_accounting(); }
                writes |= counts.cache_write > 0;
                counts.input -= counts.cache_write;
            }
        }
        result.token_accounting_basis = Some("codex-input-disjoint-v1".into());
        if writes {
            result.accounting_detail_unavailable = Some(true);
            result.accounting_raw_evidence = Some(vec![self.clone()]);
            result.projects.clear(); result.overlapping_legacy_projects.clear();
            result.hours.clear(); result.fine.clear();
            for bucket in result.day_buckets.values_mut().chain(result.overlapping_day_buckets.values_mut()) { bucket.projects.clear(); }
        }
        if !result.valid_day_evidence() { return self.unknown_codex_accounting(); }
        result
    }

    pub fn unknown_codex_accounting(&self) -> Self {
        let mut original = self.clone(); original.accounting_raw_evidence = None;
        Self { token_accounting_basis: Some("codex-accounting-unknown".into()),
            accounting_detail_unavailable: Some(true), accounting_raw_evidence: Some(vec![original]), ..Self::default() }
    }

    pub fn is_empty(&self) -> bool {
        self.days.is_empty()
    }

    pub fn add(&mut self, day: &str, model: &str, counts: &Counts) {
        let models = match self.days.get_mut(day) {
            Some(models) => models,
            None => self.days.entry(day.to_string()).or_default(),
        };
        match models.get_mut(model) {
            Some(existing) => existing.add(counts),
            None => {
                models.insert(model.to_string(), *counts);
            }
        }
    }

    pub fn add_hour(&mut self, hour: &str, tokens: i64) {
        match self.hours.get_mut(hour) {
            Some(value) => *value += tokens,
            None => {
                self.hours.insert(hour.to_string(), tokens);
            }
        }
    }

    pub fn add_fine(&mut self, key: &str, model: &str, tokens: i64) {
        let models = match self.fine.get_mut(key) {
            Some(models) => models,
            None => self.fine.entry(key.to_string()).or_default(),
        };
        match models.get_mut(model) {
            Some(value) => *value += tokens,
            None => {
                models.insert(model.to_string(), tokens);
            }
        }
    }

    pub fn add_project(&mut self, day: &str, project: &str, tokens: i64) {
        let projects = match self.projects.get_mut(day) {
            Some(projects) => projects,
            None => self.projects.entry(day.to_string()).or_default(),
        };
        match projects.get_mut(project) {
            Some(value) => *value += tokens,
            None => { projects.insert(project.to_string(), tokens); }
        }
    }

    /// Adds one usage record's tokens to its day, and to its hour and 5-minute buckets when recent.
    pub fn record(&mut self, keyer: &mut crate::util::DayKeyer, time: f64, model: &str, counts: &Counts, project: Option<&str>, hours_since: f64, fine_since: f64) {
        if let Some((id, bucket)) = keyer.bucket_id_and_ref(time) {
            let day = bucket.label.as_str();
            self.add(day, model, counts);
            self.add_owned_ref(id, bucket, model, counts, project);
            if let Some(project) = project { self.add_project(day, project, counts.total()); }
        } else {
            let day = keyer.key(time);
            self.add(&day, model, counts);
            if !self.legacy_day_labels.contains(day.as_str()) {
                self.legacy_day_labels.insert(day.clone());
            }
            if let Some(project) = project { self.add_project(&day, project, counts.total()); }
        }
        if time >= hours_since {
            self.add_hour(&keyer.hour(time), counts.total());
        }
        if time >= fine_since {
            self.add_fine(&keyer.fine(time), model, counts.total());
        }
    }

    pub fn add_owned_ref(&mut self, id: &str, bucket: &DayBucket, model: &str, counts: &Counts, project: Option<&str>) {
        let stored = match self.day_buckets.get_mut(id) {
            Some(stored) => stored,
            None => self.day_buckets.entry(id.to_string()).or_insert_with(|| bucket.clone()),
        };
        match stored.models.get_mut(model) {
            Some(existing) => existing.add(counts),
            None => { stored.models.insert(model.to_string(), *counts); }
        }
        if let Some(project) = project {
            let total = counts.total();
            match stored.projects.get_mut(project) {
                Some(existing) => *existing += total,
                None => { stored.projects.insert(project.to_string(), total); }
            }
        }
    }

    pub fn add_owned(&mut self, bucket: DayBucket, model: &str, counts: &Counts, project: Option<&str>) {
        let stored = self.day_buckets.entry(bucket.id()).or_insert(bucket);
        match stored.models.get_mut(model) {
            Some(existing) => existing.add(counts),
            None => { stored.models.insert(model.to_string(), *counts); }
        }
        if let Some(project) = project {
            let total = counts.total();
            match stored.projects.get_mut(project) {
                Some(existing) => *existing += total,
                None => { stored.projects.insert(project.to_string(), total); }
            }
        }
    }

    /// Exact field-by-field remainder. Explicit legacy zero rows remain inspectable.
    pub fn unresolved(&self) -> Ledger {
        let mut value = Ledger { days: self.days.clone(), projects: self.projects.clone(), ..Default::default() };
        let owned_labels: std::collections::BTreeSet<_> = self.day_buckets.values().map(|b| b.label.as_str()).collect();
        for bucket in self.day_buckets.values() {
            for (model, owned) in &bucket.models {
                if let Some(raw) = value.days.get_mut(&bucket.label).and_then(|r| r.get_mut(model)) { raw.subtract(owned); }
            }
            for (name, owned) in &bucket.projects {
                if let Some(raw) = value.projects.get_mut(&bucket.label).and_then(|r| r.get_mut(name)) { *raw -= owned; }
            }
        }
        value.days.retain(|label, rows| { rows.retain(|_, c| !c.is_zero() || self.legacy_day_labels.contains(label) || !owned_labels.contains(label.as_str())); !rows.is_empty() });
        value.projects.retain(|label, rows| { rows.retain(|_, n| *n != 0 || self.legacy_day_labels.contains(label) || !owned_labels.contains(label.as_str())); !rows.is_empty() });
        value
    }

    pub fn valid_day_evidence(&self) -> bool {
        if !self.day_buckets.iter().chain(self.overlapping_day_buckets.iter()).all(|(id, b)| b.matches_id(id) && b.valid()) { return false; }
        let valid_counts = |rows: &BTreeMap<String, BTreeMap<String, Counts>>| rows.values().all(|r| r.values().all(Counts::valid));
        if !valid_counts(&self.days) || !valid_counts(&self.overlapping_legacy_days)
            || !self.day_buckets.values().chain(self.overlapping_day_buckets.values()).all(|b| b.models.values().all(Counts::valid) && b.projects.values().all(|n| *n >= 0)) { return false; }
        if self.day_buckets.len() == 1 {
            let b = self.day_buckets.values().next().unwrap();
            let day_rows = self.days.get(b.label.as_str());
            for (m, c) in &b.models {
                let Some(raw) = day_rows.and_then(|r| r.get(m.as_str())) else { return false };
                if !raw.covers(c) { return false; }
            }
            let proj_rows = self.projects.get(b.label.as_str());
            for (p, n) in &b.projects {
                if proj_rows.and_then(|r| r.get(p.as_str())).map_or(true, |v| v < n) { return false; }
            }
        } else if !self.day_buckets.is_empty() {
            let mut owned_days: std::collections::HashMap<(&str, &str), Counts> = std::collections::HashMap::new();
            let mut owned_projects: std::collections::HashMap<(&str, &str), i64> = std::collections::HashMap::new();
            for b in self.day_buckets.values() {
                for (m, c) in &b.models {
                    if !owned_days.entry((b.label.as_str(), m.as_str())).or_default().checked_add(c) { return false; }
                }
                for (p, n) in &b.projects {
                    let row = owned_projects.entry((b.label.as_str(), p.as_str())).or_default();
                    let Some(sum) = row.checked_add(*n) else { return false };
                    *row = sum;
                }
            }
            for ((d, m), c) in &owned_days {
                let Some(raw) = self.days.get(*d).and_then(|r| r.get(*m)) else { return false };
                if !raw.covers(c) { return false; }
            }
            for ((d, p), n) in &owned_projects {
                if self.projects.get(*d).and_then(|r| r.get(*p)).map_or(true, |v| v < n) { return false; }
            }
        }
        fn bounded_models(rows: impl Iterator<Item = Counts>) -> bool {
            let mut total = Counts::default();
            rows.into_iter().all(|c| total.checked_add(&c) && total.total() <= 9_000_000_000_000_000 && total.requests <= 9_000_000_000_000_000)
        }
        for rows in [&self.days,&self.overlapping_legacy_days] { if !bounded_models(rows.values().flat_map(|r| r.values().copied())) { return false; } }
        for rows in [&self.day_buckets,&self.overlapping_day_buckets] { if !bounded_models(rows.values().flat_map(|b| b.models.values().copied())) { return false; } }
        for rows in [&self.projects,&self.overlapping_legacy_projects] {
            let mut total = 0i64; for n in rows.values().flat_map(|r| r.values()) { if *n < 0 { return false; }
                let Some(sum) = total.checked_add(*n) else { return false; }; if sum > 9_000_000_000_000_000 { return false; } total = sum;
            }
        }
        true
    }

    /// Replace only supplied opaque days, treating counts and projects as one source.
    /// A missing dimension of a supplied day is unknown; omitted days retain their evidence.
    pub fn replace_overlapping_legacy_days(&mut self, source: Ledger) {
        for day in source.days.keys() {
            if !source.projects.contains_key(day) { self.overlapping_legacy_projects.remove(day); }
        }
        for day in source.projects.keys() {
            if !source.days.contains_key(day) { self.overlapping_legacy_days.remove(day); }
        }
        self.overlapping_legacy_days.extend(source.days);
        self.overlapping_legacy_projects.extend(source.projects);
    }

    pub fn qualified(&self) -> Ledger {
        let mut result = Ledger::default();
        for bucket in self.day_buckets.values() {
            for (model,c) in &bucket.models { result.add(&bucket.label, model, c); }
            for (project,n) in &bucket.projects { result.add_project(&bucket.label, project, *n); }
        }
        result
    }

    /// A refetch removes only complete owned absolute intervals. Straddling and unqualified
    /// observations stay separate possible-overlap evidence rather than guessed/rebucketed.
    pub fn replace_interval(&mut self, start: f64, end: f64, fetched: &Ledger) {
        let unresolved = self.unresolved();
        for (d, rows) in unresolved.days { self.overlapping_legacy_days.insert(d, rows); }
        for (d, rows) in unresolved.projects { self.overlapping_legacy_projects.insert(d, rows); }
        let old = std::mem::take(&mut self.day_buckets);
        self.days.clear(); self.projects.clear(); self.legacy_day_labels.clear();
        for (id,bucket) in old {
            if bucket.end <= start || bucket.start >= end {
                for (m,c) in &bucket.models { self.add(&bucket.label,m,c); }
                for (p,n) in &bucket.projects { self.add_project(&bucket.label,p,*n); }
                self.day_buckets.insert(id,bucket);
            } else if bucket.start < start || bucket.end > end { self.overlapping_day_buckets.insert(id,bucket); }
        }
        // Fetch the complete UTC hour containing a fractional civil-day boundary.
        let detail_start = (start / 3600.0).floor() * 3600.0;
        self.hours.retain(|key,_| crate::util::utc_hour_secs(key).map_or(true, |t| t < detail_start || t >= end));
        self.fine.retain(|key,_| crate::util::utc_fine_secs(key).map_or(true, |t| t < detail_start || t >= end));
        self.merge(fetched);
    }

    pub fn merge(&mut self, other: &Ledger) {
        for day in &other.legacy_day_labels {
            if !self.legacy_day_labels.contains(day.as_str()) {
                self.legacy_day_labels.insert(day.clone());
            }
        }
        if !other.overlapping_day_buckets.is_empty() {
            self.overlapping_day_buckets.extend(other.overlapping_day_buckets.clone());
        }
        if !other.overlapping_legacy_days.is_empty() {
            self.overlapping_legacy_days.extend(other.overlapping_legacy_days.clone());
        }
        if !other.overlapping_legacy_projects.is_empty() {
            self.overlapping_legacy_projects.extend(other.overlapping_legacy_projects.clone());
        }
        for (id, bucket) in &other.day_buckets {
            let matches = bucket.matches_id(id);
            let row = if matches {
                match self.day_buckets.get_mut(id.as_str()) {
                    Some(existing) => existing,
                    None => self.day_buckets.entry(id.clone()).or_insert_with(|| DayBucket {
                        context: bucket.context.clone(),
                        label: bucket.label.clone(),
                        start: bucket.start,
                        end: bucket.end,
                        models: BTreeMap::new(),
                        projects: BTreeMap::new(),
                    }),
                }
            } else {
                self.day_buckets.entry(bucket.id()).or_insert_with(|| DayBucket {
                    context: bucket.context.clone(),
                    label: bucket.label.clone(),
                    start: bucket.start,
                    end: bucket.end,
                    models: BTreeMap::new(),
                    projects: BTreeMap::new(),
                })
            };
            for (m, c) in &bucket.models {
                match row.models.get_mut(m.as_str()) {
                    Some(existing) => existing.add(c),
                    None => { row.models.insert(m.clone(), *c); }
                }
            }
            for (p, n) in &bucket.projects {
                match row.projects.get_mut(p.as_str()) {
                    Some(existing) => *existing += *n,
                    None => { row.projects.insert(p.clone(), *n); }
                }
            }
        }
        for (day, models) in &other.days {
            for (model, counts) in models {
                self.add(day, model, counts);
            }
        }
        for (hour, tokens) in &other.hours {
            self.add_hour(hour, *tokens);
        }
        for (key, models) in &other.fine {
            for (model, tokens) in models {
                self.add_fine(key, model, *tokens);
            }
        }
        for (day, projects) in &other.projects {
            for (project, tokens) in projects { self.add_project(day, project, *tokens); }
        }
    }

    /// Drops whole days on or after `start` (and their hours and buckets), before a re-fetch.
    pub fn remove_days_since(&mut self, start: &str) {
        self.day_buckets.retain(|_, b| b.label.as_str() < start);
        self.legacy_day_labels.retain(|day| day.as_str() < start);
        self.days.retain(|day, _| day.as_str() < start);
        self.projects.retain(|day, _| day.as_str() < start);
        let midnight = crate::util::local_midnight_secs(start);
        let first_hour = midnight.map(crate::util::utc_hour_key).unwrap_or_else(|| start.to_string());
        let first_fine = midnight.map(crate::util::utc_fine_key).unwrap_or_else(|| start.to_string());
        self.hours.retain(|hour, _| hour.as_str() < first_hour.as_str());
        self.fine.retain(|key, _| key.as_str() < first_fine.as_str());
    }

    /// Keeps days from `first_day`, hours from `first_hour` and 5-minute buckets from `first_fine`.
    pub fn trim(&mut self, first_day: &str, first_hour: &str) {
        self.day_buckets.retain(|_, b| b.label.as_str() >= first_day);
        self.legacy_day_labels.retain(|day| day.as_str() >= first_day);
        self.days.retain(|day, _| day.as_str() >= first_day);
        self.projects.retain(|day, _| day.as_str() >= first_day);
        self.trim_recent(first_hour, "");
    }

    pub fn trim_recent(&mut self, first_hour: &str, first_fine: &str) {
        self.hours.retain(|hour, _| hour.as_str() >= first_hour);
        if !first_fine.is_empty() {
            self.fine.retain(|key, _| key.as_str() >= first_fine);
        }
    }

    pub fn daily_totals(&self) -> BTreeMap<String, i64> {
        self.days.iter().map(|(day, models)| (day.clone(), models.values().map(Counts::total).sum())).collect()
    }
}

/// Account-wide token history from Codex's `account/usage/read` (its usage calendar).
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct CodexTokenUsage {
    pub daily: BTreeMap<String, i64>,
    pub lifetime_tokens: Option<i64>,
    pub peak_daily_tokens: Option<i64>,
    pub current_streak_days: Option<i64>,
    pub longest_streak_days: Option<i64>,
    pub longest_turn_seconds: Option<i64>,
}

/// The last successful read for one Codex or Claude login.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct CachedAccount {
    pub email: String,
    pub plan: Option<String>,
    #[serde(default)]
    pub account_type: Option<String>,
    #[serde(default)]
    pub workspace: Option<String>,
    pub entries: Vec<Entry>,
    pub available_reset_count: Option<i64>,
    #[serde(default, deserialize_with = "crate::model::optional_codex_credits")]
    pub codex_credits: Option<crate::model::CodexCredits>,
    pub updated_at: f64,
    pub token_usage: Option<CodexTokenUsage>,
    /// The peer device this reading came from; None for this PC's own reads.
    #[serde(default)]
    pub device: Option<String>,
    /// Claude's account UUID, when known (Claude accounts only).
    #[serde(default)]
    pub account_uuid: Option<String>,
    /// Verified Claude organization. Legacy observations have no organization UUID.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub organization_uuid: Option<String>,
    /// Latest origin read was unavailable; quota values remain usable only as last-known.
    #[serde(default)]
    pub source_unavailable: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub quota_source: Option<String>,
    #[serde(default)]
    pub quota_unconfirmed: bool,
    /// When conflicting reset evidence was discovered, separate from the raw read time.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub quota_unconfirmed_at: Option<f64>,
    /// Reset invalidation is separate from the provider's original windows.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub announced_reset_at: Option<f64>,
}

pub type CachedCodexAccount = CachedAccount;

/// A Claude quota owner needs both provider identifiers. Presentation and history keys
/// remain separate so an email rename neither splits current quota nor rewrites history.
#[derive(Clone, Copy)]
pub(crate) struct ClaudeOwner<'a> {
    pub account: &'a str,
    pub organization: &'a str,
}

impl<'a> ClaudeOwner<'a> {
    pub fn new(account: Option<&'a str>, organization: Option<&'a str>) -> Option<Self> {
        let (account, organization) = (account?.trim(), organization?.trim());
        (!account.is_empty() && !organization.is_empty()).then_some(Self { account, organization })
    }

    pub fn matches_or_legacy(a: Option<Self>, b: Option<Self>, legacy: impl FnOnce() -> bool) -> bool {
        match (a, b) {
            (Some(a), Some(b)) => a == b,
            (None, None) => legacy(),
            _ => false,
        }
    }
}

impl PartialEq for ClaudeOwner<'_> {
    fn eq(&self, other: &Self) -> bool {
        self.account.eq_ignore_ascii_case(other.account) && self.organization.eq_ignore_ascii_case(other.organization)
    }
}

pub struct AccountWindow<'a> {
    pub entry: &'a Entry,
    pub used: Option<f64>,
    pub refilled: bool,
}

impl CachedAccount {
    pub fn id(&self) -> String {
        account_id(&self.email, self.account_type.as_deref(), self.workspace.as_deref())
    }

    pub(crate) fn claude_owner(&self) -> Option<ClaudeOwner<'_>> {
        ClaudeOwner::new(self.account_uuid.as_deref(), self.organization_uuid.as_deref())
    }

    pub(crate) fn superseded_by_claude_owner(&self, owner: ClaudeOwner<'_>) -> bool {
        same_provider_uuid(self.account_uuid.as_deref(), Some(owner.account))
            && self.claude_owner().map_or(true, |saved| saved == owner)
    }

    fn same_partition(&self, key: &str, account: Option<&str>, organization: Option<&str>) -> bool {
        self.id() == key && match (self.organization_uuid.as_deref(), organization) {
            (None, None) => true,
            (Some(a), Some(b)) => same_provider_uuid(Some(a), Some(b)) && same_provider_uuid(self.account_uuid.as_deref(), account),
            _ => false,
        }
    }

    pub fn awaits_announced_reset(&self, now: f64) -> bool {
        self.announced_reset_at.is_some_and(|date| date > self.updated_at && date <= now)
    }

    /// A passed reset invalidates the last reading; current usage needs a new read.
    pub fn windows(&self, now: f64) -> Vec<AccountWindow<'_>> {
        let Some(main) = crate::model::main_bucket(&self.entries) else { return vec![] };
        self.entries
            .iter()
            .filter(|e| e.bucket_id == main)
            .map(|entry| {
                let refilled = self.awaits_announced_reset(now) || entry.window.resets_at.map(|r| r <= now).unwrap_or(false);
                AccountWindow { entry, used: if refilled || self.quota_unconfirmed { None } else { entry.window.used }, refilled }
            })
            .collect()
    }

    /// Retain the announcement separately; provider percentages and deadlines stay as read.
    pub fn roll_for_announced_reset(&mut self, reset: &crate::universal_reset::UniversalReset, now: f64) -> bool {
        if reset.date > now || self.updated_at >= reset.date
            || self.announced_reset_at.is_some_and(|old| old >= reset.date) { return false; }
        self.announced_reset_at = Some(reset.date);
        true
    }

    /// Remaining quota in the most constrained main window.
    pub fn remaining(&self, now: f64) -> Option<f64> {
        let windows = self.windows(now);
        if windows.is_empty() || windows.iter().any(|w| w.used.is_none()) {
            None
        } else {
            let used: Vec<f64> = windows.iter().filter_map(|w| w.used).collect();
            Some(100.0 - used.iter().cloned().fold(0.0, f64::max))
        }
    }
}

/// Missing Claude organization metadata stays unknown; it must not inherit another
/// workspace's quota merely because the email matches. Codex logins carry their plan class
/// (`codex_account_kind`) as the account type; an unclassified Codex login keeps the email-only ID.
pub fn account_id(email: &str, account_type: Option<&str>, workspace: Option<&str>) -> String {
    let email = email.trim().to_lowercase();
    let normalized = |value: Option<&str>| value.map(str::trim).filter(|s| !s.is_empty()).map(str::to_lowercase);
    let account_type = normalized(account_type);
    let workspace = normalized(workspace);
    if account_type.is_none() && workspace.is_none() {
        return email;
    }
    format!("{email}\u{1f}{}\u{1f}{}", account_type.as_deref().unwrap_or(""), workspace.as_deref().unwrap_or(""))
}

/// The logins to list, count and export (macOS `CachedAccount.visibleAccounts`): an email-only
/// reading superseded by a newer one of the same email with a known type or workspace is kept as
/// history, not counted as a second login. Known workspaces stay separate.
pub fn visible_accounts(accounts: &[CachedAccount]) -> Vec<CachedAccount> {
    let login = |account: &CachedAccount| account.email.trim().to_lowercase();
    let scoped = |account: &CachedAccount| [account.account_type.as_deref(), account.workspace.as_deref()]
        .into_iter().flatten().any(|value| !value.trim().is_empty());
    accounts.iter().filter(|candidate| candidate.organization_uuid.is_some() || scoped(candidate) || !accounts.iter().any(|other| {
        scoped(other) && login(other) == login(candidate) && other.updated_at > candidate.updated_at
    })).cloned().collect()
}

pub(crate) fn same_provider_uuid(a: Option<&str>, b: Option<&str>) -> bool {
    a.zip(b).is_some_and(|(a, b)| !a.trim().is_empty() && a.trim().eq_ignore_ascii_case(b.trim()))
}

/// Current Claude account projection. Saved observations remain unchanged, including older
/// aliases after a verified email rename and legacy rows with an unknown organization.
pub(crate) fn current_claude_accounts(accounts: &[CachedAccount]) -> impl Iterator<Item = &CachedAccount> {
    accounts.iter().enumerate().filter_map(move |(index, candidate)| {
        let superseded = accounts.iter().enumerate().any(|(other_index, other)| {
            if index == other_index || !other.claude_owner().is_some_and(|owner| candidate.superseded_by_claude_owner(owner)) {
                return false;
            }
            candidate.claude_owner().is_none()
                || other.updated_at.total_cmp(&candidate.updated_at)
                    .then_with(|| other.device.is_none().cmp(&candidate.device.is_none()))
                    .then_with(|| index.cmp(&other_index)).is_gt()
        });
        (!superseded).then_some(candidate)
    })
}

/// Each login's latest limits (and Codex history), so switching accounts does not lose them.
/// Stored in `%LOCALAPPDATA%\AI Meter\<provider>-accounts.json`.
#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct AccountCache {
    pub accounts: Vec<CachedAccount>,
    #[serde(skip)]
    file: String,
    /// Codex only (`classify_codex_plans`): email-only entries are classified by plan or taken over.
    #[serde(skip)]
    codex: bool,
    /// This provider's newest reset announced for everyone that has already happened (`apply_announced_reset`).
    #[serde(skip)]
    announced: Option<crate::universal_reset::UniversalReset>,
}

pub type CodexAccounts = AccountCache;

impl AccountCache {
    pub fn load(file: &str) -> AccountCache {
        let mut cache: AccountCache = std::fs::read(app_data_dir().join(file)).ok().and_then(|d| serde_json::from_slice(&d).ok()).unwrap_or_default();
        cache.file = file.to_string();
        cache
    }

    pub fn save(&self) {
        if self.file.is_empty() {
            return;
        }
        if let Ok(data) = serde_json::to_vec_pretty(self) {
            let _ = atomic_write(&app_data_dir().join(&self.file), &data);
        }
    }

    pub fn from_accounts(accounts: Vec<CachedAccount>) -> AccountCache {
        AccountCache { accounts, file: String::new(), codex: false, announced: None }
    }

    /// Rolls every saved login read before the provider's newest reset announced for everyone
    /// (`CachedAccount::roll_for_announced_reset`), and keeps the reset so later recorded readings
    /// from before it roll too. Returns whether a saved login changed, so the caller saves.
    pub fn apply_announced_reset(&mut self, reset: Option<crate::universal_reset::UniversalReset>, now: f64) -> bool {
        // Kept only once it has happened, so a later recorded reading can roll without a clock.
        self.announced = reset.filter(|r| r.date <= now);
        let Some(reset) = self.announced.clone() else { return false };
        let mut changed = false;
        for account in &mut self.accounts {
            changed |= account.roll_for_announced_reset(&reset, now);
        }
        changed
    }

    /// Entries saved before Codex logins carried a plan class were keyed by email alone, so a personal login and a
    /// workspace login on that email shared one entry. Each such entry joins the class of its saved plan; if that
    /// identity already has an entry, the newer reading wins and keeps the other's token history when it has none.
    /// Claude's missing organization metadata is never inferred, so only the Codex cache calls this.
    pub fn classify_codex_plans(mut self) -> AccountCache {
        let mut result: Vec<CachedAccount> = Vec::new();
        for mut account in std::mem::take(&mut self.accounts) {
            if account.account_type.is_none() && account.workspace.is_none() {
                account.account_type = crate::model::codex_account_kind(account.plan.as_deref()).map(str::to_string);
            }
            match result.iter_mut().find(|a| a.id() == account.id()) {
                Some(kept) => {
                    let older = if kept.updated_at >= account.updated_at { account } else { std::mem::replace(kept, account) };
                    if kept.token_usage.is_none() { kept.token_usage = older.token_usage; }
                }
                None => result.push(account),
            }
        }
        self.accounts = result;
        self.codex = true;
        self
    }

    /// Codex only: an email-only entry whose plan gives no class (token history read before any plan, or a
    /// planless reading) is taken over by the first classified reading of that email instead of being kept
    /// beside it, where its account-wide history would be counted twice.
    fn unclassified_index(&self, email: &str, account_type: Option<&str>) -> Option<usize> {
        if !self.codex || account_type.is_none() { return None; }
        let legacy = account_id(email, None, None);
        self.accounts.iter().position(|a| a.id() == legacy && a.workspace.is_none()
            && crate::model::codex_account_kind(a.plan.as_deref()).is_none())
    }

    /// Records a reading; `device` names the peer it came from. The newest reading per login wins.
    pub fn record(&mut self, report: &UsageReport, at: f64, device: Option<&str>) {
        let Some(email) = report.account.clone() else { return };
        let received_at = at;
        let at = report.observed_at.unwrap_or(at);
        let incoming_cutoff = report.quota_unconfirmed.then_some(report.quota_unconfirmed_at).flatten()
            .filter(|date| date.is_finite() && *date >= at && *date <= received_at);
        if report.entries.is_empty() && report.codex_credits.is_none() {
            return;
        }
        let id = account_id(&email, report.account_type.as_deref(), report.workspace.as_deref());
        let same_partition = |account: &CachedAccount| account.same_partition(&id, report.account_uuid.as_deref(), report.organization_uuid.as_deref());
        let previous = self.accounts.iter().find(|account| same_partition(account)).cloned();
        let local_desktop = device.is_none() && report.source_device.is_none()
            && report.quota_source.as_deref() == Some("claude_desktop");
        let conflicts = |account: &CachedAccount| local_desktop && account.quota_source.is_none()
            && account.entries.iter().any(|cached| report.entries.iter().any(|fallback|
                cached.id == fallback.id && cached.window.used.zip(fallback.window.used)
                    .is_some_and(|(api, desktop)| api > desktop + 1.0)));
        // A saved time ahead of the clock was read before the clock was corrected, so it is not newer.
        if previous.as_ref().is_some_and(|p| (p.updated_at > at && p.updated_at <= crate::util::now_secs() + crate::sync::PEER_CLOCK_SKEW)
            || (p.updated_at == at && conflicts(p))
            || (p.quota_unconfirmed && report.quota_source.is_some())) {
            // An older sample can still carry a later announcement invalidating our newer
            // pre-reset observation. Merge that evidence without replacing quota or read time.
            if let Some(account) = self.accounts.iter_mut().find(|account| same_partition(account)) {
                let cutoff = if (conflicts(account) || (account.quota_unconfirmed && local_desktop))
                    && received_at.is_finite() && received_at > account.updated_at {
                    Some(received_at)
                } else { incoming_cutoff.filter(|date| *date > account.updated_at) };
                if let Some(cutoff) = cutoff {
                    account.quota_unconfirmed = true;
                    account.quota_unconfirmed_at = Some(account.quota_unconfirmed_at.map_or(cutoff, |old| old.max(cutoff)));
                    account.source_unavailable = true;
                }
                if let Some(date) = report.announced_reset_at.filter(|date| date.is_finite() && *date > account.updated_at) {
                    account.announced_reset_at = Some(account.announced_reset_at.map_or(date, |old| old.max(date)));
                }
            }
            return;
        }
        let adopted = if previous.is_none() {
            self.unclassified_index(&email, report.account_type.as_deref()).map(|index| self.accounts.remove(index))
        } else { None };
        let previous = previous.or(adopted);
        let retained_cutoff = previous.as_ref().filter(|old| old.quota_unconfirmed)
            .and_then(|old| old.quota_unconfirmed_at.filter(|date| date.is_finite() && *date >= old.updated_at));
        let quota_unconfirmed = report.quota_unconfirmed || previous.as_ref().is_some_and(|old|
            old.quota_unconfirmed && (report.quota_source.is_some() || at <= retained_cutoff.unwrap_or(old.updated_at)));
        let quota_unconfirmed_at = quota_unconfirmed.then(|| [incoming_cutoff, retained_cutoff]
            .into_iter().flatten().max_by(f64::total_cmp)).flatten();
        self.accounts.retain(|account| !same_partition(account));
        self.accounts.insert(0, CachedAccount {
            email,
            plan: report.plan.clone().or_else(|| previous.as_ref().and_then(|p| p.plan.clone())),
            account_type: report.account_type.clone(),
            workspace: report.workspace.clone(),
            entries: report.entries.clone(),
            available_reset_count: report.available_reset_count,
            codex_credits: report.codex_credits.clone(),
            source_unavailable: report.source_unavailable || quota_unconfirmed,
            quota_source: report.quota_source.clone(),
            quota_unconfirmed, quota_unconfirmed_at,
            announced_reset_at: [report.announced_reset_at, previous.as_ref().and_then(|p| p.announced_reset_at)]
                .into_iter().flatten().filter(|date| date.is_finite() && *date > at)
                .max_by(f64::total_cmp),
            updated_at: at,
            account_uuid: report.account_uuid.clone().or_else(|| previous.as_ref().and_then(|p| p.account_uuid.clone())),
            organization_uuid: report.organization_uuid.clone(),
            token_usage: previous.and_then(|p| p.token_usage),
            device: device.map(str::to_string),
        });
        if let Some(reset) = self.announced.clone() {
            self.accounts[0].roll_for_announced_reset(&reset, f64::INFINITY);
        }
    }

    /// Adopt only ordered invalidation metadata for an already-owned exact account. Peer
    /// quotas, read time, plan, source device and history never replace the local observation.
    pub fn adopt_peer_invalidation(&mut self, peer: &CachedAccount, now: f64) -> bool {
        let key = peer.id();
        let Some(account) = self.accounts.iter_mut().find(|account| {
            account.same_partition(&key, peer.account_uuid.as_deref(), peer.organization_uuid.as_deref())
        }) else { return false };
        let same_uuid = match (&account.account_uuid, &peer.account_uuid) {
            (Some(a), Some(b)) => a.eq_ignore_ascii_case(b),
            (None, None) => true,
            _ => false,
        };
        if !same_uuid { return false; }
        let mut changed = false;
        if let Some(cutoff) = (peer.quota_unconfirmed && peer.source_unavailable).then_some(peer.quota_unconfirmed_at).flatten()
            .filter(|date| date.is_finite() && *date >= peer.updated_at && *date > account.updated_at && *date <= now) {
            let newer = account.quota_unconfirmed_at.map_or(true, |old| cutoff > old);
            if newer || !account.quota_unconfirmed || !account.source_unavailable {
                account.quota_unconfirmed = true;
                account.quota_unconfirmed_at = Some(account.quota_unconfirmed_at.map_or(cutoff, |old| old.max(cutoff)));
                account.source_unavailable = true;
                changed = true;
            }
        }
        if let Some(date) = peer.announced_reset_at.filter(|date| date.is_finite()
            && *date > peer.updated_at && *date > account.updated_at && *date <= now) {
            if account.announced_reset_at.map_or(true, |old| date > old) {
                account.announced_reset_at = Some(date);
                changed = true;
            }
        }
        changed
    }

    /// Cache acceptance and current publication share the same invalidation evidence. A
    /// delayed API result keeps its own raw values/time but cannot bypass a retained conflict.
    pub fn qualify_report(&self, mut report: UsageReport) -> UsageReport {
        let Some(email) = report.account.as_deref() else { return report };
        let id = account_id(email, report.account_type.as_deref(), report.workspace.as_deref());
        let Some(account) = self.accounts.iter().find(|account| {
            account.same_partition(&id, report.account_uuid.as_deref(), report.organization_uuid.as_deref())
        }) else { return report };
        if account.quota_unconfirmed && (report.quota_source.is_some()
            || report.observed_at.map_or(true, |at| at <= account.quota_unconfirmed_at.unwrap_or(account.updated_at))) {
            report.quota_unconfirmed = true;
            report.quota_unconfirmed_at = [report.quota_unconfirmed_at, account.quota_unconfirmed_at]
                .into_iter().flatten().max_by(f64::total_cmp);
            report.source_unavailable = true;
        }
        if let Some(date) = account.announced_reset_at.filter(|date| report.observed_at.is_some_and(|at| *date > at)) {
            report.announced_reset_at = Some(report.announced_reset_at.map_or(date, |old| old.max(date)));
        }
        report
    }

    /// The newest synced reading another device made of this Claude account, keeping its own
    /// time and device.
    pub fn peer_reading(&self, account_uuid: &str) -> Option<UsageReport> {
        let account = self.accounts.iter()
            .filter(|a| a.device.is_some() && !a.entries.is_empty()
                && a.account_uuid.as_deref().is_some_and(|id| id.eq_ignore_ascii_case(account_uuid)))
            .max_by(|a, b| a.organization_uuid.is_some().cmp(&b.organization_uuid.is_some())
                .then_with(|| a.updated_at.total_cmp(&b.updated_at)))?;
        Some(UsageReport {
            entries: account.entries.clone(),
            plan: account.plan.clone(),
            account_type: account.account_type.clone(),
            workspace: account.workspace.clone(),
            account: Some(account.email.clone()),
            account_uuid: account.account_uuid.clone(),
            organization_uuid: account.organization_uuid.clone(),
            observed_at: Some(account.updated_at),
            source_device: account.device.clone(),
            source_unavailable: account.source_unavailable,
            quota_source: account.quota_source.clone(),
            quota_unconfirmed: account.quota_unconfirmed,
            quota_unconfirmed_at: account.quota_unconfirmed_at,
            announced_reset_at: account.announced_reset_at,
            ..Default::default()
        })
    }

    /// `account_type` is the login's plan class from the same read, so a personal and a workspace login on one
    /// email keep separate history.
    pub fn record_token_usage(&mut self, usage: CodexTokenUsage, email: &str, account_type: Option<&str>, at: f64) {
        let id = account_id(email, account_type, None);
        if let Some(account) = self.accounts.iter_mut().find(|a| a.id() == id) {
            account.token_usage = Some(usage);
        } else if let Some(index) = self.unclassified_index(email, account_type) {
            self.accounts[index].account_type = account_type.map(str::to_string);
            self.accounts[index].token_usage = Some(usage);
        } else {
            self.accounts.push(CachedAccount {
                email: email.to_string(),
                plan: None,
                account_type: account_type.map(str::to_string),
                workspace: None,
                entries: vec![],
                available_reset_count: None,
                codex_credits: None,
                updated_at: at,
                token_usage: Some(usage),
                device: None,
                account_uuid: None,
                organization_uuid: None,
                source_unavailable: false,
                quota_source: None, quota_unconfirmed: false, quota_unconfirmed_at: None, announced_reset_at: None,
            });
        }
    }

    /// A peer may report the same account-wide history as this PC. Take the largest observed
    /// total for each day so duplicate snapshots do not add the same tokens twice.
    pub fn merge_peer_usage(&mut self, usage: &CodexTokenUsage, email: &str, account_type: Option<&str>, at: f64) {
        let id = account_id(email, account_type, None);
        let mut merged = self.accounts.iter().position(|a| a.id() == id)
            .or_else(|| self.unclassified_index(email, account_type))
            .and_then(|index| self.accounts[index].token_usage.clone()).unwrap_or_default();
        for (day, tokens) in &usage.daily {
            let entry = merged.daily.entry(day.clone()).or_insert(0);
            *entry = (*entry).max(*tokens);
        }
        if let Some(lifetime) = usage.lifetime_tokens {
            merged.lifetime_tokens = Some(merged.lifetime_tokens.unwrap_or(0).max(lifetime));
        }
        self.record_token_usage(merged, email, account_type, at);
    }

    /// Accounts other than the live one, most remaining quota first.
    pub fn others(&self, current: Option<&str>, now: f64) -> Vec<&CachedAccount> {
        let current = current.map(str::to_lowercase);
        let mut others: Vec<&CachedAccount> = self.accounts.iter().filter(|a| Some(a.id()) != current && !a.entries.is_empty()).collect();
        others.sort_by(|a, b| {
            let key = |x: &CachedAccount| (x.remaining(now).unwrap_or(-1.0), x.updated_at);
            key(b).partial_cmp(&key(a)).unwrap_or(std::cmp::Ordering::Equal)
        });
        others
    }

    /// Account-wide daily totals summed over every cached account.
    pub fn history_daily(&self) -> BTreeMap<String, i64> {
        let mut daily = BTreeMap::new();
        for usage in self.accounts.iter().filter_map(|a| a.token_usage.as_ref()) {
            for (day, tokens) in &usage.daily {
                *daily.entry(day.clone()).or_insert(0) += tokens;
            }
        }
        daily
    }
}

/// "claude-opus-5-5" → "Opus 5.5", "claude-sonnet-4-5-20250929" → "Sonnet 4.5"; others unchanged.
pub fn model_display_name(model: &str) -> String {
    let lower = model.to_lowercase();
    let Some(rest) = lower.strip_prefix("claude-") else { return model.to_string() };
    let mut parts: Vec<&str> = rest.split('-').collect();
    if let Some(last) = parts.last() {
        if last.len() == 8 && last.chars().all(|c| c.is_ascii_digit()) {
            parts.pop();
        }
    }
    let Some(family) = parts.first() else { return model.to_string() };
    let version: Vec<&str> = parts[1..].iter().copied().filter(|p| !p.is_empty() && p.chars().all(|c| c.is_ascii_digit())).collect();
    let name = crate::model::capitalize(family);
    if version.is_empty() {
        name
    } else {
        format!("{name} {}", version.join("."))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::Window;

    #[test]
    fn superseded_email_only_logins_are_history_not_logins() {
        let account = |email: &str, account_type: Option<&str>, workspace: Option<&str>, at: f64| CachedAccount {
            email: email.into(), plan: None, account_type: account_type.map(str::to_string), workspace: workspace.map(str::to_string),
            entries: vec![], available_reset_count: None, codex_credits: None, updated_at: at, token_usage: None, device: None,
            account_uuid: None, organization_uuid: None, source_unavailable: false, quota_source: None, quota_unconfirmed: false, quota_unconfirmed_at: None, announced_reset_at: None };
        let scoped = account("me@example.com", Some("claude_max"), None, 200.0);
        let other_workspace = account("me@example.com", None, Some("Studio"), 50.0);
        let old = account(" ME@example.com ", None, None, 100.0);
        let newer_bare = account("me@example.com", None, Some(" "), 300.0);
        let solo = account("solo@example.com", None, None, 10.0);
        let visible = visible_accounts(&[old.clone(), scoped.clone(), other_workspace.clone(), solo.clone()]);
        assert_eq!(visible, [scoped.clone(), other_workspace.clone(), solo.clone()], "known workspaces stay separate");
        // An email-only reading newer than every scoped one is still the login's latest state.
        assert_eq!(visible_accounts(&[newer_bare.clone(), scoped.clone()]), [newer_bare, scoped]);
    }

    #[test]
    fn ledger_add_merge_totals() {
        let mut ledger = Ledger::default();
        let counts = Counts { input: 1, output: 2, cache_read: 3, cache_write: 4, requests: 1, cents: 0.5 };
        ledger.add("2026-09-26", "m", &counts);
        ledger.add("2026-09-26", "m", &counts);
        ledger.add("2026-09-25", "n", &counts);
        ledger.add_hour("2026-09-26T10", 20);
        assert_eq!(ledger.daily_totals()["2026-09-26"], 20);
        let mut other = Ledger::default();
        other.merge(&ledger);
        assert_eq!(other, ledger);
        other.remove_days_since("2026-09-26");
        assert_eq!(other.days.len(), 1);
        assert!(other.hours.is_empty(), "hours of removed days go too");
        other.trim("2026-09-26", "2026-09-26T00");
        assert!(other.days.is_empty());
    }

    #[test]
    fn display_names() {
        assert_eq!(model_display_name("claude-opus-5-5"), "Opus 5.5");
        assert_eq!(model_display_name("claude-sonnet-4-5-20250929"), "Sonnet 4.5");
        assert_eq!(model_display_name("gpt-6-sol"), "gpt-6-sol");
    }

    #[test]
    fn cached_accounts_refill_rank_and_keep_newest() {
        let entry = |used: f64, resets: f64| Entry { id: "codex/primary".into(), bucket_id: "codex".into(), bucket_name: "Codex".into(), window: Window::new(Some(used), Some(300), Some(resets), None) };
        let report = |email: &str, used: f64, resets: f64| UsageReport { entries: vec![entry(used, resets)], account: Some(email.into()), ..Default::default() };
        let mut cache = AccountCache::default();
        cache.record(&report("a@example.com", 90.0, 2_000.0), 1.0, None);
        cache.record(&report("b@example.com", 50.0, 500.0), 2.0, Some("laptop"));
        cache.record(&report("c@example.com", 20.0, 2_000.0), 3.0, None);
        // An older reading from elsewhere never replaces a newer one.
        cache.record(&report("c@example.com", 99.0, 2_000.0), 1.5, Some("laptop"));
        assert_eq!(cache.accounts.iter().find(|a| a.email == "c@example.com").unwrap().device, None);
        // A read time ahead of the clock was saved before the clock was corrected and does not block new readings.
        let now = crate::util::now_secs();
        let mut fast = AccountCache::default();
        fast.record(&report("d@example.com", 90.0, now + 9_000.0), now + 10_800.0, None);
        fast.record(&report("d@example.com", 40.0, now + 9_000.0), now, None);
        assert_eq!((fast.accounts[0].updated_at, fast.accounts[0].entries[0].window.used), (now, Some(40.0)));
        let others = cache.others(Some("C@example.com"), 1_000.0);
        assert_eq!(others.iter().map(|a| a.email.as_str()).collect::<Vec<_>>(), ["a@example.com", "b@example.com"]);
        assert_eq!(others[0].remaining(1_000.0), Some(10.0));
        assert_eq!(others[1].remaining(1_000.0), None, "a passed reset cannot invent 100% headroom");
        assert_eq!(others[1].device.as_deref(), Some("laptop"));
        cache.record_token_usage(CodexTokenUsage { daily: [("2026-09-26".to_string(), 5)].into(), ..Default::default() }, "A@example.com", None, 4.0);
        assert_eq!(cache.history_daily()["2026-09-26"], 5);
        let peer_usage = CodexTokenUsage { daily: [("2026-09-26".to_string(), 7)].into(), ..Default::default() };
        cache.merge_peer_usage(&peer_usage, "a@example.com", None, 5.0);
        cache.merge_peer_usage(&peer_usage, "a@example.com", None, 5.0);
        assert_eq!(cache.history_daily()["2026-09-26"], 7, "account-wide peer history is deduplicated");
    }

    #[test]
    fn a_reset_for_everyone_refills_saved_logins_read_before_it() {
        use crate::model::Provider;
        use crate::universal_reset::UniversalReset;
        let entry = |id: &str, used: f64, minutes: i64, resets: f64| Entry { id: id.into(), bucket_id: "codex".into(), bucket_name: "Codex".into(), window: Window::new(Some(used), Some(minutes), Some(resets), None) };
        let report = |email: &str| UsageReport { entries: vec![entry("codex/primary", 100.0, 300, 5_000.0), entry("codex/secondary", 100.0, 10_080, 600_000.0)], account: Some(email.into()), ..Default::default() };
        let mut cache = AccountCache::default();
        cache.record(&report("before@example.com"), 1_000.0, None);
        cache.record(&report("after@example.com"), 3_000.0, None);
        let reset = UniversalReset { id: "r1".into(), provider: Provider::Codex, date: 2_000.0, note: String::new(), url: None };
        assert!(cache.apply_announced_reset(Some(reset.clone()), 2_500.0));
        let before = cache.accounts.iter().find(|a| a.email == "before@example.com").unwrap();
        assert_eq!(before.entries, report("before@example.com").entries, "provider percentages and deadlines are unchanged");
        assert_eq!(before.announced_reset_at, Some(2_000.0));
        assert!(before.windows(2_500.0).iter().all(|w| w.refilled && w.used.is_none()), "refilled, usage unknown until read");
        assert_eq!(before.updated_at, 1_000.0, "the reading keeps its own time");
        let after = cache.accounts.iter().find(|a| a.email == "after@example.com").unwrap();
        assert_eq!(after.entries[0].window.resets_at, Some(5_000.0), "a reading after the announcement already reflects it");
        assert!(!cache.apply_announced_reset(Some(reset.clone()), 2_500.0), "applying it again changes nothing");
        // A reading recorded later that predates the announcement (a delayed or peer read) rolls too.
        cache.record(&report("late@example.com"), 1_500.0, None);
        assert_eq!(cache.accounts[0].entries[1].window.resets_at, Some(600_000.0));
        assert_eq!(cache.accounts[0].announced_reset_at, Some(2_000.0));
        let mut restored: AccountCache = serde_json::from_slice(&serde_json::to_vec(&cache).unwrap()).unwrap();
        assert!(restored.accounts.iter().find(|a| a.email == "before@example.com").unwrap().remaining(2_500.0).is_none(),
            "reload retains invalidation even before the saved feed is applied");
        restored.record(&report("before@example.com"), 1_900.0, Some("peer"));
        assert_eq!(restored.accounts[0].announced_reset_at, Some(2_000.0), "a newer pre-reset peer cannot restore capacity");
        restored.record(&report("before@example.com"), 2_100.0, None);
        assert_eq!(restored.accounts[0].announced_reset_at, None, "a post-reset observation clears invalidation");
        assert_eq!(restored.accounts[0].remaining(2_500.0), Some(0.0));
        // An announcement dated in the future rolls nothing yet.
        let mut fresh = AccountCache::default();
        fresh.record(&report("x@example.com"), 1_000.0, None);
        assert!(!fresh.apply_announced_reset(Some(UniversalReset { date: 9_000.0, ..reset }), 2_500.0));
        assert!(!fresh.apply_announced_reset(None, 2_500.0));
    }

    #[test]
    fn conflict_cutoff_orders_peer_replays_and_requires_api_after_discovery() {
        let api = UsageReport { account: Some("ordered@example.com".into()), entries: vec![Entry {
            id: "claude/weekly_all".into(), bucket_id: "claude".into(), bucket_name: "Claude".into(),
            window: Window::new(Some(75.0), Some(10_080), Some(10_000.0), None) }], ..Default::default() };
        let peer = UsageReport { observed_at: Some(100.0), quota_unconfirmed: true,
            quota_unconfirmed_at: Some(150.0), source_unavailable: true, ..api.clone() };
        let mut cache = AccountCache::default();
        cache.record(&peer, 150.0, Some("peer"));
        assert_eq!(cache.accounts[0].quota_unconfirmed_at, Some(150.0));
        cache.record(&api, 140.0, None);
        assert!(cache.accounts[0].quota_unconfirmed, "an API sample newer than raw but before discovery cannot resolve it");
        cache.record(&api, 200.0, None);
        assert!(!cache.accounts[0].quota_unconfirmed);
        cache.record(&peer, 300.0, Some("peer"));
        assert!(!cache.accounts[0].quota_unconfirmed, "old cutoff cannot invalidate a newer confirmed API");
        assert_eq!(cache.accounts[0].updated_at, 200.0);
        assert_eq!(cache.accounts[0].remaining(300.0), Some(25.0));
        let newer_conflict = UsageReport { quota_unconfirmed_at: Some(250.0), ..peer.clone() };
        cache.record(&newer_conflict, 300.0, Some("peer"));
        assert!(cache.accounts[0].quota_unconfirmed);
        assert_eq!(cache.accounts[0].quota_unconfirmed_at, Some(250.0));
        assert_eq!(cache.accounts[0].updated_at, 200.0);
        assert_eq!(cache.accounts[0].remaining(300.0), None);
        cache.record(&api, 251.0, None);
        let legacy_peer = UsageReport { quota_unconfirmed_at: None, ..peer };
        cache.record(&legacy_peer, 300.0, Some("peer"));
        assert!(!cache.accounts[0].quota_unconfirmed, "unversioned peer conflict cannot poison a newer valid cache");
        assert_eq!(cache.accounts[0].quota_unconfirmed_at, None);
    }

    #[test]
    fn newer_desktop_sample_retains_original_api_and_advances_local_conflict_discovery() {
        let api = UsageReport { account: Some("continued@example.com".into()), entries: vec![Entry {
            id: "claude/weekly_all".into(), bucket_id: "claude".into(), bucket_name: "Claude".into(),
            window: Window::new(Some(75.0), Some(10_080), Some(10_000.0), None) }], ..Default::default() };
        let mut cache = AccountCache::default();
        cache.record(&UsageReport { observed_at: Some(200.0), quota_unconfirmed: true,
            quota_unconfirmed_at: Some(250.0), ..api.clone() }, 250.0, None);
        let mut desktop = api.clone(); desktop.observed_at = Some(300.0);
        desktop.quota_source = Some("claude_desktop".into());
        desktop.entries[0].window = Window::new(Some(5.0), Some(10_080), None, None);
        cache.record(&desktop, 350.0, None);
        assert_eq!(cache.accounts[0].updated_at, 200.0);
        assert_eq!(cache.accounts[0].entries, api.entries, "a later Desktop fallback cannot discard retained API evidence");
        assert_eq!(cache.accounts[0].quota_unconfirmed_at, Some(350.0));
        assert_eq!(cache.accounts[0].remaining(360.0), None);
        cache.record(&UsageReport { observed_at: Some(320.0), ..api.clone() }, 360.0, None);
        assert!(cache.accounts[0].quota_unconfirmed, "API320 predates the new conflict discovered350");
        assert_eq!(cache.accounts[0].quota_unconfirmed_at, Some(350.0));
        cache.record(&UsageReport { observed_at: Some(351.0), ..api }, 361.0, None);
        assert!(!cache.accounts[0].quota_unconfirmed);
        assert_eq!(cache.accounts[0].quota_unconfirmed_at, None);
    }

    #[test]
    fn legacy_native_conflict_without_cutoff_stays_unknown_until_new_api_observation() {
        let api = UsageReport { account: Some("legacy@example.com".into()), entries: vec![Entry {
            id: "claude/weekly_all".into(), bucket_id: "claude".into(), bucket_name: "Claude".into(),
            window: Window::new(Some(75.0), Some(10_080), Some(10_000.0), None) }], ..Default::default() };
        let mut cache = AccountCache::default();
        cache.record(&UsageReport { quota_unconfirmed: true, ..api.clone() }, 100.0, None);
        let bytes = serde_json::to_vec(&cache).unwrap();
        let mut cache: AccountCache = serde_json::from_slice(&bytes).unwrap();
        assert!(cache.accounts[0].quota_unconfirmed);
        assert_eq!(cache.accounts[0].quota_unconfirmed_at, None, "the missing discovery time is never invented");
        cache.record(&api, 100.0, None);
        assert!(cache.accounts[0].quota_unconfirmed);
        cache.record(&api, 101.0, None);
        assert!(!cache.accounts[0].quota_unconfirmed);
    }

    #[test]
    fn older_desktop_reset_invalidates_but_does_not_replace_newer_cached_api() {
        let mut cache = AccountCache::default();
        let api = UsageReport { account: Some("conflict@example.com".into()), entries: vec![Entry {
            id: "claude/weekly_all".into(), bucket_id: "claude".into(), bucket_name: "Claude".into(),
            window: Window::new(Some(90.0), Some(10_080), Some(20_000.0), None) }], ..Default::default() };
        cache.record(&api, 9_990.0, None);
        let mut desktop = api.clone();
        desktop.observed_at = Some(6_400.0);
        desktop.quota_source = Some("claude_desktop".into());
        desktop.entries[0].window = Window::new(Some(5.0), Some(10_080), None, None);
        cache.record(&desktop, 10_000.0, None);
        cache.record(&desktop, 10_100.0, None);
        assert_eq!(cache.accounts[0].entries, api.entries);
        assert_eq!(cache.accounts[0].updated_at, 9_990.0);
        assert!(cache.accounts[0].quota_unconfirmed && cache.accounts[0].source_unavailable);
        assert_eq!(cache.accounts[0].quota_unconfirmed_at, Some(10_100.0), "the discovery clock is the record receipt, not Desktop's old sample");
        assert_eq!(cache.accounts[0].remaining(10_100.0), None);
        let mut restored: AccountCache = serde_json::from_slice(&serde_json::to_vec(&cache).unwrap()).unwrap();
        assert_eq!(restored.accounts[0].remaining(10_100.0), None);
        restored.record(&api, 9_990.0, None);
        assert!(restored.accounts[0].quota_unconfirmed, "replaying the old API clock does not resolve the conflict");
        restored.record(&api, 10_101.0, None);
        assert!(!restored.accounts[0].quota_unconfirmed);
        assert_eq!(restored.accounts[0].remaining(10_102.0), Some(10.0));
        let mut recovered = api.clone(); recovered.entries[0].window.used = Some(0.0);
        restored.record(&recovered, 10_103.0, None);
        restored.record(&desktop, 10_104.0, None);
        assert!(!restored.accounts[0].quota_unconfirmed, "an older Desktop value above a recovered API value is no conflict");
    }

    #[test]
    fn older_peer_announcement_invalidates_newer_pre_reset_read_without_replacing_it() {
        let mut cache = AccountCache::default();
        let report = UsageReport { account: Some("same@example.com".into()), entries: vec![Entry {
            id: "claude/weekly_all".into(), bucket_id: "claude".into(), bucket_name: "Claude".into(),
            window: Window::new(Some(75.0), Some(10_080), Some(10_000.0), None) }], ..Default::default() };
        cache.record(&report, 1_500.0, None);
        let peer = UsageReport { observed_at: Some(1_000.0), announced_reset_at: Some(2_000.0), ..report.clone() };
        cache.record(&peer, 3_000.0, Some("peer"));
        assert_eq!(cache.accounts[0].updated_at, 1_500.0);
        assert_eq!(cache.accounts[0].entries, report.entries);
        assert!(cache.accounts[0].remaining(2_500.0).is_none());
    }

    #[test]
    fn desktop_observation_time_survives_recording_repolling_and_peer_roundtrip() {
        let report = UsageReport { account: Some("sample@example.com".into()), account_uuid: Some("sample-uuid".into()),
            observed_at: Some(1_000.125), quota_source: Some("claude_desktop".into()),
            entries: vec![Entry { id: "claude/weekly_all".into(), bucket_id: "claude".into(), bucket_name: "Claude".into(),
                window: Window::new(Some(5.0), Some(10_080), None, None) }], ..Default::default() };
        let mut cache = AccountCache::default();
        cache.record(&report, 2_000.0, Some("Desktop peer"));
        cache.record(&report, 3_000.0, Some("Desktop peer"));
        assert_eq!(cache.accounts[0].updated_at, 1_000.125);
        let restored: AccountCache = serde_json::from_slice(&serde_json::to_vec(&cache).unwrap()).unwrap();
        let peer = restored.peer_reading("sample-uuid").unwrap();
        assert_eq!(peer.observed_at, Some(1_000.125));
        assert_eq!(peer.quota_source.as_deref(), Some("claude_desktop"));
        let mut recovered = report.clone();
        recovered.observed_at = Some(3_001.0);
        recovered.quota_source = None;
        recovered.entries[0].window.resets_at = Some(10_000.0);
        cache.record(&recovered, 4_000.0, None);
        assert_eq!(cache.accounts[0].updated_at, 3_001.0);
        assert_eq!(cache.accounts[0].quota_source, None);
    }

    #[test]
    fn cached_credits_roundtrip_tolerate_old_and_malformed_metadata() {
        let mut cache = AccountCache::default();
        let report = UsageReport { account: Some("credits@example.com".into()),
            entries: vec![Entry { id: "codex/primary".into(), bucket_id: "codex".into(), bucket_name: "Codex".into(),
                window: Window::new(Some(25.0), Some(300), None, None) }],
            codex_credits: Some(crate::model::CodexCredits { has_credits: true, unlimited: false, balance: Some("125.5".into()), stale: false }),
            ..Default::default() };
        cache.record(&report, 2.0, None);
        let mut value = serde_json::to_value(&cache.accounts[0]).unwrap();
        assert_eq!(value["codex_credits"]["hasCredits"], true);
        assert_eq!(serde_json::from_value::<CachedAccount>(value.clone()).unwrap(), cache.accounts[0]);
        value.as_object_mut().unwrap().remove("codex_credits");
        assert!(serde_json::from_value::<CachedAccount>(value.clone()).unwrap().codex_credits.is_none());
        value["codex_credits"] = serde_json::json!({"hasCredits": true, "unlimited": false, "balance": 125.5});
        let malformed = serde_json::from_value::<CachedAccount>(value).unwrap();
        assert!(malformed.codex_credits.is_none());
        assert_eq!(malformed.entries, report.entries);
        cache.record(&UsageReport { codex_credits: None, ..report }, 3.0, None);
        assert!(cache.accounts[0].codex_credits.is_none(), "a fresh unknown reading must clear the old balance");
    }

    #[test]
    fn credit_only_account_is_retained_and_fresh_read_clears_stale_metadata() {
        let mut cache = AccountCache::default();
        let mut report = UsageReport { account:Some("user@example.com".into()),
            codex_credits:crate::model::CodexCredits::from_json(&serde_json::json!({"hasCredits":true,"unlimited":false,"balance":"125.5","stale":true})),
            ..Default::default() };
        cache.record(&report, 1.0, None);
        assert_eq!(cache.accounts.len(), 1);
        assert!(cache.accounts[0].entries.is_empty());
        assert!(cache.accounts[0].codex_credits.as_ref().unwrap().stale);
        report.codex_credits = crate::model::CodexCredits::from_json(&serde_json::json!({"hasCredits":true,"unlimited":false,"balance":"125.5"}));
        cache.record(&report, 2.0, None);
        assert!(!cache.accounts[0].codex_credits.as_ref().unwrap().stale);
        assert_eq!(cache.accounts[0].updated_at, 2.0);
    }

    #[test]
    fn account_cache_retains_every_login() {
        let mut cache = AccountCache::default();
        for index in 0..20 {
            let report = UsageReport { account: Some(format!("account-{index}@example.com")),
                entries: vec![Entry { id: "codex/primary".into(), bucket_id: "codex".into(), bucket_name: "Codex".into(),
                    window: Window::new(Some(25.0), Some(300), Some(20_000.0), None) }], ..Default::default() };
            cache.record(&report, index as f64, None);
        }
        assert_eq!(cache.accounts.len(), 20);
    }

    #[test]
    fn a_new_reading_without_plan_keeps_the_last_identified_tier() {
        let entry = Entry { id: "codex/primary".into(), bucket_id: "codex".into(), bucket_name: "Codex".into(),
            window: Window::new(Some(25.0), Some(300), Some(20_000.0), None) };
        let mut cache = AccountCache::default();
        cache.record(&UsageReport { account: Some("a@example.com".into()), plan: Some("Pro".into()),
            entries: vec![entry.clone()], ..Default::default() }, 1.0, None);
        cache.record(&UsageReport { account: Some("a@example.com".into()), entries: vec![entry],
            ..Default::default() }, 2.0, None);
        assert_eq!(cache.accounts[0].plan.as_deref(), Some("Pro"));
    }

    #[test]
    fn same_email_claude_organizations_keep_separate_quota_readings() {
        let entry = |used: f64| Entry { id: "claude/session".into(), bucket_id: "claude".into(), bucket_name: "Claude".into(),
            window: Window::new(Some(used), Some(300), Some(20_000.0), None) };
        let report = |kind: Option<&str>, workspace: Option<&str>, used: f64| UsageReport {
            account: Some(" User@Example.com ".into()), account_type: kind.map(str::to_string),
            workspace: workspace.map(str::to_string), entries: vec![entry(used)], ..Default::default()
        };
        let mut cache = AccountCache::default();
        cache.record(&report(Some(" Claude_Pro "), None, 10.0), 1.0, None);
        cache.record(&report(Some("claude_for_teams"), Some(" Studio "), 20.0), 2.0, None);
        cache.record(&report(Some("claude_for_teams"), Some("Other"), 30.0), 3.0, None);
        cache.record(&report(None, None, 40.0), 4.0, None);
        assert_eq!(cache.accounts.len(), 4, "missing metadata cannot overwrite an identified seat");
        cache.record(&report(Some("CLAUDE_FOR_TEAMS"), Some("studio"), 50.0), 5.0, None);
        assert_eq!(cache.accounts.len(), 4, "case and padding normalize within the same seat");
        let studio = cache.accounts.iter().find(|a| a.workspace.as_deref() == Some("studio")).unwrap();
        assert_eq!(studio.entries[0].window.used, Some(50.0));
        assert_eq!(cache.accounts.iter().find(|a| a.account_type.is_none()).unwrap().entries[0].window.used, Some(40.0));
        cache.record(&report(Some("claude_for_teams"), Some("STUDIO"), 99.0), 2.0, Some("peer"));
        assert_eq!(cache.accounts.iter().find(|a| a.workspace.as_deref() == Some("studio")).unwrap().device, None);
    }

    #[test]
    fn codex_personal_and_workspace_logins_on_one_email_stay_distinct() {
        let entry = |used: f64| Entry { id: "codex/primary".into(), bucket_id: "codex".into(), bucket_name: "Codex".into(),
            window: Window::new(Some(used), Some(300), Some(20_000.0), None) };
        let report = |plan: &str, used: f64| UsageReport { account: Some("Same@Example.com".into()), plan: Some(plan.into()),
            account_type: crate::model::codex_account_kind(Some(plan)).map(str::to_string), entries: vec![entry(used)], ..Default::default() };
        let mut cache = AccountCache::default().classify_codex_plans();
        cache.record(&report("Plus", 10.0), 1.0, None);
        cache.record(&report("Team", 60.0), 2.0, None);
        assert_eq!(cache.accounts.len(), 2, "a newer workspace reading never replaces the personal login");
        cache.record(&report("Pro", 15.0), 3.0, None);
        assert_eq!(cache.accounts.len(), 2, "a personal plan change stays on the personal login");
        let personal = cache.accounts.iter().find(|a| a.account_type.as_deref() == Some("personal")).unwrap();
        assert_eq!((personal.plan.as_deref(), personal.entries[0].window.used), (Some("Pro"), Some(15.0)));
        let workspace = cache.accounts.iter().find(|a| a.account_type.as_deref() == Some("workspace")).unwrap();
        assert_eq!(workspace.entries[0].window.used, Some(60.0));
        assert_eq!(cache.others(Some(&personal.id()), 1.0).len(), 1, "the other login on the same email stays listed");
        let day = |tokens: i64| CodexTokenUsage { daily: [("2026-09-26".into(), tokens)].into(), ..Default::default() };
        cache.record_token_usage(day(5), "same@example.com", Some("personal"), 4.0);
        cache.record_token_usage(day(9), "same@example.com", Some("workspace"), 4.0);
        assert_eq!(cache.accounts.len(), 2);
        assert_eq!(cache.history_daily()["2026-09-26"], 14, "each login keeps its own account-wide history");
        cache.merge_peer_usage(&day(9), "same@example.com", Some("workspace"), 5.0);
        assert_eq!(cache.history_daily()["2026-09-26"], 14, "a peer copy of one login's history is not added twice");
    }

    #[test]
    fn saved_email_only_codex_entries_join_their_plan_class() {
        let entry = Entry { id: "codex/primary".into(), bucket_id: "codex".into(), bucket_name: "Codex".into(),
            window: Window::new(Some(20.0), Some(300), Some(20_000.0), None) };
        let saved = |email: &str, plan: Option<&str>, at: f64, tokens: Option<i64>| CachedAccount {
            email: email.into(), plan: plan.map(str::to_string), account_type: None, workspace: None,
            entries: vec![entry.clone()], available_reset_count: None, codex_credits: None, updated_at: at,
            token_usage: tokens.map(|t| CodexTokenUsage { daily: [("2026-09-26".into(), t)].into(), ..Default::default() }),
            device: None, account_uuid: None, organization_uuid: None, source_unavailable: false, quota_source: None, quota_unconfirmed: false, quota_unconfirmed_at: None, announced_reset_at: None };
        let cache = AccountCache::from_accounts(vec![
            saved("team@example.com", Some("Business"), 1.0, Some(3)),
            saved("free@example.com", Some("Free"), 1.0, None),
            saved("odd@example.com", Some("Trial"), 1.0, None),
        ]).classify_codex_plans();
        let kind = |email: &str| cache.accounts.iter().find(|a| a.email == email).unwrap().account_type.clone();
        assert_eq!(kind("team@example.com").as_deref(), Some("workspace"));
        assert_eq!(kind("free@example.com").as_deref(), Some("personal"));
        assert_eq!(kind("odd@example.com"), None, "an unrecognized plan keeps the email-only identity");
        assert_eq!(cache.history_daily()["2026-09-26"], 3, "token history moves with its entry");

        // History read before any plan is taken over by the first classified reading, not counted beside it.
        let mut cache = AccountCache::default().classify_codex_plans();
        cache.record_token_usage(CodexTokenUsage { daily: [("2026-09-26".into(), 7)].into(), ..Default::default() }, "USER@example.com", None, 1.0);
        cache.record(&UsageReport { account: Some("user@example.com".into()), plan: Some("Plus".into()),
            account_type: Some("personal".into()), entries: vec![entry.clone()], ..Default::default() }, 2.0, None);
        assert_eq!(cache.accounts.len(), 1);
        assert_eq!(cache.accounts[0].account_type.as_deref(), Some("personal"));
        assert_eq!(cache.history_daily()["2026-09-26"], 7);
        cache.record_token_usage(CodexTokenUsage { daily: [("2026-09-26".into(), 8)].into(), ..Default::default() }, "user@example.com", Some("personal"), 3.0);
        assert_eq!((cache.accounts.len(), cache.history_daily()["2026-09-26"]), (1, 8));

        // Claude's cache never infers a class: an email-only entry stays separate.
        let mut claude = AccountCache::default();
        claude.record_token_usage(CodexTokenUsage::default(), "user@example.com", None, 1.0);
        claude.record(&UsageReport { account: Some("user@example.com".into()), account_type: Some("claude_pro".into()),
            entries: vec![entry], ..Default::default() }, 2.0, None);
        assert_eq!(claude.accounts.len(), 2);
    }

    #[test]
    fn codex_email_only_history_keeps_its_original_identity() {
        let entry = Entry { id: "codex/primary".into(), bucket_id: "codex".into(), bucket_name: "Codex".into(),
            window: Window::new(Some(20.0), Some(300), Some(20_000.0), None) };
        let mut cache = AccountCache::default();
        cache.record_token_usage(CodexTokenUsage { daily: [("2026-09-26".into(), 7)].into(), ..Default::default() }, "USER@example.com", None, 1.0);
        cache.record(&UsageReport { account: Some("user@example.com".into()), entries: vec![entry], ..Default::default() }, 2.0, None);
        assert_eq!(cache.accounts.len(), 1);
        assert_eq!(cache.accounts[0].id(), "user@example.com");
        assert_eq!(cache.history_daily()["2026-09-26"], 7);
    }
}

#[cfg(test)]
mod recording_day_tests {
    use super::*;
    use crate::util::DayKeyer;
    fn stamp(text: &str) -> f64 { crate::util::parse_timestamp_str(text).unwrap() }
    fn keyer(zone: &str) -> DayKeyer { DayKeyer::with_zone(Some(jiff::tz::TimeZone::get(zone).unwrap())) }
    fn counts() -> Counts { Counts { input:7,output:3,cache_read:2,cache_write:1,requests:2,cents:0.25 } }
    #[test]
    fn actual_civil_bounds_survive_json_restart_and_zone_changes() {
        for (zone,time,label,hours) in [
            ("America/New_York","2026-03-08T16:00:00Z","2026-03-08",23),
            ("America/New_York","2025-11-02T16:00:00Z","2025-11-02",25),
            ("America/Sao_Paulo","2018-11-04T15:00:00Z","2018-11-04",23),
            ("Pacific/Apia","2011-12-30T12:00:00Z","2011-12-31",24),
            ("Asia/Kathmandu","2026-10-12T12:00:00Z","2026-10-12",24),
        ] {
            let mut ledger=Ledger::default();
            ledger.record(&mut keyer(zone),stamp(time),"synthetic",&counts(),Some("Synthetic"),0.0,0.0);
            let bucket=ledger.day_buckets.values().next().unwrap();
            assert_eq!(bucket.label,label); assert_eq!(bucket.end-bucket.start,hours as f64*3600.0);
            assert!(bucket.valid()); assert!(ledger.valid_day_evidence()); assert!(ledger.unresolved().days.is_empty());
            let decoded:Ledger=serde_json::from_slice(&serde_json::to_vec(&ledger).unwrap()).unwrap();
            assert_eq!(decoded,ledger);
        }
        let time=stamp("2026-10-12T12:00:00Z"); let mut mixed=Ledger::default();
        mixed.record(&mut keyer("UTC"),time,"synthetic",&counts(),None,0.0,0.0);
        mixed.record(&mut keyer("America/New_York"),time,"synthetic",&counts(),None,0.0,0.0);
        assert_eq!(mixed.day_buckets.len(),2); assert_eq!(mixed.daily_totals().values().sum::<i64>(),26);
    }
    #[test]
    fn legacy_binary_layout_is_exact_and_provenance_never_inferred() {
        #[derive(Serialize)] struct Frozen { days:BTreeMap<String,BTreeMap<String,Counts>>,hours:BTreeMap<String,i64>,fine:BTreeMap<String,BTreeMap<String,i64>>,projects:BTreeMap<String,BTreeMap<String,i64>> }
        let mut ledger=Ledger::default(); ledger.record(&mut keyer("UTC"),stamp("2026-10-12T12:00:00Z"),"synthetic",&counts(),Some("Synthetic"),0.0,0.0);
        ledger.days.insert("unparseable".into(),BTreeMap::from([("zero".into(),Counts::default())]));
        let reference=Frozen{days:ledger.days.clone(),hours:ledger.hours.clone(),fine:ledger.fine.clone(),projects:ledger.projects.clone()};
        let bytes=bincode::serialize(&ledger).unwrap(); assert_eq!(bytes,bincode::serialize(&reference).unwrap());
        let decoded:Ledger=bincode::deserialize(&bytes).unwrap(); assert!(decoded.day_buckets.is_empty());
        assert_eq!(decoded.days,ledger.days); assert_eq!(decoded.projects,ledger.projects);
        assert_eq!(decoded.unresolved().days,ledger.days); assert!(decoded.legacy_day_labels.contains("unparseable"));
        let mut json=serde_json::to_value(&ledger).unwrap(); json.as_object_mut().unwrap().remove("dayBuckets");
        assert!(serde_json::from_value::<Ledger>(json).is_err(),"new canonical metadata cannot masquerade as empty");
    }
    #[test]
    fn absolute_replacement_retains_straddlers_and_old_zeros_separately() {
        let mut old=Ledger::default(); let t=stamp("2026-10-12T12:00:00Z");
        old.record(&mut keyer("UTC"),t,"synthetic",&counts(),Some("Synthetic"),0.0,0.0);
        old.days.insert("old-label".into(),BTreeMap::from([("zero".into(),Counts::default())]));
        old.projects.insert("old-label".into(),BTreeMap::from([("Synthetic".into(),0)]));
        let buckets=old.day_buckets.clone(); let mut fetched=Ledger::default();
        fetched.record(&mut keyer("America/New_York"),t,"synthetic",&counts(),None,0.0,0.0);
        old.replace_interval(t-3600.0,t+3600.0,&fetched);
        assert_eq!(old.overlapping_day_buckets,buckets); assert_eq!(old.day_buckets,fetched.day_buckets);
        assert_eq!(old.overlapping_legacy_days["old-label"]["zero"],Counts::default());
        assert_eq!(old.overlapping_legacy_projects["old-label"]["Synthetic"],0);
        assert_eq!(old.daily_totals().values().sum::<i64>(),13);
        assert!(old.valid_day_evidence());
    }
}
