//! Local-only workload estimates. Never insert estimates into quota, history, peer, or routing data.

pub mod antigravity;
pub mod cursor;
pub mod receiver;
pub mod setup;
pub mod telemetry;

use crate::model::{Entry, Provider, UsageReport};
use serde::{Deserialize, Serialize};
use std::{
    collections::{BTreeMap, BTreeSet},
    io,
    path::Path,
};

pub const MAX_GAP: f64 = 600.0;
pub const SOURCE_AGE: f64 = 90.0;
const LIFETIME: f64 = 7.0 * 86_400.0;
const MAX_FILE: usize = 4 * 1024 * 1024;
const MAX_LIMITS: usize = 128;
const MAX_SCOPES: usize = 32;
const MAX_INTERVALS: usize = 30;
const MAX_COUNT: u64 = 9_007_199_254_740_991;

fn count(value: &serde_json::Value) -> Option<u64> {
    let n = match value {
        serde_json::Value::String(s)
            if !s.is_empty() && s.len() <= 16 && s.bytes().all(|b| b.is_ascii_digit()) =>
        {
            s.parse().ok()?
        }
        serde_json::Value::Number(n) => n.as_u64().or_else(|| {
            let f = n.as_f64()?;
            (f >= 0.0 && f <= MAX_COUNT as f64 && f.fract() == 0.0).then_some(f as u64)
        })?,
        _ => return None,
    };
    (n <= MAX_COUNT).then_some(n)
}

fn text(value: &str, max: usize) -> Option<&str> {
    (!value.is_empty()
        && value.len() <= max
        && value.trim() == value
        && !value.chars().any(char::is_control))
    .then_some(value)
}

fn hash(fields: &[&str]) -> Option<String> {
    use std::fmt::Write;
    let mut canonical = String::new();
    for field in fields {
        write!(canonical, "{}:{field}", field.len()).ok()?;
    }
    let digest = crate::claude_cooldown::sha256(canonical.as_bytes())?;
    let mut result = String::with_capacity(64);
    for byte in digest {
        write!(result, "{byte:02x}").ok()?;
    }
    Some(result)
}

fn hash_like(s: &str) -> bool {
    s.len() == 64
        && s.bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

fn age(at: f64, now: f64, max: f64) -> bool {
    at.is_finite() && now.is_finite() && at > 0.0 && (0.0..=max).contains(&(now - at))
}

fn history_expired(at: f64, now: f64) -> bool {
    // Valid stored timestamps can lie ahead of a clock that moved backward.
    now.is_finite() && now - at > LIFETIME
}

fn local(report: &UsageReport) -> bool {
    report.source_device.is_none()
        && report.quota_source.is_none()
        && !report.source_unavailable
        && !report.quota_unconfirmed
        && report.announced_reset_at.is_none()
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Scope {
    All,
    Model(String),
    Family(String),
    Unsupported(&'static str),
}

impl Scope {
    fn fingerprint(&self) -> Option<String> {
        match self {
            Self::All => hash(&["all"]),
            Self::Model(id) => hash(&["model", text(id, 512)?]),
            Self::Family(id) => hash(&["family", text(id, 512)?]),
            Self::Unsupported(_) => None,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Basis {
    InputOutputTokens,
    UncachedInputOutputTokens,
}

impl Basis {
    pub fn label(self) -> &'static str {
        match self {
            Self::InputOutputTokens => "Input and output tokens",
            Self::UncachedInputOutputTokens => "Uncached input and output tokens",
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct Counter {
    pub total: u64,
    pub observed_at: f64,
    pub generation: uuid::Uuid,
    pub basis: Basis,
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct Reading {
    pub scopes: BTreeMap<String, Scope>,
    pub counters: BTreeMap<String, Counter>,
    pub unavailable: BTreeMap<String, &'static str>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Binding {
    provider: Provider,
    key: String,
}

impl Binding {
    /// The caller obtains native IDs only at the verified local read boundary.
    /// A last known report may reconstruct this key for its historical full estimate.
    pub fn for_report(
        provider: Provider,
        report: &UsageReport,
        native_account_id: Option<&str>,
        antigravity_mapping: Option<&str>,
    ) -> Option<Self> {
        if report.source_device.is_some() || report.quota_source.is_some() {
            return None;
        }
        let plan = text(report.plan.as_deref()?, 512)?;
        let (identity, organization, mapping) = match provider {
            Provider::Cursor | Provider::Antigravity => {
                let id = report.quota_identity.as_ref()?;
                if id.provider() != provider || !id.valid() {
                    return None;
                }
                let mapping = if provider == Provider::Antigravity {
                    antigravity_mapping.filter(|id| hash_like(id))?
                } else {
                    ""
                };
                (id.key(), "", mapping)
            }
            Provider::Claude => (
                text(report.account_uuid.as_deref()?, 256)?.to_ascii_lowercase(),
                text(report.organization_uuid.as_deref()?, 256)?,
                "",
            ),
            Provider::Codex => (text(native_account_id?, 256)?.into(), "", ""),
        };
        Some(Self {
            provider,
            key: hash(&[
                provider.id(),
                &identity,
                plan,
                report.account_type.as_deref().unwrap_or(""),
                report.workspace.as_deref().unwrap_or(""),
                &organization.to_ascii_lowercase(),
                mapping,
            ])?,
        })
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum EstimateState {
    Unavailable,
    Learning,
    Estimated,
    Paused,
}

#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct Estimate {
    pub id: String,
    pub label: String,
    pub state: EstimateState,
    pub unit: &'static str,
    pub basis: Basis,
    pub full_allowance: Option<f64>,
    pub remaining_allowance: Option<f64>,
    pub observations: usize,
    pub observed_quota_points: f64,
    pub reason: String,
    pub learned_at: Option<f64>,
    pub source_updated_at: Option<f64>,
}

#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct CombinedEstimate {
    pub remaining_percent: Option<f64>,
    pub context: String,
    pub model_count: usize,
    pub calibrated_count: usize,
}

pub fn combined_antigravity(estimates: &[Estimate]) -> CombinedEstimate {
    let model_count = estimates.len();
    let calibrated_count = estimates
        .iter()
        .filter(|row| row.full_allowance.is_some())
        .count();
    let exact = estimates.iter().map(|row| &row.id).collect::<BTreeSet<_>>();
    let mut result = CombinedEstimate {
        remaining_percent: None,
        model_count,
        calibrated_count,
        context: format!(
            "Not calibrated · {calibrated_count} of {model_count} model allowances calibrated"
        ),
    };
    if model_count == 0 {
        result.context = "Model allowances unavailable".into();
    } else if exact.len() != model_count
        || estimates
            .iter()
            .any(|row| !row.id.starts_with("antigravity/model-v2/"))
    {
        result.context = "Exact model allowances are ambiguous".into();
    } else if calibrated_count == model_count {
        if estimates.iter().all(|row| {
            row.state == EstimateState::Estimated
                && row.remaining_allowance.is_some()
                && row.basis == Basis::InputOutputTokens
        }) {
            let full: f64 = estimates.iter().filter_map(|row| row.full_allowance).sum();
            let remaining: f64 = estimates
                .iter()
                .filter_map(|row| row.remaining_allowance)
                .sum();
            result.remaining_percent = Some((remaining / full * 100.0).clamp(0.0, 100.0));
            result.context =
                "Weighted by estimated full token allowances · quotas are separate".into();
        } else {
            result.context =
                "Current model usage or coverage unavailable · refresh required".into();
        }
    }
    result
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Interval {
    at: f64,
    amount: u64,
    points: f64,
}

impl Interval {
    fn valid(&self) -> bool {
        self.at.is_finite()
            && self.at > 0.0
            && (1..=MAX_COUNT).contains(&self.amount)
            && (1.0 - 1e-8..=100.0).contains(&self.points)
    }
}

#[derive(Clone, Debug)]
struct Baseline {
    counter: Counter,
    used: f64,
    reset: f64,
    at: f64,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Limit {
    scope: String,
    basis: Basis,
    intervals: Vec<Interval>,
    #[serde(default)]
    last_window: Option<LastWindow>,
    #[serde(skip)]
    current: Option<Current>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct LastWindow {
    used: f64,
    reset: f64,
}

#[derive(Clone, Debug)]
struct Current {
    used: f64,
    reset: f64,
    quota_at: f64,
    last: Counter,
    baseline: Baseline,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Account {
    provider: Provider,
    read_at: f64,
    limits: BTreeMap<String, Limit>,
    #[serde(skip)]
    quota_at: Option<f64>,
    #[serde(skip)]
    entries: Option<BTreeSet<String>>,
}

#[derive(Clone, Debug, Default)]
pub struct Learner {
    accounts: BTreeMap<String, Account>,
    active: BTreeMap<Provider, String>,
    issues: BTreeMap<(Provider, String), &'static str>,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Stored {
    version: u8,
    accounts: BTreeMap<String, Account>,
}

impl Learner {
    pub fn load(path: &Path, now: f64) -> io::Result<Self> {
        let mut input = Vec::new();
        use io::Read;
        match std::fs::File::open(path) {
            Ok(file) => file.take((MAX_FILE + 1) as u64).read_to_end(&mut input)?,
            Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(Self::default()),
            Err(error) => return Err(error),
        };
        let invalid = || io::Error::new(io::ErrorKind::InvalidData, "Invalid calibration metadata");
        if input.len() > MAX_FILE {
            return Err(invalid());
        }
        let stored: Stored = serde_json::from_slice(&input).map_err(|_| invalid())?;
        if !stored.valid() {
            return Err(invalid());
        }
        let mut state = Self {
            accounts: stored.accounts,
            ..Self::default()
        };
        state.prune(now);
        Ok(state)
    }

    pub fn save(&self, path: &Path) -> io::Result<()> {
        let bytes = serde_json::to_vec(&Stored {
            version: 1,
            accounts: self.accounts.clone(),
        })?;
        if bytes.len() > MAX_FILE {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "Calibration metadata capacity reached",
            ));
        }
        crate::util::atomic_write(path, &bytes)
    }

    pub fn invalidate(&mut self, provider: Provider) {
        self.active.remove(&provider);
        self.issues.retain(|(p, _), _| *p != provider);
        for account in self
            .accounts
            .values_mut()
            .filter(|row| row.provider == provider)
        {
            account.clear();
        }
    }

    pub fn invalidate_pending(&mut self) {
        for provider in Provider::ALL {
            self.invalidate(provider);
        }
    }

    pub fn reset(&mut self, provider: Provider) {
        self.invalidate(provider);
        self.accounts
            .retain(|_, account| account.provider != provider);
    }

    pub fn observe(
        &mut self,
        provider: Provider,
        report: &UsageReport,
        binding: Option<&Binding>,
        reading: &Reading,
        now: f64,
    ) {
        let Some(binding) = binding.filter(|b| b.provider == provider) else {
            self.invalidate(provider);
            return;
        };
        let exact = report
            .entries
            .iter()
            .map(|e| &e.id)
            .collect::<BTreeSet<_>>();
        let Some(quota_at) = report.observed_at.filter(|t| age(*t, now, SOURCE_AGE)) else {
            self.invalidate(provider);
            return;
        };
        if !local(report)
            || exact.len() != report.entries.len()
            || exact.is_empty()
            || exact.len() > MAX_LIMITS
        {
            self.invalidate(provider);
            return;
        }
        if self
            .accounts
            .get(&binding.key)
            .is_some_and(|account| now < account.read_at)
        {
            // Earlier quota readings cannot overwrite the saved window or train a delta.
            self.invalidate(provider);
            return;
        }
        if self.active.get(&provider) != Some(&binding.key) {
            self.invalidate(provider);
            self.active.insert(provider, binding.key.clone());
        }
        self.issues.retain(|(p, _), _| *p != provider);
        self.prune(now);
        let account = self
            .accounts
            .entry(binding.key.clone())
            .or_insert_with(|| Account {
                provider,
                read_at: now,
                limits: BTreeMap::new(),
                quota_at: None,
                entries: None,
            });
        if account.quota_at.is_some_and(|last| last >= quota_at) {
            account.clear();
            return;
        }
        account.quota_at = Some(quota_at);
        account.read_at = now;
        // Entry-set changes invalidate pending deltas but do not invent zero usage.
        let keys: BTreeSet<_> = report.entries.iter().filter_map(signature).collect();
        if account.entries.as_ref().is_some_and(|last| last != &keys) {
            account.clear();
        }
        account.entries = Some(keys.clone());
        account.limits.retain(|key, _| keys.contains(key));
        for entry in &report.entries {
            let Some(key) = signature(entry) else {
                continue;
            };
            if let Err(reason) = account.observe(entry, &key, reading, quota_at, now) {
                if let Some(limit) = account.limits.get_mut(&key) {
                    limit.current = None;
                }
                self.issues.insert((provider, key), reason);
            }
        }
        self.prune(now);
    }

    pub fn estimates(
        &self,
        provider: Provider,
        report: &UsageReport,
        binding: Option<&Binding>,
        now: f64,
        paused: bool,
    ) -> Vec<Estimate> {
        let binding = binding.filter(|b| b.provider == provider && report.source_device.is_none());
        let account = binding.and_then(|b| self.accounts.get(&b.key));
        let clock_behind = account.is_some_and(|account| now < account.read_at);
        let account = account.filter(|account| account.read_at <= now);
        let active = binding.is_some_and(|b| self.active.get(&provider) == Some(&b.key));
        report
            .entries
            .iter()
            .take(MAX_LIMITS)
            .map(|entry| {
                let key = signature(entry);
                let limit = key.as_ref().and_then(|key| account?.limits.get(key));
                let issue = clock_behind
                    .then_some("Device time is earlier than saved calibration data")
                    .or_else(|| {
                        key.as_ref()
                            .and_then(|key| self.issues.get(&(provider, key.clone())).copied())
                    });
                estimate(
                    entry,
                    report,
                    limit,
                    issue,
                    binding.is_some(),
                    active,
                    now,
                    paused,
                )
            })
            .collect()
    }

    fn prune(&mut self, now: f64) {
        self.accounts
            .retain(|_, account| !history_expired(account.read_at, now));
        while self.accounts.len() > MAX_SCOPES {
            let Some(key) = self
                .accounts
                .iter()
                .min_by(|a, b| a.1.read_at.total_cmp(&b.1.read_at))
                .map(|(key, _)| key.clone())
            else {
                break;
            };
            self.accounts.remove(&key);
        }
        for account in self.accounts.values_mut() {
            for limit in account.limits.values_mut() {
                limit
                    .intervals
                    .retain(|interval| !history_expired(interval.at, now));
            }
        }
    }
}

impl Stored {
    fn valid(&self) -> bool {
        self.version == 1
            && self.accounts.len() <= MAX_SCOPES
            && self.accounts.iter().all(|(key, a)| {
                hash_like(key)
                    && a.read_at.is_finite()
                    && a.read_at > 0.0
                    && a.limits.len() <= MAX_LIMITS
                    && a.limits.iter().all(|(key, l)| {
                        hash_like(key)
                            && hash_like(&l.scope)
                            && l.last_window.as_ref().map_or(true, |w| {
                                (0.0..=100.0).contains(&w.used)
                                    && w.reset.is_finite()
                                    && w.reset > 0.0
                            })
                            && l.intervals.len() <= MAX_INTERVALS
                            && l.intervals.iter().all(|i| i.valid() && i.at <= a.read_at)
                    })
            })
    }
}

fn signature(entry: &Entry) -> Option<String> {
    hash(&[
        text(&entry.id, 1024)?,
        text(&entry.bucket_id, 1024)?,
        &entry
            .window
            .duration_min
            .map(|n| n.to_string())
            .unwrap_or_default(),
    ])
}

fn window(entry: &Entry, now: f64) -> Option<(f64, f64)> {
    let used = entry.window.used.filter(|v| (0.0..=100.0).contains(v))?;
    // A clamped overage or a malformed original is not an exact drop.
    if entry
        .window
        .reported_used
        .is_some_and(|original| original != used)
    {
        return None;
    }
    Some((
        used,
        entry
            .window
            .resets_at
            .filter(|r| r.is_finite() && *r > now)?,
    ))
}

impl Account {
    fn clear(&mut self) {
        for limit in self.limits.values_mut() {
            limit.current = None;
        }
    }

    fn observe(
        &mut self,
        entry: &Entry,
        key: &str,
        reading: &Reading,
        quota_at: f64,
        now: f64,
    ) -> Result<(), &'static str> {
        let scope = match reading.scopes.get(&entry.id) {
            Some(Scope::Unsupported(reason)) => {
                self.limits.remove(key);
                return Err(reason);
            }
            Some(scope) => scope.fingerprint().ok_or("Exact token scope unavailable")?,
            None => return Err("Account-matched usage unavailable for this limit"),
        };
        if self.limits.get(key).is_some_and(|old| old.scope != scope) {
            self.limits.remove(key);
        }
        let (used, reset) = window(entry, now).ok_or("Quota or reset unavailable")?;
        if let Some(limit) = self.limits.get_mut(key) {
            let corrected = limit
                .last_window
                .as_ref()
                .is_some_and(|last| last.reset == reset && used < last.used);
            limit.last_window = Some(LastWindow { used, reset });
            if corrected {
                limit.intervals.clear();
                return Err("Quota was corrected; learning restarts at the next covered read");
            }
        }
        if let Some(reason) = reading.unavailable.get(&entry.id) {
            return Err(reason);
        }
        let counter = reading
            .counters
            .get(&entry.id)
            .filter(|c| c.total <= MAX_COUNT && age(c.observed_at, quota_at, SOURCE_AGE))
            .ok_or("Fresh account-matched token metadata unavailable")?;
        let limit = self.limits.entry(key.into()).or_insert_with(|| Limit {
            scope: scope.clone(),
            basis: counter.basis,
            intervals: vec![],
            last_window: None,
            current: None,
        });
        if limit.basis != counter.basis {
            *limit = Limit {
                scope,
                basis: counter.basis,
                intervals: vec![],
                last_window: None,
                current: None,
            };
        }
        limit.last_window = Some(LastWindow { used, reset });
        limit.observe(used, reset, quota_at, now, counter)
    }
}

impl Limit {
    fn observe(
        &mut self,
        used: f64,
        reset: f64,
        quota_at: f64,
        now: f64,
        counter: &Counter,
    ) -> Result<(), &'static str> {
        let fresh = Baseline {
            counter: counter.clone(),
            used,
            reset,
            at: now,
        };
        let mut baseline = fresh.clone();
        if let Some(old) = &self.current {
            if counter.generation == old.last.generation
                && (counter.observed_at < old.last.observed_at
                    || counter.total < old.last.total
                    || (counter.observed_at == old.last.observed_at
                        && counter.total != old.last.total))
            {
                return Err("Token metadata counter moved backward or did not advance");
            }
            if old.baseline.reset == reset
                && old.baseline.counter.generation == counter.generation
                && age(old.baseline.at, now, MAX_GAP)
            {
                let points = used - old.baseline.used;
                let amount = counter.total - old.baseline.counter.total;
                if points >= 1.0 - 1e-8 && amount > 0 {
                    self.intervals.push(Interval {
                        at: now,
                        amount,
                        points,
                    });
                    if self.intervals.len() > MAX_INTERVALS {
                        self.intervals.remove(0);
                    }
                } else {
                    // Wait for usage or quota to catch up without extending the start of the interval.
                    baseline = old.baseline.clone();
                }
            }
        }
        self.current = Some(Current {
            used,
            reset,
            quota_at,
            last: counter.clone(),
            baseline,
        });
        Ok(())
    }
}

fn estimate(
    entry: &Entry,
    report: &UsageReport,
    limit: Option<&Limit>,
    issue: Option<&'static str>,
    identified: bool,
    active: bool,
    now: f64,
    paused: bool,
) -> Estimate {
    let fresh: Vec<_> = limit
        .into_iter()
        .flat_map(|l| &l.intervals)
        .filter(|i| age(i.at, now, LIFETIME))
        .collect();
    let points: f64 = fresh.iter().map(|i| i.points).sum();
    let full = (fresh.len() >= 3 && points >= 10.0 - 1e-8)
        .then(|| fresh.iter().map(|i| i.amount as f64).sum::<f64>() * 100.0 / points);
    let current = limit.and_then(|l| l.current.as_ref());
    let accepted = current
        .zip(window(entry, now))
        .is_some_and(|(c, (used, reset))| {
            c.used == used
                && c.reset == reset
                && report.observed_at == Some(c.quota_at)
                && age(c.quota_at, now, MAX_GAP)
        });
    let problem = if paused {
        Some("Learning paused")
    } else if !identified {
        Some("An identified local account and exact provider plan are required")
    } else if !local(report) {
        Some("Current account usage unavailable")
    } else if window(entry, now).is_none() {
        Some("Quota or reset unavailable; remaining yield is unknown")
    } else if issue.is_some() {
        issue
    } else if !active || !accepted {
        Some("Current quota or token coverage unavailable; remaining yield is unknown")
    } else {
        None
    };
    let remaining = if problem.is_none() {
        current.and_then(|c| {
            if c.used == 100.0 {
                Some(0.0)
            } else {
                full.map(|f| f * (1.0 - c.used / 100.0))
            }
        })
    } else {
        None
    };
    let state = if paused {
        EstimateState::Paused
    } else if problem.is_some() {
        EstimateState::Unavailable
    } else if full.is_some() {
        EstimateState::Estimated
    } else {
        EstimateState::Learning
    };
    let reason = problem.map(str::to_owned).unwrap_or_else(|| {
        if full.is_some() {
            "Estimated from account-matched usage; workload can change the yield".into()
        } else {
            format!(
                "Learning: {}/3 intervals, {points:.1}/10 quota points",
                fresh.len()
            )
        }
    });
    Estimate {
        id: entry.id.clone(),
        label: entry.window.label(),
        state,
        unit: "tokens",
        basis: limit.map_or(Basis::InputOutputTokens, |l| l.basis),
        full_allowance: full,
        remaining_allowance: remaining,
        observations: fresh.len(),
        observed_quota_points: points,
        reason,
        learned_at: full.and_then(|_| fresh.last().map(|i| i.at)),
        source_updated_at: current.map(|c| c.last.observed_at),
    }
}

#[cfg(test)]
mod tests;
