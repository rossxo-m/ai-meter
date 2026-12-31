//! Where to run each kind of work (Routing.swift): capability scores from model-capabilities.json
//! scaled by how much of each account's limit is left.
//! fit = 100·(score/100)²·availability; availability ok 0.6+0.4·left, tight 0.45+0.3·left,
//! exhausted 0 (bonus 0.5), ×0.9 when switching to another login, ×0.85 when the seat comes from
//! the last good read because the latest read failed or is old.

use crate::model::{main_bucket, Entry, Provider, Window};
use crate::runway::RunwayState;
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;

pub const BUNDLED: &str = include_str!("../resources/model-capabilities.json");
const SHIPPED_SEEDS: [&str; 6] = [
    include_str!("../../docs/catalog-baselines/2026-09-26.json"),
    include_str!("../../docs/catalog-baselines/2026-09-28.json"),
    include_str!("../../docs/catalog-baselines/2026-10-04.json"),
    include_str!("../../docs/catalog-baselines/2026-10-18.json"),
    include_str!("../../docs/catalog-baselines/2026-10-24.json"),
    include_str!("../../docs/catalog-baselines/2026-11-04.json"),
];

#[derive(Clone, Debug, Deserialize)]
pub struct Capabilities {
    pub version: i64,
    pub as_of: String,
    pub work_types: Vec<String>,
    pub models: Vec<Model>,
    pub pricing_verification: Option<PricingVerification>,
    #[serde(skip)]
    pub source: String,
    #[serde(skip)]
    pub bundled_as_of: String,
    #[serde(skip)]
    pub warning: Option<String>,
    #[serde(skip)]
    cached_prices: std::sync::OnceLock<serde_json::Value>,
    #[serde(skip)]
    cached_model_names: std::sync::OnceLock<serde_json::Value>,
}

#[derive(Clone, Debug, Deserialize)]
pub struct Model {
    pub id: String,
    pub provider: String,
    pub display: String,
    #[serde(default)]
    pub aliases: Vec<String>,
    pub scores: BTreeMap<String, f64>,
    #[serde(default)]
    pub routable: Option<bool>,
    #[serde(default)]
    pub confidence: Option<String>,
    #[serde(default)]
    pub benchmarks: BTreeMap<String, Benchmark>,
    pub pricing: Option<Pricing>,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
pub struct Benchmark {
    pub value: Option<f64>,
    pub source: Option<String>,
    pub verified_at: Option<String>,
    pub recheck: Option<String>,
    pub context: Option<String>,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
pub struct Pricing {
    pub basis: Option<String>,
    pub source: Option<String>,
    pub verified_at: Option<String>,
    pub context: Option<String>,
    pub effective_from: Option<String>,
    pub effective_to: Option<String>,
    pub guaranteed_through: Option<String>,
    pub unavailable_reason: Option<String>,
    pub periods: Option<Vec<PricePeriod>>,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
pub struct PricePeriod {
    pub effective_from: String,
    pub effective_to: Option<String>,
    pub rates: BTreeMap<String, f64>,
    pub source: Option<String>,
    pub verified_at: Option<String>,
    pub context: Option<String>,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
pub struct PricingVerification {
    pub verified_at: Option<String>,
    pub sources: Option<Vec<String>>,
    pub context: Option<String>,
}

impl Capabilities {
    pub fn installed_path() -> std::path::PathBuf {
        crate::util::ai_meter_dir().join("model-capabilities.json")
    }

    /// Read-only selection: explicit overrides win; untouched historical seeds follow the bundle.
    pub fn load() -> Option<Capabilities> {
        Self::reload(None)
    }

    pub fn reload(previous: Option<&Capabilities>) -> Option<Capabilities> {
        Self::load_from(&crate::util::ai_meter_dir(), previous)
    }

    fn parse(bytes: &[u8]) -> Option<Self> {
        let table: Self = serde_json::from_slice(bytes).ok()?;
        let date = chrono::NaiveDate::parse_from_str(&table.as_of, "%Y-%m-%d").ok()?;
        if table.version != 1 || date.to_string() != table.as_of {
            return None;
        }
        let mut ids = BTreeSet::new();
        for model in &table.models {
            if model.id.trim().is_empty() || !ids.insert(&model.id)
                || model.display.trim().is_empty() || !Provider::ALL.iter().any(|p| p.id() == model.provider)
                || model.scores.values().any(|score| !score.is_finite() || !(0.0..=100.0).contains(score))
                || (model.confidence.as_deref() == Some("unranked") && !model.scores.is_empty()) {
                return None;
            }
        }
        table.precompute_caches();
        Some(table)
    }

    fn is_shipped_seed(bytes: &[u8]) -> bool {
        let Ok(value) = serde_json::from_slice::<serde_json::Value>(bytes) else { return false };
        // Compare the entire raw document, including fields the typed model does not consume.
        SHIPPED_SEEDS.iter().copied().chain(std::iter::once(BUNDLED))
            .any(|seed| serde_json::from_str::<serde_json::Value>(seed).ok().as_ref() == Some(&value))
    }

    fn load_from(directory: &Path, previous: Option<&Capabilities>) -> Option<Self> {
        let mut bundled = Self::parse(BUNDLED.as_bytes())?;
        bundled.source = "bundled".into();
        bundled.bundled_as_of = bundled.as_of.clone();
        let invalid = || {
            let mut table = previous.cloned().unwrap_or_else(|| bundled.clone());
            table.bundled_as_of = bundled.as_of.clone();
            table.warning = Some(if previous.is_some() {
                "Custom ratings could not be loaded. Keeping the last valid ratings."
            } else {
                "Custom ratings could not be loaded. Using included ratings."
            }.into());
            table
        };
        for (filename, source) in [("model-capabilities.override.json", "override"), ("model-capabilities.json", "legacy_override")] {
            let bytes = match std::fs::read(directory.join(filename)) {
                Ok(bytes) => bytes,
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => continue,
                Err(_) => return Some(invalid()),
            };
            let Some(mut table) = Self::parse(&bytes) else { return Some(invalid()) };
            if source == "legacy_override" && Self::is_shipped_seed(&bytes) {
                return Some(bundled);
            }
            table.source = source.into();
            table.bundled_as_of = bundled.as_of.clone();
            if table.as_of < bundled.as_of {
                table.warning = Some(format!("Custom ratings are dated {}; included ratings are dated {}.", table.as_of, bundled.as_of));
            }
            return Some(table);
        }
        Some(bundled)
    }

    pub fn catalog_json(&self) -> serde_json::Value {
        let unranked: Vec<_> = self.models.iter().filter(|m| m.confidence.as_deref() == Some("unranked"))
            .map(|m| serde_json::json!({"id": m.id, "provider": m.provider, "display": m.display})).collect();
        serde_json::json!({"source": self.source, "as_of": self.as_of, "bundled_as_of": self.bundled_as_of,
            "warning": self.warning, "unranked_models": unranked, "pricing_verification": self.pricing_verification})
    }

    fn precompute_caches(&self) {
        let _ = self.cached_prices.get_or_init(|| self.build_prices_json());
        let _ = self.cached_model_names.get_or_init(|| self.build_model_names_json());
    }

    /// Display names for model ids (and their aliases) from the capability table, precomputed on load/reload.
    pub fn model_names_json(&self) -> serde_json::Value {
        self.cached_model_names.get_or_init(|| self.build_model_names_json()).clone()
    }

    fn build_model_names_json(&self) -> serde_json::Value {
        let mut names = serde_json::Map::new();
        for model in &self.models {
            names.insert(model.id.clone(), serde_json::json!(model.display));
            for alias in &model.aliases {
                names.entry(alias.clone()).or_insert_with(|| serde_json::json!(model.display));
            }
        }
        serde_json::Value::Object(names)
    }

    /// Retain source evidence and periods. The panel explicitly selects current or historical rates.
    /// Canonical IDs (including unpriced IDs) win over aliases; conflicting aliases fail closed.
    pub fn prices_json(&self) -> serde_json::Value {
        self.cached_prices.get_or_init(|| self.build_prices_json()).clone()
    }

    fn build_prices_json(&self) -> serde_json::Value {
        let mut prices = serde_json::Map::new();
        for model in &self.models {
            let mut price = serde_json::Map::new();
            let mut evidence = serde_json::Map::new();
            for (name, benchmark) in &model.benchmarks {
                if let Some(category) = name.strip_prefix("price_usd_per_mtok_") {
                    if let Some(value) = benchmark.value.filter(|v| v.is_finite() && *v >= 0.0) {
                        price.insert(category.into(), serde_json::json!(value));
                    }
                    evidence.insert(category.into(), serde_json::json!(benchmark));
                }
            }
            price.insert("model_id".into(), serde_json::json!(model.id));
            price.insert("identity".into(), serde_json::json!("id"));
            price.insert("basis".into(), serde_json::json!("current_published_equivalent"));
            price.insert("provenance".into(), evidence.into());
            price.insert("pricing".into(), serde_json::json!(model.pricing));
            let key = model.id.to_lowercase();
            if prices.contains_key(&key) {
                prices.insert(key, serde_json::json!({"ambiguous_identity": true, "identity": "id"}));
            } else { prices.insert(key, price.into()); }
        }
        for model in &self.models {
            let Some(price) = prices.get(&model.id.to_lowercase()).cloned() else { continue };
            for alias in &model.aliases {
                let key = alias.to_lowercase();
                if prices.get(&key).is_some_and(|p| p["identity"] == "id") { continue; }
                if prices.get(&key).is_some_and(|p| p["model_id"] != model.id) {
                    prices.insert(key, serde_json::json!({"ambiguous_identity": true, "identity": "alias"}));
                } else {
                    let mut aliased = price.clone();
                    aliased["identity"] = serde_json::json!("alias");
                    prices.insert(key, aliased);
                }
            }
        }
        prices.into()
    }
}

pub const WORK_TYPES: [(&str, &str); 6] =
    [("coding", "Coding"), ("agentic", "Agentic"), ("reasoning", "Reasoning"), ("frontend_ui", "Frontend"), ("writing", "Writing"), ("research", "Research")];

pub fn work_title(work: &str) -> &'static str {
    WORK_TYPES.iter().find(|(id, _)| *id == work).map(|(_, t)| *t).unwrap_or("Coding")
}

/// Where a model can run now: a provider account and how much of its limit is left.
#[derive(Clone, Debug, PartialEq)]
pub struct Seat {
    pub provider: Provider,
    /// Account identity stays scoped to its plan type/workspace when comparing sign-ins.
    pub account: Option<String>,
    pub account_type: Option<String>,
    pub workspace: Option<String>,
    pub remaining: f64,
    pub state: RunwayState,
    /// The signed-in account; switching accounts costs a login.
    pub live: bool,
    /// Past its plan but still served (Cursor bonus).
    pub bonus: bool,
    /// Built from the last successful read because the latest read failed or is old.
    pub stale: bool,
    /// The Antigravity variant whose quota this is ("Gemini 3.1 Pro (High)").
    pub variant: Option<String>,
}

impl Seat {
    pub fn account_id(&self) -> Option<String> {
        self.account.as_deref().map(|email| crate::activity::account_id(email, self.account_type.as_deref(), self.workspace.as_deref()))
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct Recommendation {
    pub model: String,
    pub display: String,
    pub seat: Seat,
    pub score: f64,
    pub fit: f64,
    pub reason: String,
    pub confidence: String,
}

pub fn availability(seat: &Seat) -> f64 {
    let left = (seat.remaining / 100.0).clamp(0.0, 1.0);
    let mut value = match seat.state {
        RunwayState::Exhausted => {
            if seat.bonus {
                0.5
            } else {
                0.0
            }
        }
        RunwayState::Tight => 0.45 + 0.3 * left,
        RunwayState::Ok => 0.6 + 0.4 * left,
    };
    if !seat.live {
        value *= 0.9;
    }
    if seat.stale {
        value *= 0.85;
    }
    value
}

pub fn worse(a: RunwayState, b: RunwayState) -> RunwayState {
    let rank = |s: RunwayState| match s {
        RunwayState::Ok => 0,
        RunwayState::Tight => 1,
        RunwayState::Exhausted => 2,
    };
    if rank(a) >= rank(b) {
        a
    } else {
        b
    }
}

/// Quality counts quadratically so a clearly stronger model is not displaced by a weaker one
/// merely because the weaker one's account is fuller.
pub fn fit(score: f64, availability: f64) -> f64 {
    100.0 * (score.max(0.0) / 100.0).powi(2) * availability
}

/// Ranks (seat, model) pairs from one quota source, best first. Model caps belong to that
/// source even when its account requires switching sign-ins.
pub fn recommend(work: &str, table: &Capabilities, seats: &BTreeMap<Provider, Vec<Seat>>, model_limits: &BTreeMap<String, Option<Seat>>, limit: usize) -> Vec<Recommendation> {
    let title = work_title(work).to_lowercase();
    let mut results = Vec::new();
    for model in &table.models {
        if model.routable == Some(false) || model.confidence.as_deref() == Some("unranked") {
            continue;
        }
        let (Some(provider), Some(score)) = (Provider::from_id(&model.provider), model.scores.get(work).copied()) else { continue };
        let scoped = model_limits.get(&model.id);
        for seat in seats.get(&provider).into_iter().flatten() {
            if provider == Provider::Antigravity && (!seat.live || seat.stale || !matches!(scoped, Some(Some(_)))) {
                continue;
            }
            // A model-specific cap applies on top of the account's limits; Antigravity has only
            // per-model quotas, so there it replaces them. An unknown cap leaves the model unmeasured.
            let seat = match scoped {
                Some(None) => continue,
                Some(Some(scoped)) if provider == Provider::Antigravity => Seat { stale: seat.stale, ..scoped.clone() },
                Some(Some(scoped)) => Seat {
                    remaining: seat.remaining.min(scoped.remaining),
                    state: worse(seat.state, scoped.state),
                    ..seat.clone()
                },
                _ => seat.clone(),
            };
            let fit = fit(score, availability(&seat));
            if fit <= 0.0 {
                continue;
            }
            let place = seat.account.as_ref().map(|a| {
                let scope = seat.workspace.as_deref().or(seat.account_type.as_deref())
                    .filter(|value| !value.trim().is_empty()).map(|scope| format!(" ({scope})")).unwrap_or_default();
                format!(" on {a}{scope}")
            }).unwrap_or_default();
            let left = if seat.bonus && seat.state == RunwayState::Exhausted { "bonus usage".to_string() } else { format!("{}% left", seat.remaining.round() as i64) };
            let mut reason = format!("{} {title}{place} · {left}", score.round() as i64);
            if seat.state == RunwayState::Tight {
                reason += " · runs out before reset";
            }
            if !seat.live {
                reason += " · switch login";
            }
            if seat.stale {
                reason += " · stale";
            }
            let confidence = model.confidence.as_deref().filter(|c| matches!(*c, "high" | "medium" | "low")).unwrap_or("unknown").to_string();
            results.push(Recommendation { model: model.id.clone(), display: seat.variant.clone().unwrap_or_else(|| model.display.clone()), seat, score, fit, reason, confidence });
        }
    }
    results.sort_by(|a, b| b.fit.partial_cmp(&a.fit).unwrap_or(std::cmp::Ordering::Equal));
    results.truncate(limit);
    results
}

/// Whether a window's last reading still holds: a passed reset, or an unknown one on a stale read,
/// may have refilled it (Router.remaining / Router.liveSeat).
pub fn reset_ahead(window: &Window, now: f64, stale: bool) -> bool {
    window.resets_at.map_or(!stale, |reset| reset.is_finite() && reset > now)
}

/// Only real exhaustion changes a seat's state (Router.liveSeat): pace over the elapsed window
/// cannot establish a future shortage.
fn used_state(used: f64) -> RunwayState {
    if used >= 100.0 { RunwayState::Exhausted } else { RunwayState::Ok }
}

/// Every account-wide window bounds capacity. One missing/invalid usage value or reset leaves
/// capacity unknown; the least remaining window wins.
pub fn bounded_capacity<'a>(windows: impl IntoIterator<Item = &'a Window>, now: f64, stale: bool) -> Option<(f64, RunwayState)> {
    let mut capacity: Option<(f64, RunwayState)> = None;
    for window in windows {
        let used = window.used.filter(|used| used.is_finite() && (0.0..=100.0).contains(used))?;
        if !reset_ahead(window, now, stale) { return None; }
        let state = used_state(used);
        capacity = Some(match capacity {
            None => (100.0 - used, state),
            Some((remaining, prior)) => (remaining.min(100.0 - used), worse(prior, state)),
        });
    }
    capacity
}

/// Model id → seat for limits that name a model (Claude's per-model weekly caps, Antigravity quotas);
/// None when a matching window's reset has passed (or is unknown on a stale read), which leaves the
/// model unmeasured. Sources carry whether their read is stale. Windows come labeled as displayed:
/// a scoped window reads "Fable" or "Fable · Week"; an Antigravity window is labeled with its model family.
pub fn model_limits(table: &Capabilities, sources: &[(Provider, Vec<(Entry, String)>, bool)], now: f64) -> BTreeMap<String, Option<Seat>> {
    let mut limits: BTreeMap<String, Option<Seat>> = BTreeMap::new();
    for (provider, windows, stale) in sources {
        if *provider == Provider::Antigravity && *stale { continue; }
        let main = main_bucket(windows.iter().map(|(entry, _)| entry));
        for (entry, label) in windows {
            if Some(entry.bucket_id.as_str()) == main && *provider != Provider::Antigravity {
                continue;
            }
            let shown = label.split(" · ").next().unwrap_or(label).trim();
            let name = shown.to_lowercase();
            if name.is_empty() {
                continue;
            }
            // A catalog rating covers the High and Low variants; their quotas stay separate.
            let ranked = name.strip_suffix(" (high)").or_else(|| name.strip_suffix(" (low)")).unwrap_or(&name);
            for model in table.models.iter().filter(|m| m.provider == provider.id()) {
                let matches = if *provider == Provider::Antigravity {
                    [&model.id, &model.display].into_iter().chain(&model.aliases)
                        .any(|known| known.eq_ignore_ascii_case(&name) || known.eq_ignore_ascii_case(ranked))
                } else {
                    model.display.to_lowercase().starts_with(&name) || model.aliases.iter().any(|a| a.to_lowercase().starts_with(&name))
                };
                if !matches {
                    continue;
                }
                let used = entry.window.used.filter(|used| used.is_finite() && (0.0..=100.0).contains(used));
                let seat = used.filter(|_| reset_ahead(&entry.window, now, *stale)).map(|used| {
                    Seat { provider: *provider, account: None, account_type: None, workspace: None, remaining: 100.0 - used, state: used_state(used), live: true, bonus: false, stale: false,
                        variant: (*provider == Provider::Antigravity).then(|| shown.to_string()) }
                });
                match (limits.get(&model.id), &seat) {
                    // Antigravity variants are alternatives, so the roomiest known one is offered;
                    // other providers' caps all bind, so the tightest (or an unknown one) wins.
                    (Some(_), None) if *provider == Provider::Antigravity => continue,
                    (Some(Some(existing)), Some(seat)) if *provider == Provider::Antigravity => {
                        if existing.remaining >= seat.remaining { continue; }
                    }
                    (Some(None), Some(_)) if *provider == Provider::Antigravity => {}
                    (Some(None), _) => continue,
                    (Some(Some(existing)), Some(seat)) if existing.remaining <= seat.remaining => continue,
                    _ => {}
                }
                limits.insert(model.id.clone(), seat);
            }
        }
    }
    limits
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn seeded_catalogs_follow_bundle_without_writing_and_customizations_survive() {
        let dir = std::env::temp_dir().join(format!("ai-meter-catalog-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        let legacy = dir.join("model-capabilities.json");
        let explicit = dir.join("model-capabilities.override.json");
        let bundled = Capabilities::load_from(&dir, None).unwrap();
        assert_eq!(std::fs::read_dir(&dir).unwrap().count(), 0, "loading never seeds a runtime file");
        for seed in SHIPPED_SEEDS.iter().copied().chain(std::iter::once(BUNDLED)) {
            std::fs::write(&legacy, seed).unwrap();
            let table = Capabilities::load_from(&dir, None).unwrap();
            assert_eq!(table.source, "bundled");
            assert_eq!(table.as_of, bundled.as_of);
            assert_eq!(std::fs::read_to_string(&legacy).unwrap(), seed);
        }
        let mut custom: serde_json::Value = serde_json::from_str(SHIPPED_SEEDS[0]).unwrap();
        custom["custom_note"] = serde_json::json!({"keep": true});
        let bytes = serde_json::to_vec(&custom).unwrap();
        std::fs::write(&legacy, &bytes).unwrap();
        let custom_table = Capabilities::load_from(&dir, None).unwrap();
        assert_eq!(custom_table.source, "legacy_override", "unknown custom fields prevent seed recognition");
        assert!(custom_table.warning.as_deref().unwrap().contains("included ratings"));
        std::fs::write(&explicit, SHIPPED_SEEDS[0]).unwrap();
        let pinned = Capabilities::load_from(&dir, None).unwrap();
        assert_eq!(pinned.source, "override", "an explicit old seed intentionally pins that version");
        std::fs::write(&explicit, b"{invalid").unwrap();
        let kept = Capabilities::load_from(&dir, Some(&pinned)).unwrap();
        assert_eq!((kept.source.as_str(), kept.as_of.as_str()), ("override", "2026-09-26"));
        assert!(kept.warning.unwrap().contains("last valid"));
        assert_eq!(std::fs::read(&explicit).unwrap(), b"{invalid");
        assert_eq!(Capabilities::load_from(&dir, None).unwrap().source, "bundled");
        std::fs::remove_file(&explicit).unwrap();
        assert_eq!(Capabilities::load_from(&dir, Some(&pinned)).unwrap().source, "legacy_override");
        assert_eq!(std::fs::read(&legacy).unwrap(), bytes);
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn tiered_prices_pass_through_as_ranges() {
        let table: Capabilities = serde_json::from_str(BUNDLED).unwrap();
        let prices = table.prices_json();
        let haiku = &prices["claude-haiku-5-5"];
        assert_eq!((haiku["input_min"].as_f64(), haiku["input_max"].as_f64()), (Some(0.1), Some(0.5)));
        assert_eq!((haiku["output_min"].as_f64(), haiku["output_max"].as_f64()), (Some(0.5), Some(2.5)));
        assert_eq!((haiku["cache_read_min"].as_f64(), haiku["cache_read_max"].as_f64()), (Some(0.01), Some(0.05)));
        assert!(haiku["input"].is_null() && haiku["output"].is_null(), "a tiered rate never collapses to one tier");
        assert_eq!(prices["claude-sonnet-5-5"]["cache_read"].as_f64(), Some(0.1));
    }

    #[test]
    fn pricing_identity_and_source_periods_are_preserved() {
        let mut raw: serde_json::Value = serde_json::from_str(BUNDLED).unwrap();
        raw["models"] = serde_json::json!([
            {"id":"base","provider":"codex","display":"Base","scores":{},"aliases":["shared","dated-20261024"],
             "benchmarks":{"price_usd_per_mtok_input":{"value":2,"source":"https://example.test/prices","verified_at":"2026-10-24","recheck":"Synthetic"}}},
            {"id":"dated-20261024","provider":"codex","display":"Dated","scores":{}},
            {"id":"other","provider":"codex","display":"Other","scores":{},"aliases":["shared"]}
        ]);
        let table = Capabilities::parse(&serde_json::to_vec(&raw).unwrap()).unwrap();
        let prices = table.prices_json();
        assert_eq!(prices["dated-20261024"]["identity"], "id");
        assert!(prices["dated-20261024"]["input"].is_null(), "canonical unpriced ID blocks alias rates");
        assert_eq!(prices["shared"]["ambiguous_identity"], true);
        assert_eq!(prices["base"]["provenance"]["input"]["recheck"], "Synthetic");
        let bundled = Capabilities::parse(BUNDLED.as_bytes()).unwrap();
        let prices = bundled.prices_json();
        assert_eq!(prices["gpt-6.1-sol"]["cache_write_max"], 10.0);
        assert_eq!(prices["gemini-3.6-flash"]["pricing"]["effective_to"], "2027-01-01");
        assert_eq!(prices["gemini-3.6-flash"]["pricing"]["periods"][0]["rates"]["input"], 1.5);
        assert_eq!(bundled.catalog_json()["pricing_verification"]["verified_at"], "2026-12-31");
        assert_eq!((prices["claude-opus-5-6"]["input"].as_f64(), prices["claude-opus-5.6"]["output"].as_f64()), (Some(4.0), Some(20.0)));
        assert_eq!(prices["cursor-grok-4.7-high"]["input_min"], 2.0);
        let fast = &prices["cursor-grok-4.7-high-fast"];
        assert!(fast["input_min"].is_null() && fast["pricing"]["unavailable_reason"].is_string(), "a fast variant never borrows the standard rate");
        assert_eq!(prices["gemini-4-argon"]["pricing"]["effective_to"], "2026-12-01");
        assert_eq!(prices["gemini-4-argon"]["pricing"]["periods"][0]["rates"]["input"], 4.0);
    }

    #[test]
    fn catalog_validation_and_unranked_metadata() {
        let raw: serde_json::Value = serde_json::from_str(BUNDLED).unwrap();
        for (field, value) in [("version", serde_json::json!(2)), ("as_of", serde_json::json!("2026-02-30"))] {
            let mut invalid = raw.clone(); invalid[field] = value;
            assert!(Capabilities::parse(&serde_json::to_vec(&invalid).unwrap()).is_none());
        }
        for (field, value) in [("id", serde_json::json!("")), ("provider", serde_json::json!("unknown")),
            ("scores", serde_json::json!({"coding":101}))] {
            let mut invalid = raw.clone(); invalid["models"][0][field] = value;
            assert!(Capabilities::parse(&serde_json::to_vec(&invalid).unwrap()).is_none());
        }
        let mut duplicate = raw.clone();
        let item = duplicate["models"][0].clone(); duplicate["models"].as_array_mut().unwrap().push(item);
        assert!(Capabilities::parse(&serde_json::to_vec(&duplicate).unwrap()).is_none());
        let table = Capabilities::parse(BUNDLED.as_bytes()).unwrap();
        let unranked = table.catalog_json()["unranked_models"].as_array().unwrap().clone();
        assert!(unranked.iter().any(|m| m["id"] == "claude-opus-5-5-antigravity"));
        assert!(unranked.iter().all(|m| m["id"] != "gpt-6.1-sol"), "GPT-6.1 Sol is ranked from 2026-10-29 evidence");
        let seats = [(Provider::Codex, vec![seat(Provider::Codex, 90.0, RunwayState::Ok, true)])].into();
        let ranked = recommend("coding", &table, &seats, &BTreeMap::new(), 50);
        assert!(ranked.iter().any(|r| r.model == "gpt-6.1-sol"));
        assert!(ranked.iter().all(|r| r.model != "claude-mythos-5-1" && r.model != "claude-haiku-4-5"));
    }

    #[test]
    fn antigravity_requires_known_live_model_quota() {
        let table = table();
        let seats = [(Provider::Antigravity, vec![seat(Provider::Antigravity, 100.0, RunwayState::Ok, true)])].into();
        assert!(recommend("coding", &table, &seats, &BTreeMap::new(), 50).is_empty());
        let mut entry = Entry { id: "ag/pro".into(), bucket_id: "ag".into(), bucket_name: "Antigravity".into(),
            window: Window::new(None, None, Some(5_000.0), Some("Gemini 3.1 Pro".into())) };
        for used in [None, Some(f64::NAN), Some(-1.0), Some(101.0)] {
            entry.window.used = used;
            let limits = model_limits(&table, &[(Provider::Antigravity, vec![(entry.clone(), "Gemini 3.1 Pro".into())], false)], 1_000.0);
            assert!(limits["gemini-3.1-pro"].is_none());
            assert!(recommend("coding", &table, &seats, &limits, 50).is_empty());
        }
        entry.window.used = Some(25.0);
        let limits = model_limits(&table, &[(Provider::Antigravity, vec![(entry, "Gemini 3.1 Pro".into())], false)], 1_000.0);
        let picks = recommend("coding", &table, &seats, &limits, 50);
        assert_eq!(picks.len(), 1);
        assert_eq!(picks[0].seat.remaining, 75.0);
        assert_eq!(picks[0].model, "gemini-3.1-pro");
        let saved = [(Provider::Antigravity, vec![seat(Provider::Antigravity, 100.0, RunwayState::Ok, false)])].into();
        assert!(recommend("coding", &table, &saved, &limits, 50).is_empty());
    }

    fn table() -> Capabilities {
        serde_json::from_str(BUNDLED).unwrap()
    }

    fn seat(provider: Provider, remaining: f64, state: RunwayState, live: bool) -> Seat {
        Seat { provider, account: None, account_type: None, workspace: None, remaining, state, live, bonus: false, stale: false, variant: None }
    }

    #[test]
    fn availability_formula() {
        assert!((availability(&seat(Provider::Codex, 50.0, RunwayState::Ok, true)) - 0.8).abs() < 1e-9);
        assert!((availability(&seat(Provider::Codex, 50.0, RunwayState::Tight, true)) - 0.6).abs() < 1e-9);
        assert_eq!(availability(&seat(Provider::Codex, 0.0, RunwayState::Exhausted, true)), 0.0);
        assert!((availability(&seat(Provider::Codex, 100.0, RunwayState::Ok, false)) - 0.9).abs() < 1e-9);
        let mut bonus = seat(Provider::Cursor, 0.0, RunwayState::Exhausted, true);
        bonus.bonus = true;
        assert_eq!(availability(&bonus), 0.5);
        assert!((fit(90.0, 1.0) - 81.0).abs() < 1e-9);
    }

    #[test]
    fn only_real_exhaustion_changes_availability() {
        let now = 1_000.0;
        // 80% used a tenth of the way in: far ahead of an even pace, but not used up.
        let burst = Window::new(Some(80.0), Some(10_080), Some(now + 0.9 * 10_080.0 * 60.0), None);
        assert_eq!(crate::runway::Runway::new(&burst, now).unwrap().state, RunwayState::Tight, "the runway still warns");
        assert_eq!(bounded_capacity([&burst], now, false), Some((20.0, RunwayState::Ok)));
        let used_up = Window::new(Some(100.0), Some(10_080), Some(now + 60.0), None);
        assert_eq!(bounded_capacity([&burst, &used_up], now, false), Some((0.0, RunwayState::Exhausted)));
        let main = Entry { id: "claude/weekly_all".into(), bucket_id: "claude".into(), bucket_name: "Claude".into(), window: burst.clone() };
        let cap = Entry { id: "fable/weekly_scoped".into(), bucket_id: "fable".into(), bucket_name: "Fable".into(), window: burst };
        let limits = model_limits(&table(), &[(Provider::Claude, vec![(main, "Week".into()), (cap, "Fable".into())], false)], now);
        assert_eq!(limits["claude-fable-5-1"].as_ref().unwrap().state, RunwayState::Ok);
    }

    #[test]
    fn antigravity_high_and_low_variants_use_the_catalog_rating() {
        let table = table();
        let quota = |label: &str, used: Option<f64>| (Entry { id: format!("antigravity/model-v2/{label}"), bucket_id: "antigravity".into(),
            bucket_name: "Antigravity".into(), window: Window::new(used, None, Some(5_000.0), Some(label.into())) }, label.to_string());
        let seats = [(Provider::Antigravity, vec![seat(Provider::Antigravity, 100.0, RunwayState::Ok, true)])].into();
        let (high, low, unknown) = (quota("Gemini 3.1 Pro (High)", Some(75.0)), quota("Gemini 3.1 Pro (Low)", Some(10.0)), quota("Gemini 3.1 Pro (Low)", None));
        for (windows, variant, left) in [(vec![high.clone(), low.clone()], "Gemini 3.1 Pro (Low)", 90.0), (vec![low, high.clone()], "Gemini 3.1 Pro (Low)", 90.0),
            (vec![high.clone(), unknown.clone()], "Gemini 3.1 Pro (High)", 25.0), (vec![unknown, high], "Gemini 3.1 Pro (High)", 25.0)] {
            let limits = model_limits(&table, &[(Provider::Antigravity, windows, false)], 1_000.0);
            let picks = recommend("coding", &table, &seats, &limits, 50);
            assert_eq!(picks.iter().map(|p| (p.model.as_str(), p.display.as_str(), p.seat.remaining)).collect::<Vec<_>>(),
                [("gemini-3.1-pro", variant, left)], "the roomiest known variant, by its own name and quota");
        }
    }

    #[test]
    fn stale_seat_is_penalised_and_labeled() {
        let fresh = seat(Provider::Codex, 68.0, RunwayState::Ok, true);
        let stale = Seat { stale: true, ..fresh.clone() };
        assert!((availability(&stale) - availability(&fresh) * 0.85).abs() < 1e-9);
        let other = Seat { stale: true, ..seat(Provider::Codex, 68.0, RunwayState::Ok, false) };
        assert!((availability(&other) - (0.6 + 0.4 * 0.68) * 0.9 * 0.85).abs() < 1e-9, "switch and stale stack");
        let seats: BTreeMap<Provider, Vec<Seat>> = [(Provider::Codex, vec![stale])].into();
        let picks = recommend("coding", &table(), &seats, &BTreeMap::new(), 3);
        assert!(!picks.is_empty() && picks.iter().all(|p| p.seat.stale && p.reason.ends_with(" · stale")));
    }

    #[test]
    fn bundled_table_loads_and_skips_unroutable() {
        let table = table();
        assert!(table.models.iter().any(|m| m.routable == Some(false)));
        let mut seats = BTreeMap::new();
        seats.insert(Provider::Codex, vec![seat(Provider::Codex, 80.0, RunwayState::Ok, true)]);
        seats.insert(Provider::Claude, vec![seat(Provider::Claude, 0.0, RunwayState::Exhausted, true)]);
        let picks = recommend("coding", &table, &seats, &BTreeMap::new(), 5);
        assert!(!picks.is_empty());
        assert!(picks.iter().all(|p| p.seat.provider == Provider::Codex && p.model != "codex-auto-review"));
        assert!(picks.windows(2).all(|w| w[0].fit >= w[1].fit));
    }

    #[test]
    fn claude_scoped_limit_caps_matching_models() {
        use crate::model::Window;
        let table = table();
        let main = Entry { id: "claude/weekly_all".into(), bucket_id: "claude".into(), bucket_name: "Claude".into(), window: Window::new(Some(10.0), Some(10_080), None, None) };
        let scoped = Entry { id: "fable/weekly_scoped".into(), bucket_id: "fable".into(), bucket_name: "Fable".into(), window: Window::new(Some(100.0), Some(10_080), None, None) };
        let sources = vec![(Provider::Claude, vec![(main, "Week".to_string()), (scoped, "Fable".to_string())], false)];
        let limits = model_limits(&table, &sources, 1_000.0);
        assert_eq!(limits["claude-fable-5-1"].as_ref().unwrap().state, RunwayState::Exhausted);
        assert!(!limits.contains_key("claude-opus-5-5"));
    }

    #[test]
    fn cap_past_its_reset_leaves_the_model_unmeasured() {
        let table = table();
        let cap = |resets_at| Entry { id: "fable/weekly_scoped".into(), bucket_id: "fable".into(), bucket_name: "Fable".into(),
            window: Window::new(Some(10.0), Some(10_080), resets_at, None) };
        let main = Entry { id: "claude/weekly_all".into(), bucket_id: "claude".into(), bucket_name: "Claude".into(), window: Window::new(Some(10.0), Some(10_080), Some(5_000.0), None) };
        let limits = |resets_at, stale| model_limits(&table, &[(Provider::Claude, vec![(main.clone(), "Week".into()), (cap(resets_at), "Fable".into())], stale)], 1_000.0);
        assert!(limits(Some(5_000.0), true)["claude-fable-5-1"].is_some(), "a reset still ahead holds, stale or not");
        assert!(limits(None, false)["claude-fable-5-1"].is_some(), "a fresh read with no reset time holds");
        for (resets_at, stale) in [(Some(1_000.0), false), (Some(1_000.0), true), (None, true)] {
            let limits = limits(resets_at, stale);
            assert!(limits["claude-fable-5-1"].is_none(), "{resets_at:?} stale={stale}");
            let seats: BTreeMap<Provider, Vec<Seat>> = [(Provider::Claude, vec![seat(Provider::Claude, 90.0, RunwayState::Ok, true)])].into();
            let picks = recommend("coding", &table, &seats, &limits, 20);
            assert!(!picks.is_empty() && picks.iter().all(|p| p.model != "claude-fable-5-1"), "only the capped model drops out");
        }
    }

    #[test]
    fn antigravity_quota_replaces_account_limit() {
        use crate::model::Window;
        let table = table();
        let entry = Entry { id: "antigravity/Gemini 3.1 Pro".into(), bucket_id: "antigravity".into(), bucket_name: "Antigravity".into(),
            window: Window::new(Some(100.0), None, None, Some("Gemini 3.1 Pro".into())) };
        let sources = vec![(Provider::Antigravity, vec![(entry, "Gemini 3.1 Pro".to_string())], false)];
        let limits = model_limits(&table, &sources, 1_000.0);
        assert_eq!(limits["gemini-3.1-pro"].as_ref().unwrap().state, RunwayState::Exhausted);
        let seats: BTreeMap<Provider, Vec<Seat>> = [(Provider::Antigravity, vec![seat(Provider::Antigravity, 90.0, RunwayState::Ok, true)])].into();
        let picks = recommend("coding", &table, &seats, &limits, 20);
        assert!(picks.iter().all(|p| p.model != "gemini-3.1-pro"));
    }
}
