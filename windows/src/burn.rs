//! Readings of each provider's limit windows over time (BurnHistory.swift), so the burn chart
//! draws observed consumption. Retain enough history for weeks extended by early resets.

use crate::model::{Entry, Provider, UsageReport};
use crate::util::{app_data_dir, atomic_write};
use serde::{Deserialize, Serialize};
use std::cmp::Ordering;
use std::collections::BTreeMap;
use std::io::Read;
use std::path::{Path, PathBuf};

pub const KEEP_SECONDS: f64 = 35.0 * 86_400.0;
/// An unchanged reading is stored at most this often.
pub const UNCHANGED_EVERY: f64 = 1_800.0;
/// Providers can report one window's reset a little differently on each read.
const RESET_JITTER: f64 = 90.0;
const MAX_BYTES: usize = 64 << 20;

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Sample {
    pub time: f64,
    pub used: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reported_used: Option<f64>,
    /// Identifies the window instance: a new reset time means a new window.
    pub resets_at: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub account: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub available_resets: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub plan: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub duration_min: Option<i64>,
}

impl Sample {
    pub fn display_used(&self) -> f64 {
        self.reported_used.filter(|value| value.is_finite() && *value >= 0.0).unwrap_or(self.used)
    }
}

#[derive(Debug, Serialize)]
pub struct WeeklySeries {
    pub start: f64,
    pub end: f64,
    pub used: f64,
    pub capacity: f64,
    pub capacity_inferred: bool,
    pub samples: Vec<(f64, f64)>,
    pub resets: Vec<(f64, String)>,
    pub partial: bool,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct BurnHistory {
    /// provider -> window id -> samples, oldest first.
    pub samples: BTreeMap<String, BTreeMap<String, Vec<Sample>>>,
    #[serde(skip)]
    pub(crate) revision: u64,
}

/// A Codex plan class derives from the plan, which every sample also stores, so Codex samples keep the
/// email-only account ID and history recorded before plan classes continues to match. As on macOS.
fn series_account(provider: Provider, account: &str, plan: Option<&str>) -> String {
    if provider != Provider::Codex { return account.to_string(); }
    let mut parts = account.split('\u{1f}');
    match (parts.next(), parts.next(), parts.next(), parts.next()) {
        (Some(email), Some(kind), Some(""), None) if Some(kind) == crate::model::codex_account_kind(plan) => email.to_string(),
        _ => account.to_string(),
    }
}

/// The provider already verified this pair on the same successful quota read.
/// Presentation changes do not change ownership, and legacy display IDs cannot match.
pub(crate) fn claude_series_key(owner: crate::activity::ClaudeOwner<'_>) -> String {
    format!("claude-owner-v1:{}:{}{}", owner.account.len(), owner.account.to_ascii_lowercase(), owner.organization.to_ascii_lowercase())
}

pub(crate) fn codex_planning_key(id: &str, kind: Option<&str>, plan: Option<&str>) -> Option<String> {
    let kind = kind.filter(|kind| Some(*kind) == crate::model::codex_account_kind(plan))?;
    (!kind.is_empty()).then(|| id.to_string())
}

impl BurnHistory {
    fn path() -> PathBuf { app_data_dir().join("burn-history.json") }

    pub fn load() -> BurnHistory {
        Self::load_at(&Self::path()).unwrap_or_default()
    }

    fn load_at(path: &Path) -> std::io::Result<Self> {
        let file = match std::fs::File::open(path) {
            Ok(file) => file,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(Self::default()),
            Err(error) => return Err(error),
        };
        let len = file.metadata()?.len();
        if len > MAX_BYTES as u64 { return Err(invalid_cache()); }
        let mut bytes = Vec::with_capacity((len as usize).saturating_add(1));
        file.take((MAX_BYTES + 1) as u64).read_to_end(&mut bytes)?;
        if bytes.len() > MAX_BYTES { return Err(invalid_cache()); }
        serde_json::from_slice(&bytes).map_err(|_| invalid_cache())
    }

    pub(crate) fn save(&self) -> std::io::Result<()> { self.save_at(&Self::path()) }

    fn save_at(&self, path: &Path) -> std::io::Result<()> {
        let _lock = crate::quota_accounts::CacheLock::acquire(path)?;
        let mut merged = Self::load_at(path)?;
        for (provider, windows) in &self.samples {
            let target = merged.samples.entry(provider.clone()).or_default();
            for (id, samples) in windows {
                target.entry(id.clone()).or_default().extend(samples.iter().cloned());
            }
        }
        merged.prune_and_dedup();
        let data = serde_json::to_vec(&merged).map_err(|_| invalid_cache())?;
        if data.len() > MAX_BYTES { return Err(invalid_cache()); }
        atomic_write(path, &data)
    }

    fn prune_and_dedup(&mut self) {
        for windows in self.samples.values_mut() {
            for list in windows.values_mut() {
                list.sort_by(sample_order);
                list.dedup();
                if let Some(last) = list.last() {
                    let cutoff = last.time - KEEP_SECONDS;
                    list.retain(|sample| sample.time > cutoff);
                }
            }
        }
    }

    /// Records every window of a successful read; any change is stored immediately.
    pub fn record(&mut self, provider: Provider, report: &UsageReport, at: f64) {
        if report.quota_unconfirmed || report.quota_source.is_some() || report.source_device.is_some() || report.source_unavailable { return; }
        let at = report.observed_at.unwrap_or(at);
        if !at.is_finite() { return; }
        let identity = crate::model::quota_account_id(provider, report.quota_identity.as_ref(),
            report.account.as_deref(), report.account_type.as_deref(), report.workspace.as_deref());
        let claude_owner = (provider == Provider::Claude).then(||
            crate::activity::ClaudeOwner::new(report.account_uuid.as_deref(), report.organization_uuid.as_deref())).flatten();
        let account = claude_owner.map(claude_series_key).or_else(|| identity
            .map(|id| series_account(provider, &id, report.plan.as_deref())));
        // Preserve old anonymous samples as separate evidence; new unidentified reads
        // cannot add observations to any owned (or anonymous) account cadence.
        if crate::model::uses_typed_quota(provider) && account.is_none() { return; }
        let windows = self.samples.entry(provider.id().to_string()).or_default();
        for entry in &report.entries {
            let Some(used) = entry.window.used.filter(|u| u.is_finite() && *u >= 0.0) else { continue };
            let reported_used = entry.window.reported_used.or(Some(used)).filter(|u| u.is_finite() && *u >= 0.0);
            let list = windows.entry(entry.id.clone()).or_default();
            // Accounts take turns in one list, so compare with this account's own last reading.
            if let Some(last) = list.iter().rev().find(|last| last.account == account) {
                if last.used == used && same_reset(last.resets_at, entry.window.resets_at)
                    && last.reported_used == reported_used
                    && last.available_resets == report.available_reset_count && last.plan == report.plan
                    && last.duration_min == entry.window.duration_min && at - last.time < UNCHANGED_EVERY {
                    continue;
                }
            }
            list.push(Sample { time: at, used, reported_used, resets_at: entry.window.resets_at, account: account.clone(),
                available_resets: report.available_reset_count, plan: report.plan.clone(), duration_min: entry.window.duration_min });
            list.retain(|s| at - s.time < KEEP_SECONDS);
            self.revision = self.revision.wrapping_add(1);
        }
        windows.retain(|_, list| !list.is_empty());
    }

    /// Samples of the current instance of a window (same reset time, within 90 s).
    pub fn current(&self, provider: Provider, entry: &Entry) -> Vec<Sample> {
        let Some(list) = self.samples.get(provider.id()).and_then(|w| w.get(&entry.id)) else {
            return Vec::new();
        };
        match entry.window.resets_at {
            Some(reset) => list.iter().filter(|s| s.resets_at.map(|r| (r - reset).abs() < 90.0).unwrap_or(false)).cloned().collect(),
            None => list.last().cloned().into_iter().collect(),
        }
    }

    pub fn verified<'a>(&'a self, provider: Provider, entry: &Entry, account: Option<&str>, plan: Option<&str>) -> Vec<&'a Sample> {
        let Some(account) = account.filter(|id| !id.trim().is_empty()) else { return vec![] };
        let account = series_account(provider, account, plan);
        let account = account.as_str();
        self.samples.get(provider.id()).and_then(|windows| windows.get(&entry.id)).into_iter().flatten()
            .filter(|s| s.account.as_deref() == Some(account) && s.plan.as_deref() == plan && s.duration_min == entry.window.duration_min)
            .collect()
    }

    /// Raw evidence for hourly cadence. Retain reset and invalid-reading boundaries;
    /// the renderer only integrates consecutive points from one window instance.
    /// A plan/duration change ends the current evidence run even if the old plan returns.
    fn planning_samples(&self, provider: Provider, entry: &Entry, key: &str,
                                  plan: Option<&str>, observed: f64) -> Vec<(f64, f64, Option<f64>)> {
        let Some(plan) = plan.filter(|plan| !plan.trim().is_empty()) else { return vec![] };
        let account = series_account(provider, key, Some(plan));
        let mut owned: Vec<_> = self.samples.get(provider.id()).and_then(|windows| windows.get(&entry.id))
            .into_iter().flatten().filter(|sample| sample.account.as_deref() == Some(&account)
                && sample.time.is_finite() && sample.time <= observed && observed - sample.time < KEEP_SECONDS)
            .collect();
        owned.sort_by(|a, b| sample_order(a, b));
        // Codex's legacy file has one email namespace for both classes. A different
        // known class is another account; an unclassified plan remains a boundary.
        let kind = (provider == Provider::Codex).then(|| crate::model::codex_account_kind(Some(plan))).flatten();
        owned.retain(|sample| !kind.zip(crate::model::codex_account_kind(sample.plan.as_deref()))
            .is_some_and(|(expected, actual)| expected != actual));
        let mut samples: Vec<_> = owned.into_iter().rev().take_while(|sample|
            sample.plan.as_deref() == Some(plan) && sample.duration_min == entry.window.duration_min)
            .map(|sample| (sample.time, sample.used, sample.resets_at)).collect();
        samples.reverse();
        samples.dedup();
        samples
    }

    /// Covered usage deltas from exact-owned, contiguous intervals. Segments may
    /// cover distinct windows; no single interval crosses a reset or correction.
    pub(crate) fn cadence_hours(&self, provider: Provider, entry: &Entry, key: &str,
                                plan: Option<&str>, observed: f64) -> Vec<(f64, f64, f64)> {
        let samples = self.planning_samples(provider, entry, key, plan, observed);
        let mut hours = BTreeMap::<i64, (f64, f64)>::new();
        let mut anchor: Option<f64> = None;
        for (i, pair) in samples.windows(2).enumerate() {
            let [(a, used_a, reset_a), (b, used_b, reset_b)] = pair else { continue; };
            let duplicate = i.checked_sub(1).is_some_and(|j| samples[j].0 == *a)
                || samples.get(i + 2).is_some_and(|sample| sample.0 == *b);
            let gap = b - a;
            let change = used_b - used_a;
            let valid = |time: f64, used: f64, reset: f64| reset.is_finite() && time < reset
                && entry.window.duration_min.map_or(true, |min| min > 0 && time >= reset - min as f64 * 60.0 - 1.0)
                && (0.0..=100.0).contains(&used);
            let same_run = reset_a.zip(*reset_b).is_some_and(|(ra, rb)| {
                let first = *anchor.get_or_insert(ra);
                !duplicate && (ra - rb).abs() <= 1.0 && (first - rb).abs() <= 1.0
                    && valid(*a, *used_a, ra) && valid(*b, *used_b, rb) && change >= 0.0
            });
            if !same_run { anchor = *reset_b; continue; }
            if !(60.0..=3600.0).contains(&gap) { continue; }
            let mut cursor = *a;
            while cursor < *b {
                let hour = (cursor / 3600.0).floor() as i64;
                let end = b.min((hour + 1) as f64 * 3600.0);
                if end <= cursor { break; }
                let seconds = end - cursor;
                let totals = hours.entry(hour).or_default();
                totals.0 += change * seconds / gap;
                totals.1 += seconds;
                cursor = end;
            }
        }
        hours.into_iter().filter_map(|(hour, (points, covered))| {
            let start = hour as f64 * 3600.0;
            (start + 3600.0 <= observed && (900.0..=3600.0).contains(&covered)
                && (0.0..=100.0).contains(&(points * 3600.0 / covered))).then_some((start, points, covered))
        }).collect()
    }

    /// Display-only cumulative weekly observations. An early refill preserves consumed points;
    /// a new reported week after the prior deadline begins at zero. Never mix account identities.
    pub fn weekly(&self, provider: Provider, entry: &Entry, account: Option<&str>, plan: Option<&str>, now: f64) -> Option<WeeklySeries> {
        if entry.window.duration_min != Some(10_080) { return None; }
        let list = self.verified(provider, entry, account, plan);
        let mut result: Option<WeeklySeries> = None;
        let mut previous: Option<&Sample> = None;
        let mut offset = 0.0;
        for sample in list.into_iter().filter(|s| s.time.is_finite()
            && s.time <= now && s.used.is_finite() && s.used >= 0.0) {
            let used = sample.display_used();
            let Some(end) = sample.resets_at.filter(|r| r.is_finite() && *r > sample.time) else { continue };
            if result.as_ref().map_or(true, |week| sample.time >= week.end) {
                let start = end - 7.0 * 86_400.0;
                result = Some(WeeklySeries { start, end, used, capacity: 100.0, capacity_inferred: false,
                    samples: vec![], resets: vec![], partial: sample.time - start > 600.0 });
                previous = None;
                offset = 0.0;
            }
            let week = result.as_mut().unwrap();
            if let Some(before) = previous {
                let before_used = before.display_used();
                let credit_changed = before.available_resets.zip(sample.available_resets).is_some_and(|(a, b)| b < a);
                // A redeemed credit may affect another window; require an observed weekly drop.
                let banked = credit_changed && used < before_used;
                if banked {
                    offset += before_used;
                    week.resets.push((sample.time, "Banked reset observed between readings".into()));
                    week.partial = true;
                } else if used < before_used {
                    // A global refill or a provider correction has no authoritative event here.
                    // Preserve the observed total rather than inventing spend between polls.
                    offset += before_used - used;
                    week.resets.push((sample.time, "Usage dropped; reset or correction inferred between readings".into()));
                    week.capacity_inferred = true;
                    week.partial = true;
                }
                if credit_changed && !banked {
                    week.resets.push((sample.time, "Reset credit redeemed; no weekly refill observed".into()));
                    week.partial = true;
                }
            }
            // A newly reported future deadline supersedes the previous schedule; changing that
            // date early does not erase the week's observed consumption.
            week.end = end;
            week.used = offset + used;
            week.capacity = offset + 100.0;
            week.samples.push((sample.time, week.used));
            previous = Some(sample);
        }
        result.filter(|week| week.end > now)
    }

}

fn same_reset(a: Option<f64>, b: Option<f64>) -> bool {
    a == b || a.zip(b).is_some_and(|(a, b)| (a - b).abs() < RESET_JITTER)
}

fn invalid_cache() -> std::io::Error {
    std::io::Error::new(std::io::ErrorKind::InvalidData, "Saved quota history is invalid or exceeds its storage limit")
}

fn optional_number_order(a: Option<f64>, b: Option<f64>) -> Ordering {
    match (a, b) {
        (Some(a), Some(b)) if a == b => Ordering::Equal,
        (Some(a), Some(b)) => a.total_cmp(&b),
        (None, Some(_)) => Ordering::Less,
        (Some(_), None) => Ordering::Greater,
        (None, None) => Ordering::Equal,
    }
}

pub(crate) fn sample_order(a: &Sample, b: &Sample) -> Ordering {
    optional_number_order(Some(a.time), Some(b.time))
        .then_with(|| a.account.cmp(&b.account))
        .then_with(|| a.plan.cmp(&b.plan))
        .then_with(|| a.duration_min.cmp(&b.duration_min))
        .then_with(|| optional_number_order(a.resets_at, b.resets_at))
        .then_with(|| optional_number_order(Some(a.used), Some(b.used)))
        .then_with(|| optional_number_order(a.reported_used, b.reported_used))
        .then_with(|| a.available_resets.cmp(&b.available_resets))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::Window;

    fn report(used: f64, reset: f64) -> UsageReport {
        UsageReport {
            entries: vec![Entry { id: "codex/secondary".into(), bucket_id: "codex".into(), bucket_name: "Codex".into(), window: Window::new(Some(used), Some(10_080), Some(reset), None) }],
            ..Default::default()
        }
    }

    #[test]
    fn desktop_fallback_never_adds_api_burn_history_even_when_repolled() {
        let mut history = BurnHistory::default();
        let fallback = UsageReport { observed_at: Some(1_000.0), quota_source: Some("claude_desktop".into()), ..report(5.0, 1_000_000.0) };
        history.record(Provider::Claude, &fallback, 2_000.0);
        history.record(Provider::Claude, &fallback, 4_000.0);
        assert!(history.samples.is_empty());
        history.record(Provider::Claude, &UsageReport { observed_at: Some(4_001.0), quota_source: None, ..fallback }, 4_002.0);
        assert_eq!(history.samples["claude"]["codex/secondary"].len(), 1);
        assert_eq!(history.samples["claude"]["codex/secondary"][0].time, 4_001.0);
    }

    #[test]
    fn independent_writers_merge_exact_samples_once_and_refuse_a_malformed_file() {
        let root = std::env::temp_dir().join(format!("meter-burn-{}", uuid::Uuid::new_v4()));
        let path = root.join("burn-history.json");
        let mut gui = BurnHistory::load_at(&path).unwrap();
        let mut cli = BurnHistory::load_at(&path).unwrap();
        let mut usage = report(40.0, 200_000.0);
        usage.entries[0].id = "cursor/plan".into();
        let a = crate::model::QuotaIdentity::Cursor("issuer-a|suffix".into());
        let b = crate::model::QuotaIdentity::Cursor("issuer-b|suffix".into());
        usage.quota_identity = Some(a.clone());
        gui.record(Provider::Cursor, &usage, 1100.0);
        cli.record(Provider::Cursor, &usage, 1100.0);
        usage.quota_identity = Some(b.clone());
        cli.record(Provider::Cursor, &usage, 1200.0);
        gui.save_at(&path).unwrap();
        cli.save_at(&path).unwrap();
        gui.save_at(&path).unwrap();
        let loaded = BurnHistory::load_at(&path).unwrap();
        for identity in [a, b] {
            assert_eq!(loaded.verified(Provider::Cursor, &usage.entries[0], Some(&identity.key()), None).len(), 1);
        }
        std::fs::write(&path, b"invalid burn history").unwrap();
        assert!(gui.save_at(&path).is_err());
        assert_eq!(std::fs::read(&path).unwrap(), b"invalid burn history");
        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn typed_cursor_burn_is_case_sensitive_and_never_claims_anonymous_history() {
        let mut history = BurnHistory::default();
        let mut usage = report(40.0, 200_000.0);
        usage.entries[0].id = "cursor/plan".into();
        usage.plan = Some("Fixture".into());
        let ids = ["Alpha|same-suffix", "alpha|same-suffix", "Beta|same-suffix"].map(|s|
            crate::model::QuotaIdentity::Cursor(s.into()));
        let entry = usage.entries[0].clone();
        history.samples.insert("cursor".into(), BTreeMap::from([(entry.id.clone(), vec![
            Sample { time: 900.0, used: 95.0, reported_used: None, resets_at: entry.window.resets_at, account: None,
                available_resets: None, plan: usage.plan.clone(), duration_min: entry.window.duration_min },
        ])]));
        history.record(Provider::Cursor, &usage, 1000.0);
        for (i, identity) in ids.iter().enumerate() {
            usage.quota_identity = Some(identity.clone());
            usage.entries[0].window.used = Some(40.0 + i as f64);
            history.record(Provider::Cursor, &usage, 1100.0 + i as f64);
        }
        assert_eq!(history.samples["cursor"]["cursor/plan"].len(), 4);
        for (i, identity) in ids.iter().enumerate() {
            let samples = history.verified(Provider::Cursor, &entry, Some(&identity.key()), usage.plan.as_deref());
            assert_eq!(samples.iter().map(|sample| sample.used).collect::<Vec<_>>(), [40.0 + i as f64]);
        }
        assert!(history.verified(Provider::Cursor, &entry, None, usage.plan.as_deref()).is_empty());
    }

    #[test]
    fn cadence_tracks_only_the_current_exact_owner_plan_and_duration_across_disjoint_resets() {
        let mut history = BurnHistory::default();
        let mut usage = report(40.0, 28_800.0);
        usage.entries[0].id = "claude/session".into();
        usage.entries[0].window.duration_min = Some(300);
        usage.plan = Some("Fixture".into());
        usage.account = Some("same@example.com".into());
        let provider = Provider::Claude;
        history.record(provider, &usage, 10_801.0); // older display-only sample
        usage.account_uuid = Some("Account".into());
        usage.organization_uuid = Some("A".into());
        let key = claude_series_key(crate::activity::ClaudeOwner::new(Some("account"), Some("a")).unwrap());
        history.record(provider, &usage, 14_400.0);
        usage.organization_uuid = Some("B".into());
        usage.entries[0].window.used = Some(90.0);
        history.record(provider, &usage, 15_000.0);
        usage.organization_uuid = Some("a".into());
        usage.account = Some("renamed@example.com".into());
        usage.entries[0].window.used = Some(42.0);
        history.record(provider, &usage, 18_000.0);
        usage.entries[0].window.used = Some(44.0);
        usage.entries[0].window.resets_at = Some(36_000.0);
        history.record(provider, &usage, 19_800.0);
        usage.entries[0].window.used = Some(46.0);
        history.record(provider, &usage, 21_600.0);
        let entry = usage.entries[0].clone();
        assert_eq!(history.cadence_hours(provider, &entry, &key, Some("Fixture"), 21_600.0),
            [(14_400.0, 2.0, 3600.0), (18_000.0, 2.0, 1800.0)], "a rising interval across a changed deadline is still a gap");
        assert_eq!(history.samples["claude"]["claude/session"].len(), 6, "legacy archive stays intact");

        usage.plan = Some("Other".into());
        history.record(provider, &usage, 25_200.0);
        usage.plan = Some("Fixture".into());
        history.record(provider, &usage, 28_800.0);
        assert!(history.cadence_hours(provider, &entry, &key, Some("Fixture"), 28_800.0).is_empty());
        usage.entries[0].window.duration_min = Some(360);
        history.record(provider, &usage, 30_600.0);
        usage.entries[0].window.duration_min = Some(300);
        history.record(provider, &usage, 32_400.0);
        assert!(history.cadence_hours(provider, &entry, &key, Some("Fixture"), 32_400.0).is_empty());
    }

    #[test]
    fn codex_plan_class_keeps_history_recorded_under_the_email_only_id() {
        let mut history = BurnHistory::default();
        let legacy = UsageReport { account: Some("a@example.com".into()), plan: Some("Plus".into()), ..report(30.0, 1_000_000.0) };
        history.record(Provider::Codex, &legacy, 400_000.0);
        let classified = UsageReport { account_type: Some("personal".into()), ..legacy.clone() };
        let id = crate::activity::account_id("a@example.com", Some("personal"), None);
        assert_eq!(history.verified(Provider::Codex, &classified.entries[0], Some(&id), Some("Plus")).len(), 1,
            "samples from before plan classes still match the personal login");
        assert!(history.verified(Provider::Codex, &classified.entries[0], Some(&id), Some("Team")).is_empty(),
            "a workspace plan never reads the personal login's samples");
        let team = UsageReport { account_type: Some("workspace".into()), plan: Some("Team".into()), ..report(70.0, 1_000_000.0) };
        history.record(Provider::Codex, &UsageReport { account: Some("a@example.com".into()), ..team }, 410_000.0);
        let team_id = crate::activity::account_id("a@example.com", Some("workspace"), None);
        let samples = history.verified(Provider::Codex, &classified.entries[0], Some(&team_id), Some("Team"));
        assert_eq!(samples.iter().map(|s| s.used).collect::<Vec<_>>(), vec![70.0]);
        let claude = crate::activity::account_id("a@example.com", Some("personal"), None);
        assert_eq!(series_account(Provider::Claude, &claude, Some("Plus")), claude, "other providers keep their full ID");
    }

    #[test]
    fn weekly_usage_carries_early_refills_and_restarts_only_after_deadline() {
        let mut history = BurnHistory::default();
        let end = 1_000_000.0;
        let make = |used, reset, credits| UsageReport { account: Some("a@example.com".into()), available_reset_count: Some(credits), ..report(used, reset) };
        history.record(Provider::Codex, &make(70.0, end, 3), 410_000.0);
        history.record(Provider::Codex, &make(5.0, end, 2), 420_000.0);
        history.record(Provider::Codex, &make(40.0, end, 2), 430_000.0);
        let current = make(40.0, end, 2);
        let id = crate::activity::account_id("a@example.com", None, None);
        let week = history.weekly(Provider::Codex, &current.entries[0], Some(&id), None, 430_001.0).unwrap();
        assert_eq!((week.used, week.capacity), (110.0, 170.0));
        assert!(!week.capacity_inferred);
        assert_eq!(week.resets.len(), 1);
        assert!(history.weekly(Provider::Codex, &current.entries[0], Some("other"), None, 430_001.0).is_none());
        // An unlabelled global refill preserves observed use and updates a future schedule.
        history.record(Provider::Codex, &make(0.0, end + 100_000.0, 2), 440_000.0);
        history.record(Provider::Codex, &make(20.0, end + 100_000.0, 2), end + 60.0);
        let week = history.weekly(Provider::Codex, &current.entries[0], Some(&id), None, end + 61.0).unwrap();
        assert_eq!((week.used, week.capacity, week.end), (130.0, 210.0, end + 100_000.0));
        assert!(week.capacity_inferred, "a drop with no reset-credit evidence must not claim a confirmed allowance");
        let next = make(4.0, end + 100_000.0 + 604_800.0, 2);
        history.record(Provider::Codex, &next, end + 100_060.0);
        let week = history.weekly(Provider::Codex, &next.entries[0], Some(&id), None, end + 100_061.0).unwrap();
        assert_eq!((week.used, week.capacity, week.resets.len()), (4.0, 100.0, 0));
    }

    #[test]
    fn overage_is_retained_without_expanding_quota_headroom_or_claiming_legacy_identity() {
        let mut history = BurnHistory::default();
        let report = report(135.0, 1_000_000.0);
        assert_eq!(report.entries[0].window.used, Some(100.0));
        assert_eq!(report.entries[0].window.reported_used, Some(135.0));
        history.record(Provider::Codex, &report, 500_000.0);
        assert_eq!(history.current(Provider::Codex, &report.entries[0])[0].used, 100.0);
        assert_eq!(history.current(Provider::Codex, &report.entries[0])[0].display_used(), 135.0);
        assert!(history.weekly(Provider::Codex, &report.entries[0], Some("a"), None, 500_001.0).is_none());
        let old: Sample = serde_json::from_str(r#"{"time":500000,"used":40,"resets_at":1000000}"#).unwrap();
        assert!(old.account.is_none());
    }

    #[test]
    fn idle_accounts_are_thinned_separately_and_reset_jitter_is_not_a_change() {
        let mut history = BurnHistory::default();
        let read = |name: &str, plan: &str, used: f64, reset: f64| UsageReport {
            account: Some(format!("{name}@example.com")), plan: Some(plan.into()), ..report(used, reset) };
        let start = 1_000_000.0;
        // Two idle accounts read every 100 s for a day, one with a reset time that varies slightly.
        for i in 0..864 {
            let at = start + i as f64 * 100.0;
            history.record(Provider::Codex, &read("a", "Pro", 10.0, 2_000_000.0 + (i % 5) as f64), at);
            history.record(Provider::Codex, &read("b", "Pro", 30.0, 2_100_000.0), at + 1.0);
        }
        assert_eq!(history.samples["codex"]["codex/secondary"].len(), 96, "one unchanged reading per account every half hour");
        let at = start + 86_300.0;
        for changed in [read("a", "Pro", 11.0, 2_000_000.0), read("a", "Plus", 11.0, 2_000_000.0), read("a", "Plus", 11.0, 2_604_800.0)] {
            let before = history.samples["codex"]["codex/secondary"].len();
            history.record(Provider::Codex, &changed, at);
            assert_eq!(history.samples["codex"]["codex/secondary"].len(), before + 1, "a real change is stored at once");
        }
        // A plan that changes back is a change too, although an older reading looks the same.
        let mut history = BurnHistory::default();
        for (i, plan) in ["Pro", "Plus", "Pro", "Pro"].into_iter().enumerate() {
            history.record(Provider::Codex, &read("a", plan, 10.0, 2_000_000.0), start + i as f64 * 300.0);
        }
        assert_eq!(history.samples["codex"]["codex/secondary"].iter().map(|s| s.plan.as_deref()).collect::<Vec<_>>(), [Some("Pro"), Some("Plus"), Some("Pro")]);
    }

    #[test]
    fn unchanged_readings_are_thinned_and_windows_separated() {
        let mut history = BurnHistory::default();
        history.record(Provider::Codex, &report(10.0, 100_000.0), 1_000.0);
        history.record(Provider::Codex, &report(10.0, 100_000.0), 1_100.0);
        history.record(Provider::Codex, &report(10.0, 100_000.0), 1_000.0 + UNCHANGED_EVERY);
        history.record(Provider::Codex, &report(12.0, 100_000.0), 3_000.0);
        // A new window (different reset) is a different instance.
        history.record(Provider::Codex, &report(1.0, 700_000.0), 4_000.0);
        let entry = &report(0.0, 100_000.0).entries[0];
        let current = history.current(Provider::Codex, entry);
        assert_eq!(current.iter().map(|s| s.used).collect::<Vec<_>>(), [10.0, 10.0, 12.0]);
        // Readings older than 8 days are dropped on the next record.
        history.record(Provider::Codex, &report(2.0, 700_000.0), 4_000.0 + KEEP_SECONDS + 1.0);
        assert!(history.current(Provider::Codex, entry).is_empty());
    }
}
