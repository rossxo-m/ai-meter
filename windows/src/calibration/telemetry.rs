//! Metadata allowlist for prospective Claude Code and Codex CLI native exports.
//! No exporter payload, prompt, tool metadata, account identifier, or credential is retained.

use super::{
    age, count, hash, local, text, Basis, Counter, Reading, Scope, LIFETIME, MAX_COUNT, SOURCE_AGE,
};
use crate::model::{Provider, UsageReport};
use serde::Deserialize;
use serde_json::Value;
use std::collections::{BTreeMap, BTreeSet};
use uuid::Uuid;

pub const MAX_BYTES: usize = 1_048_576;
const MAX_POINTS: usize = 4096;
const MAX_COUNTERS: usize = 64;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Signal {
    Metrics,
    Logs,
}

impl Signal {
    fn provider(self) -> Provider {
        match self {
            Self::Metrics => Provider::Claude,
            Self::Logs => Provider::Codex,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum IngestError {
    TooLarge,
    Invalid,
    Disabled,
}

#[derive(Clone, PartialEq, Eq, PartialOrd, Ord)]
struct Owner {
    account_key: String,
    email: Option<String>,
}

impl Owner {
    fn new(
        provider: Provider,
        account: &str,
        organization: &str,
        email: Option<&str>,
    ) -> Option<Self> {
        let (account, organization) = if provider == Provider::Claude {
            (
                Uuid::parse_str(account).ok()?.to_string(),
                Uuid::parse_str(organization).ok()?.to_string(),
            )
        } else {
            (text(account, 256)?.to_owned(), String::new())
        };
        Some(Self {
            account_key: hash(&[&account, &organization])?,
            email: email
                .and_then(|s| text(s, 256))
                .and_then(|s| hash(&[&s.to_ascii_lowercase()])),
        })
    }

    fn matches(&self, quota: &Self) -> bool {
        self.account_key == quota.account_key && (self.email.is_none() || self.email == quota.email)
    }
}

#[derive(Clone, PartialEq, Eq, PartialOrd, Ord)]
struct CounterKey {
    owner: Owner,
    model: String,
}
struct Total {
    count: u64,
    at: f64,
}
struct Series {
    start: u64,
    time: u64,
    count: u64,
    at: f64,
}
struct Event {
    count: u64,
    at: f64,
}

struct State {
    generation: Uuid,
    complete: bool,
    saturated: bool,
    counters: BTreeMap<CounterKey, Total>,
    published_through: BTreeMap<String, f64>,
    series: BTreeMap<String, Series>,
    events: BTreeMap<String, Event>,
}

impl Default for State {
    fn default() -> Self {
        Self {
            generation: Uuid::new_v4(),
            complete: false,
            saturated: false,
            counters: BTreeMap::new(),
            published_through: BTreeMap::new(),
            series: BTreeMap::new(),
            events: BTreeMap::new(),
        }
    }
}

#[derive(Default)]
pub struct TelemetryStore {
    claude: State,
    codex: State,
    disabled: BTreeSet<Provider>,
}

impl TelemetryStore {
    /// Changes one native exporter's consent boundary and forgets its transient counters.
    pub fn set_provider_enabled(&mut self, provider: Provider, enabled: bool) {
        let changed = if enabled {
            self.disabled.remove(&provider)
        } else {
            self.disabled.insert(provider)
        };
        if changed {
            self.reset(provider);
        }
    }

    pub fn reset(&mut self, provider: Provider) {
        if let Some(state) = self.state_mut(provider) {
            *state = State::default();
        }
    }

    pub fn ingest(&mut self, data: &[u8], signal: Signal, now: f64) -> Result<usize, IngestError> {
        if self.disabled.contains(&signal.provider()) {
            return Err(IngestError::Disabled);
        }
        let parsed = parse(data, signal, now);
        let state = self
            .state_mut(signal.provider())
            .ok_or(IngestError::Invalid)?;
        state.prune(now);
        let mut points = match parsed {
            Ok(points) => points,
            Err(error) => {
                state.break_coverage();
                return Err(error);
            }
        };
        // Native exporters can order distinct series arbitrarily within a batch.
        points.sort_by(|a, b| a.at.total_cmp(&b.at));
        let mut accepted = 0;
        for point in points {
            match state.accept(point) {
                Ok(true) => accepted += 1,
                Ok(false) => {}
                Err(()) => {
                    state.break_coverage();
                    return Err(IngestError::Invalid);
                }
            }
        }
        if accepted > 0 && !state.saturated {
            state.complete = true;
        }
        Ok(accepted)
    }

    pub fn reading(
        &mut self,
        provider: Provider,
        report: &UsageReport,
        native_account_id: Option<&str>,
        scopes: &BTreeMap<String, Scope>,
        now: f64,
    ) -> Reading {
        let mut reading = Reading {
            scopes: scopes.clone(),
            ..Reading::default()
        };
        if self.disabled.contains(&provider) {
            for entry in &report.entries {
                reading
                    .unavailable
                    .insert(entry.id.clone(), "Local plan telemetry is disconnected");
            }
            return reading;
        }
        let owner = match provider {
            Provider::Claude => report
                .account_uuid
                .as_deref()
                .zip(report.organization_uuid.as_deref())
                .and_then(|(account, org)| {
                    Owner::new(provider, account, org, report.account.as_deref())
                }),
            Provider::Codex => native_account_id
                .and_then(|id| Owner::new(provider, id, "", report.account.as_deref())),
            _ => None,
        }
        .filter(|_| local(report));
        let Some(state) = self.state_mut(provider) else {
            return reading;
        };
        let basis = if provider == Provider::Codex {
            Basis::UncachedInputOutputTokens
        } else {
            Basis::InputOutputTokens
        };
        for entry in &report.entries {
            let result = match scopes.get(&entry.id) {
                Some(Scope::Unsupported(reason)) => Err(*reason),
                None => Err("Exact native token scope unavailable"),
                Some(scope) => owner
                    .as_ref()
                    .ok_or("Verified native account identity unavailable")
                    .and_then(|owner| state.counter(owner, scope, basis, now)),
            };
            match result {
                Ok(counter) => {
                    reading.counters.insert(entry.id.clone(), counter);
                }
                Err(reason) => {
                    reading.unavailable.insert(entry.id.clone(), reason);
                }
            }
        }
        reading
    }

    fn state_mut(&mut self, provider: Provider) -> Option<&mut State> {
        match provider {
            Provider::Claude => Some(&mut self.claude),
            Provider::Codex => Some(&mut self.codex),
            _ => None,
        }
    }
}

impl State {
    fn break_coverage(&mut self) {
        self.complete = false;
        self.generation = Uuid::new_v4();
    }

    fn prune(&mut self, now: f64) {
        let counters = self.counters.len();
        let points = self.series.len() + self.events.len();
        self.counters.retain(|_, row| age(row.at, now, LIFETIME));
        self.published_through.retain(|account_key, _| {
            self.counters
                .keys()
                .any(|key| &key.owner.account_key == account_key)
        });
        self.series.retain(|_, row| age(row.at, now, LIFETIME));
        self.events.retain(|_, row| age(row.at, now, LIFETIME));
        if counters != self.counters.len() || points != self.series.len() + self.events.len() {
            self.break_coverage();
            self.saturated = false;
        }
    }

    fn counter(
        &mut self,
        owner: &Owner,
        scope: &Scope,
        basis: Basis,
        now: f64,
    ) -> Result<Counter, &'static str> {
        if self.saturated {
            return Err("Local telemetry capacity reached");
        }
        let unavailable = "Fresh account-bound native token telemetry unavailable";
        if !self.complete {
            return Err(unavailable);
        }
        let mut total = 0u64;
        let mut latest: f64 = 0.0;
        for (key, row) in &self.counters {
            let matches = match scope {
                Scope::All => true,
                Scope::Model(model) => &key.model == model,
                Scope::Family(family) => {
                    basis == Basis::InputOutputTokens
                        && claude_family(&key.model) == Some(family.as_str())
                }
                Scope::Unsupported(_) => false,
            };
            if matches && key.owner.matches(owner) {
                if row.at > now {
                    return Err(unavailable);
                }
                total = total
                    .checked_add(row.count)
                    .filter(|n| *n <= MAX_COUNT)
                    .ok_or("Native token counter exceeds supported range")?;
                latest = latest.max(row.at);
            }
        }
        if !age(latest, now, SOURCE_AGE) {
            return Err(unavailable);
        }
        // A later export can fill in tokens from before this quota observation, even
        // if its timestamp advances the individual model counter.
        let cutoff = self
            .published_through
            .entry(owner.account_key.clone())
            .or_insert(now);
        *cutoff = cutoff.max(now);
        Ok(Counter {
            total,
            observed_at: latest,
            generation: self.generation,
            basis,
        })
    }

    fn accept(&mut self, point: Point) -> Result<bool, ()> {
        if self.saturated {
            return Err(());
        }
        let count = match point.kind {
            PointKind::Cumulative { key, start, time } => {
                self.series_delta(key, start, time, point.amount, point.at)?
            }
            PointKind::Completion(key) => self.event_delta(key, point.amount, point.at)?,
        };
        let Some(count) = count else {
            return Ok(false);
        };
        if self.counters.len() >= MAX_COUNTERS && !self.counters.contains_key(&point.key) {
            self.saturated = true;
            return Err(());
        }
        let late = count > 0
            && self
                .published_through
                .get(&point.key.owner.account_key)
                .is_some_and(|cutoff| point.at <= *cutoff);
        let total = self.counters.entry(point.key).or_insert(Total {
            count: 0,
            at: point.at,
        });
        if late || total.at > point.at {
            self.generation = Uuid::new_v4();
        }
        let Some(sum) = total.count.checked_add(count).filter(|n| *n <= MAX_COUNT) else {
            self.saturated = true;
            return Err(());
        };
        total.count = sum;
        total.at = total.at.max(point.at);
        Ok(true)
    }

    fn series_delta(
        &mut self,
        key: String,
        start: u64,
        time: u64,
        count: u64,
        at: f64,
    ) -> Result<Option<u64>, ()> {
        let previous = self.series.get(&key);
        if previous.is_none() && self.series.len() + self.events.len() >= MAX_POINTS {
            self.saturated = true;
            return Err(());
        }
        let delta = match previous {
            Some(old) if old.time == time && old.start == start && old.count == count => {
                return Ok(None)
            }
            Some(old) if old.time >= time => return Err(()),
            Some(old) if old.start == start && count >= old.count => count - old.count,
            _ => {
                self.generation = Uuid::new_v4();
                0
            }
        };
        self.series.insert(
            key,
            Series {
                start,
                time,
                count,
                at,
            },
        );
        Ok(Some(delta))
    }

    fn event_delta(&mut self, key: String, count: u64, at: f64) -> Result<Option<u64>, ()> {
        if let Some(old) = self.events.get(&key) {
            return if old.count == count {
                Ok(None)
            } else {
                Err(())
            };
        }
        if self.series.len() + self.events.len() >= MAX_POINTS {
            self.saturated = true;
            return Err(());
        }
        self.events.insert(key, Event { count, at });
        Ok(Some(count))
    }
}

struct Point {
    key: CounterKey,
    amount: u64,
    at: f64,
    kind: PointKind,
}
enum PointKind {
    Cumulative { key: String, start: u64, time: u64 },
    Completion(String),
}

fn parse(data: &[u8], signal: Signal, now: f64) -> Result<Vec<Point>, IngestError> {
    if data.len() > MAX_BYTES {
        return Err(IngestError::TooLarge);
    }
    if !now.is_finite() {
        return Err(IngestError::Invalid);
    }
    let mut result = Vec::new();
    match signal {
        Signal::Metrics => {
            let root: Metrics = serde_json::from_slice(data).map_err(|_| IngestError::Invalid)?;
            for resource in root.resource_metrics {
                if Attrs::new(&resource.resource.attributes).string("user.customer_type")
                    != Some("claude_ai")
                {
                    continue;
                }
                for metric in resource.scope_metrics.into_iter().flat_map(|s| s.metrics) {
                    if metric.name != "claude_code.token.usage" {
                        continue;
                    }
                    let sum = metric
                        .sum
                        .filter(|s| s.aggregation_temporality == 2 && s.is_monotonic)
                        .ok_or(IngestError::Invalid)?;
                    for data in sum.data_points {
                        let attrs = Attrs::new(&data.attributes);
                        if attrs
                            .string("type")
                            .is_some_and(|ty| !matches!(ty, "input" | "output"))
                        {
                            continue;
                        }
                        result.push(claude_point(data, now).ok_or(IngestError::Invalid)?);
                        if result.len() > MAX_POINTS {
                            return Err(IngestError::Invalid);
                        }
                    }
                }
            }
        }
        Signal::Logs => {
            let root: Logs = serde_json::from_slice(data).map_err(|_| IngestError::Invalid)?;
            for record in root
                .resource_logs
                .into_iter()
                .flat_map(|r| r.scope_logs)
                .flat_map(|s| s.log_records)
            {
                let attrs = Attrs::new(&record.attributes);
                if attrs.string("event.name") != Some("codex.sse_event")
                    || attrs.string("event.kind") != Some("response.completed")
                    || !attrs
                        .string("auth_mode")
                        .is_some_and(|s| s.eq_ignore_ascii_case("chatgpt"))
                {
                    continue;
                }
                result.push(codex_point(&record, attrs, now).ok_or(IngestError::Invalid)?);
                if result.len() > MAX_POINTS {
                    return Err(IngestError::Invalid);
                }
            }
        }
    }
    Ok(result)
}

#[derive(Default, Deserialize)]
struct Resource {
    #[serde(default)]
    attributes: Vec<Attribute>,
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Metrics {
    resource_metrics: Vec<ResourceMetrics>,
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ResourceMetrics {
    #[serde(default)]
    resource: Resource,
    #[serde(default)]
    scope_metrics: Vec<ScopeMetrics>,
}
#[derive(Deserialize)]
struct ScopeMetrics {
    #[serde(default)]
    metrics: Vec<Metric>,
}
#[derive(Deserialize)]
struct Metric {
    name: String,
    sum: Option<Sum>,
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Sum {
    #[serde(default)]
    aggregation_temporality: u32,
    #[serde(default)]
    is_monotonic: bool,
    #[serde(default)]
    data_points: Vec<DataPoint>,
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct DataPoint {
    #[serde(default)]
    attributes: Vec<Attribute>,
    time_unix_nano: Option<String>,
    start_time_unix_nano: Option<String>,
    as_int: Option<Value>,
    as_double: Option<Value>,
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Logs {
    resource_logs: Vec<ResourceLogs>,
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ResourceLogs {
    #[serde(default)]
    scope_logs: Vec<ScopeLogs>,
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ScopeLogs {
    #[serde(default)]
    log_records: Vec<LogRecord>,
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct LogRecord {
    #[serde(default)]
    attributes: Vec<Attribute>,
    time_unix_nano: Option<String>,
}

const ATTRS: &[&str] = &[
    "user.account_uuid",
    "organization.id",
    "user.email",
    "session.id",
    "model",
    "type",
    "user.customer_type",
    "user.account_id",
    "auth_mode",
    "conversation.id",
    "event.timestamp",
    "event.name",
    "event.kind",
    "input_token_count",
    "output_token_count",
    "cached_token_count",
];

struct Attribute {
    key: String,
    value: Scalar,
}

#[derive(Default, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Scalar {
    string_value: Option<String>,
    int_value: Option<Value>,
    double_value: Option<Value>,
}

impl<'de> Deserialize<'de> for Attribute {
    fn deserialize<D: serde::Deserializer<'de>>(decoder: D) -> Result<Self, D::Error> {
        // Native OTLP fields may arrive in either order. No non-allowlisted value survives decoding.
        #[derive(Deserialize)]
        struct Field {
            key: String,
            value: Option<Value>,
        }
        let field = Field::deserialize(decoder)?;
        let value = if ATTRS.contains(&field.key.as_str()) {
            field
                .value
                .map(|value| serde_json::from_value(value).map_err(serde::de::Error::custom))
                .transpose()?
                .unwrap_or_default()
        } else {
            Scalar::default()
        };
        Ok(Self {
            key: field.key,
            value,
        })
    }
}

struct Attrs<'a> {
    values: BTreeMap<&'a str, &'a Scalar>,
    duplicate: BTreeSet<&'a str>,
}

impl<'a> Attrs<'a> {
    fn new(attrs: &'a [Attribute]) -> Self {
        let mut result = Self {
            values: BTreeMap::new(),
            duplicate: BTreeSet::new(),
        };
        for item in attrs.iter().filter(|a| ATTRS.contains(&a.key.as_str())) {
            if result.values.insert(&item.key, &item.value).is_some() {
                result.duplicate.insert(&item.key);
            }
        }
        result
    }

    fn string(&self, key: &str) -> Option<&'a str> {
        if self.duplicate.contains(key) {
            return None;
        }
        text(self.values.get(key)?.string_value.as_deref()?, 256)
    }

    fn count(&self, key: &str) -> Option<u64> {
        if self.duplicate.contains(key) {
            return None;
        }
        let value = self.values.get(key)?;
        match (&value.string_value, &value.int_value, &value.double_value) {
            (Some(n), None, None) => count(&Value::String(n.clone())),
            (None, Some(n), None) | (None, None, Some(n)) => count(n),
            _ => None,
        }
    }

    fn owner(&self, provider: Provider, key: &str, org: &str) -> Option<Owner> {
        let email = self.string("user.email");
        if email.is_none() && self.values.contains_key("user.email") {
            return None;
        }
        Owner::new(provider, self.string(key)?, org, email)
    }
}

fn nanos(value: &str) -> Option<u64> {
    if value.is_empty() || value.len() > 20 || !value.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    value.parse::<u64>().ok().filter(|n| *n > 0)
}

fn observed(value: Option<&str>, now: f64) -> Option<(u64, f64)> {
    let time = nanos(value?)?;
    let at = time as f64 / 1_000_000_000.0;
    age(at, now, LIFETIME).then_some((time, at))
}

fn claude_point(data: DataPoint, now: f64) -> Option<Point> {
    let attrs = Attrs::new(&data.attributes);
    let owner = attrs.owner(
        Provider::Claude,
        "user.account_uuid",
        attrs.string("organization.id")?,
    )?;
    let session = attrs.string("session.id")?;
    let model = attrs.string("model")?;
    claude_family(model)?;
    let kind = attrs
        .string("type")
        .filter(|s| matches!(*s, "input" | "output"))?;
    let (time, at) = observed(data.time_unix_nano.as_deref(), now)?;
    let start = nanos(data.start_time_unix_nano.as_deref()?).filter(|s| *s <= time)?;
    let value = match (&data.as_int, &data.as_double) {
        (Some(v), None) | (None, Some(v)) => count(v)?,
        _ => return None,
    };
    let key = hash(&[
        "claude/series",
        &owner.account_key,
        owner.email.as_deref().unwrap_or(""),
        session,
        model,
        kind,
    ])?;
    Some(Point {
        key: CounterKey {
            owner,
            model: model.into(),
        },
        amount: value,
        at,
        kind: PointKind::Cumulative { key, start, time },
    })
}

fn codex_point(data: &LogRecord, attrs: Attrs<'_>, now: f64) -> Option<Point> {
    let owner = attrs.owner(Provider::Codex, "user.account_id", "")?;
    let conversation = attrs.string("conversation.id")?;
    let model = attrs.string("model")?;
    let timestamp = attrs.string("event.timestamp")?;
    let (_, at) = observed(data.time_unix_nano.as_deref(), now)?;
    let event_at = event_date(timestamp)?;
    if !age(event_at, now, LIFETIME) || (event_at - at).abs() > 5.0 {
        return None;
    }
    let input = attrs.count("input_token_count")?;
    let output = attrs.count("output_token_count")?;
    let cached = attrs.count("cached_token_count").filter(|n| *n <= input)?;
    let amount = input
        .checked_add(output)
        .filter(|n| *n <= MAX_COUNT)?
        .checked_sub(cached)?;
    let event = hash(&[
        "codex/completion",
        &owner.account_key,
        conversation,
        model,
        timestamp,
    ])?;
    Some(Point {
        key: CounterKey {
            owner,
            model: model.into(),
        },
        amount,
        at: event_at,
        kind: PointKind::Completion(event),
    })
}

fn event_date(value: &str) -> Option<f64> {
    let bytes = value.as_bytes();
    if bytes.len() != 24
        || [4, 7, 10, 13, 16, 19, 23]
            .iter()
            .zip(*b"--T::.Z")
            .any(|(&i, c)| bytes[i] != c)
        || bytes
            .iter()
            .enumerate()
            .any(|(i, b)| ![4, 7, 10, 13, 16, 19, 23].contains(&i) && !b.is_ascii_digit())
    {
        return None;
    }
    crate::util::parse_timestamp_str(value)
}

fn claude_family(model: &str) -> Option<&'static str> {
    let chunks: Vec<_> = model.strip_prefix("claude-")?.split('-').collect();
    let number = |s: &&str| !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit());
    for family in ["opus", "sonnet", "haiku"] {
        if chunks.first() == Some(&family) && chunks.len() > 1 && chunks[1..].iter().all(number) {
            return Some(family);
        }
        if let Some(index) = chunks.iter().position(|&s| s == family) {
            if index > 0
                && chunks[..index].iter().all(number)
                && (chunks.len() == index + 1
                    || (chunks.len() == index + 2
                        && chunks[index + 1].len() == 8
                        && number(&chunks[index + 1])))
            {
                return Some(family);
            }
        }
    }
    None
}

/// Fallback for Codex's typed main bucket and Claude's explicit legacy key families.
pub fn native_scopes(provider: Provider, report: &UsageReport) -> BTreeMap<String, Scope> {
    let unsupported = Scope::Unsupported("Token membership for this allowance is unavailable");
    report
        .entries
        .iter()
        .map(|entry| {
            let scope = match (
                provider,
                entry.bucket_id.as_str(),
                entry.id.split_once('/').map(|(_, kind)| kind),
            ) {
                (Provider::Codex, "codex", Some("primary" | "secondary")) => Scope::All,
                (Provider::Claude, "claude", Some("five_hour" | "seven_day")) => Scope::All,
                (
                    Provider::Claude,
                    family @ ("opus" | "sonnet" | "haiku"),
                    Some("five_hour" | "seven_day"),
                ) => Scope::Family(family.into()),
                _ => unsupported.clone(),
            };
            (entry.id.clone(), scope)
        })
        .collect()
}

/// Use the exact structured Claude allowance scope; display names establish no membership.
pub fn claude_limit_scope(raw: Option<&Value>) -> Scope {
    let Some(raw) = raw.filter(|scope| !scope.is_null()) else {
        return Scope::All;
    };
    let Some(scope) = raw.as_object() else {
        return Scope::Unsupported("This limit has an invalid token scope");
    };
    if let Some(surface) = scope.get("surface") {
        let surface = surface
            .as_str()
            .or_else(|| surface.get("id").and_then(Value::as_str));
        if !surface.is_some_and(|id| {
            ["code", "claude_code", "claude-code"]
                .iter()
                .any(|s| id.eq_ignore_ascii_case(s))
        }) {
            return Scope::Unsupported(
                "This usage surface does not export account-matched token metrics",
            );
        }
    }
    if scope
        .keys()
        .any(|key| !matches!(key.as_str(), "surface" | "model"))
    {
        return Scope::Unsupported("This limit has no exact token scope");
    }
    if let Some(model) = scope.get("model") {
        return match model
            .get("id")
            .and_then(Value::as_str)
            .and_then(|id| text(id, 256))
        {
            Some(id) if claude_family(id).is_some() => Scope::Model(id.into()),
            _ => Scope::Unsupported("This limit has no exact native model identifier"),
        };
    }
    Scope::All
}
