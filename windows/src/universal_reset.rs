//! Universal reset announcements from claude-resets.com and local reset projections.
//!
//! A reset the provider announced for every account: a claude-resets.com event of kind "reset"
//! whose scope is everyone (absent or "all") and that is not a banked reset.
//! Rolls windows over without a connection: a passed reset time, or a universal reset announced
//! after the last read, shows as an unused window that starts on next use. The provider's reading
//! itself is never changed, so routing, alerts, history and caches keep using observed data.

use crate::model::{Entry, Provider, UsageReport, Window};
use crate::util::{app_data_dir, atomic_write, parse_timestamp, reset_date};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::BTreeMap;
use std::path::PathBuf;

/// A reset the provider announced for every account: a claude-resets.com event of kind "reset"
/// whose scope is everyone (absent or "all") and that is not a banked reset.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct UniversalReset {
    pub id: String,
    pub provider: Provider,
    pub date: f64,
    pub note: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub url: Option<String>,
}

impl UniversalReset {
    /// How long an announcement can still roll a meter whose last read predates it (14 days).
    pub const HORIZON: f64 = 14.0 * 86_400.0;

    pub fn parse(data: &[u8], now: f64) -> Vec<UniversalReset> {
        let Ok(root) = serde_json::from_slice::<Value>(data) else {
            return Vec::new();
        };
        let Some(providers) = root.get("providers").and_then(Value::as_object) else {
            return Vec::new();
        };
        let mut resets = Vec::new();
        for (key, provider) in [("claude", Provider::Claude), ("codex", Provider::Codex)] {
            let Some(feed) = providers.get(key) else { continue };
            let events = feed.get("events").and_then(Value::as_array);
            for event in events.into_iter().flatten() {
                if let Some(reset) = Self::universal(event, provider, now) {
                    resets.push(reset);
                }
            }
        }
        resets.sort_by(|a, b| b.date.partial_cmp(&a.date).unwrap_or(std::cmp::Ordering::Equal));
        resets
    }

    fn universal(event: &Value, provider: Provider, now: f64) -> Option<UniversalReset> {
        let kind = event.get("kind").and_then(Value::as_str)?;
        if kind != "reset" {
            return None;
        }
        if event.get("resetType").and_then(Value::as_str) == Some("banked") {
            return None;
        }
        let scope = event.get("scope").and_then(Value::as_str);
        if !(scope.is_none() || scope == Some("all")) {
            return None;
        }
        let id = event.get("id").and_then(Value::as_str)?.to_string();
        let time = event.get("date").and_then(parse_timestamp)?;
        let age = now - time;
        if age < 0.0 || age > Self::HORIZON {
            return None;
        }
        let note = clean_note(event.get("note").and_then(Value::as_str).unwrap_or(""));
        let url = event
            .get("url")
            .and_then(Value::as_str)
            .filter(|u| !u.is_empty())
            .map(str::to_string);
        Some(UniversalReset {
            id,
            provider,
            date: time,
            note,
            url,
        })
    }
}

fn clean_note(text: &str) -> String {
    let stripped = text
        .split_whitespace()
        .filter(|w| !(w.starts_with("http://") || w.starts_with("https://")))
        .collect::<Vec<_>>()
        .join(" ");
    let trimmed = stripped.trim();
    if trimmed.chars().count() > 140 {
        trimmed.chars().take(137).collect::<String>() + "…"
    } else {
        trimmed.to_string()
    }
}

/// Why a meter shows a window as reset before a read has confirmed it.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub enum AssumedReset {
    /// The window's own reported reset time passed.
    Scheduled(f64),
    /// The provider announced a reset for everyone after the last read.
    Announced(UniversalReset),
}

impl AssumedReset {
    pub fn date(&self) -> f64 {
        match self {
            AssumedReset::Scheduled(d) => *d,
            AssumedReset::Announced(r) => r.date,
        }
    }

    /// One line that says the meter was reset locally and has not been read since.
    pub fn summary(&self) -> String {
        let time = reset_date(self.date());
        match self {
            AssumedReset::Scheduled(_) => format!("Reset {time} · not read since"),
            AssumedReset::Announced(reset) => {
                format!("{} reset for everyone {time} · not read since", reset.provider.name())
            }
        }
    }
}

/// Rolls windows over without a connection: a passed reset time, or a universal reset announced
/// after the last read, shows as an unused window that starts on next use. The provider's reading
/// itself is never changed, so routing, alerts, history and caches keep using observed data.
pub struct ResetProjection;

impl ResetProjection {
    pub fn apply(
        report: &UsageReport,
        observed_at: Option<f64>,
        announced: Option<&UniversalReset>,
        now: f64,
    ) -> (UsageReport, BTreeMap<String, AssumedReset>) {
        let retained = report.announced_reset_at.filter(|date| date.is_finite() && *date <= now)
            .map(|date| UniversalReset { id: "retained-announcement".into(), provider: report.entries.first()
                .and_then(|entry| crate::model::Provider::from_id(&entry.bucket_id)).unwrap_or(Provider::Claude),
                date, note: String::new(), url: None });
        let announced = match (announced, retained.as_ref()) {
            (Some(feed), Some(saved)) => Some(if feed.date >= saved.date { feed } else { saved }),
            (feed, saved) => feed.or(saved),
        };
        let after_read = announced.filter(|reset| {
            observed_at.map_or(false, |obs| reset.date > obs) && reset.date <= now
        });
        let mut assumed = BTreeMap::new();
        let mut shown = report.clone();
        shown.entries = report
            .entries
            .iter()
            .map(|entry| {
                if let Some(reason) = Self::reason(&entry.window, observed_at, after_read, now) {
                    assumed.insert(entry.id.clone(), reason);
                    let window = Window::new(
                        Some(0.0),
                        entry.window.duration_min,
                        None,
                        entry.window.period_name.clone(),
                    );
                    Entry {
                        id: entry.id.clone(),
                        bucket_id: entry.bucket_id.clone(),
                        bucket_name: entry.bucket_name.clone(),
                        window,
                    }
                } else {
                    entry.clone()
                }
            })
            .collect();
        (shown, assumed)
    }

    /// Only a known reading taken before the reset can be rolled over. One taken at or after its own
    /// reset time (the provider still sent the old window, or this clock runs ahead) stays as read,
    /// unconfirmed, and an unknown percentage stays unknown.
    fn reason(window: &Window, observed_at: Option<f64>, announced: Option<&UniversalReset>, now: f64) -> Option<AssumedReset> {
        window.used?;
        if let Some(reset) = announced {
            return Some(AssumedReset::Announced(reset.clone()));
        }
        if let Some(resets_at) = window.resets_at {
            if resets_at <= now && observed_at.is_some_and(|at| at < resets_at) {
                return Some(AssumedReset::Scheduled(resets_at));
            }
        }
        None
    }
}

pub fn cache_path() -> PathBuf {
    app_data_dir().join("universal-resets.json")
}

pub fn load_cached_resets(now: f64) -> Vec<UniversalReset> {
    let path = cache_path();
    let Ok(data) = std::fs::read(&path) else {
        return Vec::new();
    };
    let Ok(list) = serde_json::from_slice::<Vec<UniversalReset>>(&data) else {
        return Vec::new();
    };
    list.into_iter().filter(|r| now - r.date <= UniversalReset::HORIZON).collect()
}

pub fn save_cached_resets(resets: &[UniversalReset]) {
    if let Ok(data) = serde_json::to_vec_pretty(resets) {
        let _ = atomic_write(&cache_path(), &data);
    }
}

/// A Windows notification for a reset announced for everyone, sent once per announcement.
#[derive(Clone, Debug, PartialEq)]
pub struct ResetAlert {
    pub key: String,
    pub title: String,
    pub body: String,
}

impl ResetAlert {
    /// Announcements older than this no longer notify (macOS uses the same 6 hours).
    pub const FRESH: f64 = 6.0 * 3_600.0;
    /// Sent keys are kept this long so a restart never repeats a notification.
    const KEEP: f64 = 30.0 * 86_400.0;

    /// The notifications due for `resets` among the `enabled` providers. Records each in `sent`, so
    /// an announcement made while AI Meter was closed still notifies once, and only once.
    pub fn due(resets: &[UniversalReset], enabled: &[Provider], sent: &mut BTreeMap<String, f64>, now: f64) -> Vec<ResetAlert> {
        let mut alerts = Vec::new();
        for reset in resets {
            let age = now - reset.date;
            if !enabled.contains(&reset.provider) || !(0.0..Self::FRESH).contains(&age) {
                continue;
            }
            let key = format!("universal|{}|{}", reset.provider.id(), reset.id);
            if sent.contains_key(&key) {
                continue;
            }
            sent.insert(key.clone(), now);
            let body = if reset.note.is_empty() {
                "Meters show the reset until AI Meter reads usage again.".to_string()
            } else {
                reset.note.clone()
            };
            alerts.push(ResetAlert { key, title: format!("{} limits reset for everyone", reset.provider.name()), body });
        }
        sent.retain(|_, at| now - *at < Self::KEEP);
        alerts
    }
}

pub fn alerts_sent_path() -> PathBuf {
    app_data_dir().join("alerts-sent.json")
}

pub fn load_alerts_sent() -> BTreeMap<String, f64> {
    std::fs::read(alerts_sent_path()).ok().and_then(|d| serde_json::from_slice(&d).ok()).unwrap_or_default()
}

pub fn save_alerts_sent(sent: &BTreeMap<String, f64>) {
    if let Ok(data) = serde_json::to_vec_pretty(sent) {
        let _ = atomic_write(&alerts_sent_path(), &data);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn reset(provider: Provider, id: &str, date: f64, note: &str) -> UniversalReset {
        UniversalReset { id: id.into(), provider, date, note: note.into(), url: None }
    }

    #[test]
    fn reset_alerts_fire_once_for_fresh_enabled_announcements() {
        let now = 1_800_000_000.0;
        let resets = vec![
            reset(Provider::Codex, "c1", now - 600.0, ""),
            reset(Provider::Claude, "a1", now - 600.0, "Weekly limits reset"),
            reset(Provider::Codex, "old", now - ResetAlert::FRESH - 1.0, ""),
            reset(Provider::Codex, "future", now + 3_600.0, ""),
        ];
        let mut sent = BTreeMap::from([("universal|codex|stale".to_string(), now - 31.0 * 86_400.0)]);
        let alerts = ResetAlert::due(&resets, &[Provider::Codex], &mut sent, now);
        assert_eq!(alerts.len(), 1);
        assert_eq!(alerts[0].key, "universal|codex|c1");
        assert_eq!(alerts[0].title, "Codex limits reset for everyone");
        assert_eq!(alerts[0].body, "Meters show the reset until AI Meter reads usage again.");
        assert_eq!(sent.keys().collect::<Vec<_>>(), vec!["universal|codex|c1"]);

        // The next feed read (or a restart with the saved keys) does not repeat it.
        assert!(ResetAlert::due(&resets, &[Provider::Codex], &mut sent, now + 900.0).is_empty());
        let claude = ResetAlert::due(&resets, &[Provider::Codex, Provider::Claude], &mut sent, now + 900.0);
        assert_eq!(claude.len(), 1);
        assert_eq!(claude[0].body, "Weekly limits reset");
    }

    #[test]
    fn parse_feed_and_filter_resets() {
        let feed = br#"{
          "providers": {
            "claude": {
              "events": [
                {"id": "1", "kind": "reset", "date": "2026-09-26T20:00:00Z", "note": "Reset all accounts https://x.com/post"}
              ]
            },
            "codex": {
              "events": [
                {"id": "2", "kind": "reset", "date": "2026-09-26T19:00:00Z", "note": "Reset everyone"},
                {"id": "3", "kind": "reset", "resetType": "banked", "date": "2026-09-26T21:00:00Z", "note": "Banked"}
              ]
            }
          }
        }"#;
        let now = 1_790_454_000.0;
        let resets = UniversalReset::parse(feed, now);
        assert_eq!(resets.len(), 2);
        assert_eq!(resets[0].id, "1");
        assert_eq!(resets[0].provider, Provider::Claude);
        assert_eq!(resets[0].note, "Reset all accounts");
        assert_eq!(resets[1].id, "2");
        assert_eq!(resets[1].provider, Provider::Codex);
        assert_eq!(resets[1].note, "Reset everyone");
    }

    #[test]
    fn passed_window_reset_rolls_over_locally_without_connection() {
        let now = 1_790_454_000.0;
        let session = Entry {
            id: "session".into(),
            bucket_id: "codex".into(),
            bucket_name: "Codex".into(),
            window: Window::new(Some(30.0), Some(300), Some(now + 3_600.0), Some("5 hours".into())),
        };
        let week = Entry {
            id: "week".into(),
            bucket_id: "codex".into(),
            bucket_name: "Codex".into(),
            window: Window::new(Some(80.0), Some(10_080), Some(now - 60.0), Some("Week".into())),
        };
        let report = UsageReport {
            entries: vec![week.clone(), session.clone()],
            ..Default::default()
        };

        let (shown, assumed) = ResetProjection::apply(&report, Some(now - 120.0), None, now);
        assert_eq!(shown.entries[0].window.used, Some(0.0));
        assert_eq!(shown.entries[0].window.resets_at, None);
        assert_eq!(assumed.get("week"), Some(&AssumedReset::Scheduled(now - 60.0)));
        assert!(assumed["week"].summary().starts_with("Reset "));
        assert!(assumed["week"].summary().ends_with("not read since"));
        assert_eq!(assumed.get("session"), None, "A window whose reset is ahead stays as read");
        assert_eq!(shown.entries[1], session);
    }

    #[test]
    fn only_a_known_reading_from_before_the_reset_is_assumed_reset() {
        let now = 1_790_454_000.0;
        let report = |used: Option<f64>| UsageReport {
            entries: vec![Entry { id: "week".into(), bucket_id: "codex".into(), bucket_name: "Codex".into(),
                window: Window::new(used, Some(10_080), Some(now - 60.0), None) }],
            ..Default::default()
        };
        // Read one second ago: the provider still sent the old window, or this clock runs ahead.
        for observed_at in [Some(now - 1.0), Some(now - 60.0), None] {
            let (shown, assumed) = ResetProjection::apply(&report(Some(95.0)), observed_at, None, now);
            assert!(assumed.is_empty(), "{observed_at:?}");
            assert_eq!(shown, report(Some(95.0)), "the reading stays as read, unconfirmed");
        }
        let announced = reset(Provider::Codex, "2", now - 30.0, "");
        for feed in [None, Some(&announced)] {
            let (shown, assumed) = ResetProjection::apply(&report(None), Some(now - 7_200.0), feed, now);
            assert!(assumed.is_empty() && shown.entries[0].window.used.is_none(), "an unknown percentage stays unknown");
        }
        let (shown, _) = ResetProjection::apply(&report(Some(95.0)), Some(now - 61.0), None, now);
        assert_eq!(shown.entries[0].window.used, Some(0.0), "a reading from before the reset still rolls over");
    }

    #[test]
    fn announced_reset_rolls_all_windows_if_after_last_read() {
        let now = 1_790_454_000.0;
        let session = Entry {
            id: "session".into(),
            bucket_id: "codex".into(),
            bucket_name: "Codex".into(),
            window: Window::new(Some(30.0), Some(300), Some(now + 3_600.0), Some("5 hours".into())),
        };
        let week = Entry {
            id: "week".into(),
            bucket_id: "codex".into(),
            bucket_name: "Codex".into(),
            window: Window::new(Some(80.0), Some(10_080), Some(now + 10_000.0), Some("Week".into())),
        };
        let report = UsageReport {
            entries: vec![week, session.clone()],
            ..Default::default()
        };
        let announced = UniversalReset {
            id: "2".into(),
            provider: Provider::Codex,
            date: now - 30.0,
            note: "Reset everyone".into(),
            url: None,
        };

        // Last read was 60s before announcement -> rolls all windows.
        let (shown, assumed) = ResetProjection::apply(&report, Some(announced.date - 60.0), Some(&announced), now);
        assert!(shown.entries.iter().all(|e| e.window.used == Some(0.0) && e.window.resets_at.is_none()));
        assert!(assumed.values().all(|a| *a == AssumedReset::Announced(announced.clone())));
        assert!(assumed["week"].summary().starts_with("Codex reset for everyone"));

        // A later read wins.
        let (shown_after, assumed_after) = ResetProjection::apply(&report, Some(announced.date + 60.0), Some(&announced), now);
        assert_eq!(assumed_after.get("session"), None);
        assert_eq!(shown_after.entries[1], session);

        // An announcement in the future does not roll.
        let future_announced = UniversalReset {
            id: "future".into(),
            provider: Provider::Codex,
            date: now + 60.0,
            note: "Coming soon".into(),
            url: None,
        };
        let (_, assumed_future) = ResetProjection::apply(&report, Some(now - 60.0), Some(&future_announced), now);
        assert_eq!(assumed_future.get("session"), None);
    }
}
