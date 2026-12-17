//! Antigravity's local, bounded, read-only quota and usage metadata bracket.

use super::{
    age, count, hash, local, text, Basis, Binding, Counter, Reading, Scope, MAX_COUNT, MAX_GAP,
};
use crate::{
    model::{Provider, UsageReport},
    util::parse_timestamp_str,
};
use serde::Deserialize;
use serde_json::{json, Value};
use std::collections::{BTreeMap, BTreeSet};
use uuid::Uuid;

pub const MAX_BYTES: usize = 4 * 1024 * 1024;
const MAX_TOTAL_BYTES: usize = MAX_BYTES * 3;
const MAX_TRAJECTORIES: usize = 10;
const MAX_METADATA: usize = 10_000;
const MAX_RPC: usize = 13; // two index reads, ten metadata or step reads, second status
pub const LIST_PATH: &str =
    "/exa.language_server_pb.LanguageServerService/GetAllCascadeTrajectories";
pub const METADATA_PATH: &str =
    "/exa.language_server_pb.LanguageServerService/GetCascadeTrajectoryGeneratorMetadata";
pub const STEPS_PATH: &str =
    "/exa.language_server_pb.LanguageServerService/GetCascadeTrajectorySteps";
const UNAVAILABLE: &str = "Complete same-account model usage metadata unavailable";

#[derive(Clone)]
struct Baseline {
    binding: Binding,
    cutoff: f64,
    totals: BTreeMap<String, u64>,
    seen: BTreeMap<String, Sample>,
    generation: Uuid,
}

#[derive(Clone, Default)]
pub struct AntigravityCollector {
    baseline: Option<Baseline>,
}

impl AntigravityCollector {
    pub fn invalidate(&mut self) {
        self.baseline = None;
    }

    /// Only the provider reader can supply the transport for the same discovered server and port.
    /// The return report uses the latest verified status when available, even if calibration fails.
    pub fn sample(
        &mut self,
        status_before: &[u8],
        before: &UsageReport,
        now: f64,
        fetch: impl FnMut(&str, &Value) -> Result<Vec<u8>, ()>,
    ) -> (UsageReport, Option<String>, Reading) {
        let mut transport = Transport {
            fetch,
            requests: 0,
            bytes: 0,
        };
        let first = mapping(status_before, before);
        let initial_binding = first.as_ref().and_then(|m| {
            Binding::for_report(Provider::Antigravity, before, None, Some(&m.fingerprint))
        });
        let previous = self.baseline.take().filter(|old| {
            initial_binding.as_ref() == Some(&old.binding)
                && now > old.cutoff
                && age(old.cutoff, now, MAX_GAP)
        });
        let since = previous.as_ref().map_or(now, |old| old.cutoff);
        let samples = first
            .as_ref()
            .filter(|_| initial_binding.is_some() && local(before))
            .and_then(|first| collect(since, now, first, &mut transport).ok());
        let after_body = transport.read(crate::antigravity::PATH,
            &json!({"metadata":{"ideName":"antigravity","extensionName":"antigravity","locale":"en"}})).ok();
        let after = after_body
            .as_deref()
            .and_then(|body| crate::antigravity::report(body).ok());
        let last = after
            .as_ref()
            .zip(after_body.as_deref())
            .and_then(|(after, body)| mapping(body, after));
        let bracketed = after.as_ref().is_some_and(|after| {
            local(after)
                && before.quota_identity == after.quota_identity
                && before.plan == after.plan
                && before.entries == after.entries
        }) && first == last;
        let (mut report, mapping) = match after {
            Some(after) => (after, last.map(|m| m.fingerprint)),
            None => (before.clone(), first.map(|m| m.fingerprint)),
        };
        report.observed_at = Some(now);
        let mut reading = scoped(&report);
        if let (Some(binding), Some(samples), true) = (initial_binding, samples, bracketed) {
            if let Some(next) = advance(previous, binding, &report, samples, now) {
                for (id, total) in &next.totals {
                    reading.unavailable.remove(id);
                    reading.counters.insert(
                        id.clone(),
                        Counter {
                            total: *total,
                            observed_at: now,
                            generation: next.generation,
                            basis: Basis::InputOutputTokens,
                        },
                    );
                }
                self.baseline = Some(next);
            }
        }
        (report, mapping, reading)
    }
}

pub fn mapping_fingerprint(status: &[u8], report: &UsageReport) -> Option<String> {
    mapping(status, report).map(|m| m.fingerprint)
}

pub fn scoped(report: &UsageReport) -> Reading {
    let mut reading = Reading::default();
    for entry in &report.entries {
        reading
            .scopes
            .insert(entry.id.clone(), Scope::Model(entry.id.clone()));
        reading.unavailable.insert(entry.id.clone(), UNAVAILABLE);
    }
    reading
}

fn advance(
    previous: Option<Baseline>,
    binding: Binding,
    report: &UsageReport,
    samples: BTreeMap<String, Sample>,
    now: f64,
) -> Option<Baseline> {
    let mut next = previous.unwrap_or_else(|| Baseline {
        binding,
        cutoff: now,
        generation: Uuid::new_v4(),
        totals: report.entries.iter().map(|e| (e.id.clone(), 0)).collect(),
        seen: BTreeMap::new(),
    });
    next.seen.retain(|_, sample| age(sample.at, now, MAX_GAP));
    for (id, sample) in samples {
        if let Some(prior) = next.seen.get(&id) {
            if prior != &sample {
                return None;
            }
            continue;
        }
        if next.seen.len() >= MAX_METADATA {
            return None;
        }
        let total = next.totals.get_mut(&sample.model)?;
        *total = total
            .checked_add(sample.tokens)
            .filter(|n| *n <= MAX_COUNT)?;
        next.seen.insert(id, sample);
    }
    next.cutoff = now;
    Some(next)
}

struct Transport<F> {
    fetch: F,
    requests: usize,
    bytes: usize,
}

impl<F: FnMut(&str, &Value) -> Result<Vec<u8>, ()>> Transport<F> {
    fn read(&mut self, path: &str, body: &Value) -> Result<Vec<u8>, ()> {
        let limit = if path == crate::antigravity::PATH {
            MAX_RPC
        } else {
            MAX_RPC - 1
        };
        if self.requests >= limit {
            return Err(());
        }
        self.requests += 1;
        let data = (self.fetch)(path, body)?;
        if data.len() > MAX_BYTES {
            return Err(());
        }
        self.bytes += data.len();
        if self.bytes > MAX_TOTAL_BYTES {
            return Err(());
        }
        Ok(data)
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct Mapping {
    ids: BTreeMap<String, String>,
    fingerprint: String,
}

fn mapping(status: &[u8], report: &UsageReport) -> Option<Mapping> {
    if status.len() > MAX_BYTES {
        return None;
    }
    let value: Value = serde_json::from_slice(status).ok()?;
    let plan = value
        .pointer("/userStatus/planStatus/planInfo/planName")?
        .as_str()?;
    if report.plan.as_deref() != Some(plan) {
        return None;
    }
    let models = value
        .pointer("/userStatus/cascadeModelConfigData/clientModelConfigs")?
        .as_array()?;
    if models.len() > 128 || report.entries.len() > 128 {
        return None;
    }
    let exact: BTreeSet<_> = report
        .entries
        .iter()
        .map(|entry| entry.id.as_str())
        .collect();
    let mut ids = BTreeMap::new();
    let mut labels = BTreeSet::new();
    for model in models {
        if !model.get("quotaInfo").is_some_and(Value::is_object) {
            continue;
        }
        let label = text(model.get("label")?.as_str()?, 384)?;
        let id = format!("antigravity/model-v2/{label}");
        if !exact.contains(id.as_str()) || !labels.insert(id.clone()) {
            return None;
        }
        let alias = text(model.pointer("/modelOrAlias/model")?.as_str()?, 512)?;
        if ids.insert(alias.to_owned(), id).is_some() {
            return None;
        }
    }
    if labels.is_empty() || labels.len() != exact.len() || exact.len() != report.entries.len() {
        return None;
    }
    let fields: Vec<&str> = ids
        .iter()
        .flat_map(|(key, value)| [key.as_str(), value.as_str()])
        .collect();
    Some(Mapping {
        fingerprint: hash(&fields)?,
        ids,
    })
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Index {
    trajectory_summaries: BTreeMap<String, Summary>,
}

#[derive(Clone, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
struct Summary {
    step_count: Option<u32>,
    trajectory_id: Option<String>,
    created_time: String,
    last_modified_time: String,
    #[serde(default)]
    has_active_children: bool,
    #[serde(default)]
    not_fully_idle: bool,
    #[serde(default)]
    cloud: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Page {
    generator_metadata: Vec<Generator>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Generator {
    chat_model: Option<Model>,
    execution_id: Option<String>,
    step_indices: Option<Vec<usize>>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Model {
    model: Option<String>,
    chat_start_metadata: Option<Start>,
    usage: Option<Usage>,
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Start {
    created_at: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Usage {
    input_tokens: Value,
    output_tokens: Value,
    message_id: String,
}

#[derive(Deserialize)]
struct Steps {
    steps: Vec<Step>,
}

#[derive(Deserialize)]
struct Step {
    metadata: Option<StepMetadata>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct StepMetadata {
    execution_id: Option<String>,
    finished_generating_at: Option<String>,
}

#[derive(Clone, PartialEq)]
struct Sample {
    model: String,
    tokens: u64,
    at: f64,
}

fn decode<T: serde::de::DeserializeOwned>(bytes: &[u8]) -> Result<T, ()> {
    serde_json::from_slice(bytes).map_err(|_| ())
}

fn empty(bytes: &[u8]) -> bool {
    bytes
        .iter()
        .copied()
        .filter(|c| !c.is_ascii_whitespace())
        .eq(*b"{}")
}

fn timestamp(value: Option<&str>) -> Option<f64> {
    let value = text(value?, 64)?;
    if !value.contains('T') {
        return None;
    }
    parse_timestamp_str(value).filter(|n| n.is_finite() && *n > 0.0)
}

fn index<F: FnMut(&str, &Value) -> Result<Vec<u8>, ()>>(
    transport: &mut Transport<F>,
    since: f64,
    now: f64,
) -> Result<BTreeMap<String, Summary>, ()> {
    let data = transport.read(LIST_PATH, &json!({"excludeSubtrajectories": false}))?;
    if empty(&data) {
        return Ok(BTreeMap::new());
    }
    let index: Index = decode(&data)?;
    let mut result = BTreeMap::new();
    for (id, summary) in index.trajectory_summaries {
        let created = timestamp(Some(&summary.created_time)).ok_or(())?;
        let modified = timestamp(Some(&summary.last_modified_time)).ok_or(())?;
        if text(&id, 512).is_none()
            || summary
                .trajectory_id
                .as_ref()
                .is_some_and(|s| text(s, 512).is_none())
            || created > modified
            || modified > now
            || summary.has_active_children
            || summary.not_fully_idle
        {
            return Err(());
        }
        if modified > since {
            if summary.cloud || result.len() == MAX_TRAJECTORIES {
                return Err(());
            }
            result.insert(id, summary);
        }
    }
    Ok(result)
}

fn collect<F: FnMut(&str, &Value) -> Result<Vec<u8>, ()>>(
    since: f64,
    now: f64,
    mapping: &Mapping,
    transport: &mut Transport<F>,
) -> Result<BTreeMap<String, Sample>, ()> {
    let before = index(transport, since, now)?;
    let mut samples = BTreeMap::new();
    for id in before.keys() {
        collect_trajectory(id, since, now, mapping, transport, &mut samples)?;
    }
    if before != index(transport, since, now)? {
        return Err(());
    }
    Ok(samples)
}

fn collect_trajectory<F: FnMut(&str, &Value) -> Result<Vec<u8>, ()>>(
    id: &str,
    since: f64,
    now: f64,
    mapping: &Mapping,
    transport: &mut Transport<F>,
    samples: &mut BTreeMap<String, Sample>,
) -> Result<(), ()> {
    let mut offset = 0;
    let mut steps: Option<Steps> = None;
    let mut pages = BTreeSet::new();
    loop {
        let data = transport.read(
            METADATA_PATH,
            &json!({"cascadeId": id,
            "generatorMetadataOffset": offset, "includeMessages": false}),
        )?;
        if empty(&data) {
            return Ok(());
        }
        let Page { generator_metadata } = decode(&data)?;
        if generator_metadata.is_empty() {
            return Ok(());
        }
        offset += generator_metadata.len();
        if offset > MAX_METADATA
            || samples.len() > MAX_METADATA
            || !pages.insert(crate::claude_cooldown::sha256(&data).ok_or(())?)
        {
            return Err(());
        }
        for generator in generator_metadata {
            let Some(model) = generator.chat_model.as_ref() else {
                continue;
            };
            let direct = timestamp(
                model
                    .chat_start_metadata
                    .as_ref()
                    .and_then(|s| s.created_at.as_deref()),
            );
            let at = if let Some(at) = direct {
                at
            } else {
                if steps.is_none() {
                    steps = Some(decode(&transport.read(
                        STEPS_PATH,
                        &json!({"cascadeId": id, "stepOffset": 0,
                        "verbosity": 2, "trajectoryVerbosity": 2, "disableRehydration": true}),
                    )?)?);
                }
                completed(&generator, steps.as_ref().ok_or(())?).ok_or(())?
            };
            if at <= since {
                continue;
            }
            if at > now {
                return Err(());
            }
            let usage = model.usage.as_ref().ok_or(())?;
            let tokens = count(&usage.input_tokens)
                .zip(count(&usage.output_tokens))
                .map(|(a, b)| a + b)
                .filter(|n| (1..=MAX_COUNT).contains(n))
                .ok_or(())?;
            let model = mapping
                .ids
                .get(model.model.as_deref().ok_or(())?)
                .ok_or(())?
                .clone();
            let key = hash(&[
                "antigravity/message",
                text(&usage.message_id, 512).ok_or(())?,
            ])
            .ok_or(())?;
            let sample = Sample { at, model, tokens };
            // Repeated identical metadata is valid; changing a stable message is not.
            match samples.entry(key) {
                std::collections::btree_map::Entry::Vacant(entry) => {
                    entry.insert(sample);
                }
                std::collections::btree_map::Entry::Occupied(entry) if entry.get() != &sample => {
                    return Err(())
                }
                _ => {}
            }
        }
    }
}

fn completed(generator: &Generator, steps: &Steps) -> Option<f64> {
    let execution = text(generator.execution_id.as_deref()?, 512)?;
    let indices = generator.step_indices.as_ref()?;
    if indices.is_empty()
        || indices.len() > MAX_METADATA
        || steps.steps.len() > MAX_METADATA
        || indices.iter().collect::<BTreeSet<_>>().len() != indices.len()
    {
        return None;
    }
    let mut latest: f64 = 0.0;
    for index in indices {
        let metadata = steps.steps.get(*index)?.metadata.as_ref()?;
        if metadata.execution_id.as_deref()? != execution {
            return None;
        }
        latest = latest.max(timestamp(metadata.finished_generating_at.as_deref())?);
    }
    Some(latest)
}
