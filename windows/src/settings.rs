//! User preferences in `%LOCALAPPDATA%\AI Meter\settings.json`.

use crate::model::Provider;
use crate::util::{app_data_dir, atomic_write};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

/// Chart choices the panel may persist, with their allowed values (`burn_minutes` 0 = the range's default).
pub const CHART_PREFS: &[(&str, &[&str])] = &[
    ("activity_split", &["model", "project", "category", "work_type"]),
    ("activity_style", &["bars", "lines"]),
    ("burn_range", &["6h", "24h", "7d", "30d", "90d"]),
    ("burn_group", &["provider", "model"]),
    ("burn_style", &["bars", "lines"]),
    ("burn_minutes", &["0", "5", "15", "60", "1440"]),
    ("planning_scope", &["all", "work", "personal", "uncategorized"]),
    ("planning_group", &["provider", "category", "account"]),
    ("planning_scenario", &["cadence", "idle"]),
];

#[derive(Clone, Copy, Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum AccountCategory {
    Work,
    Personal,
    #[default]
    Uncategorized,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
#[serde(default)]
pub struct Settings {
    /// None until the first launch picks the detected providers.
    pub enabled: Option<Vec<Provider>>,
    pub density: String,
    /// Panel background tint only; text and controls stay fully visible.
    #[serde(deserialize_with = "deserialize_panel_opacity")]
    pub panel_opacity: f64,
    pub show_dock: bool,
    /// Pre-0.7 dock position (centre offset along the primary monitor's top edge, logical
    /// pixels). Kept so older builds still read this file; `dock_place` wins when present.
    pub dock_offset: f64,
    /// Where the dock sits (monitor, anchor, offsets); None until the first drag, when the
    /// legacy `dock_offset` is migrated (`dock::migrate`).
    pub dock_place: Option<crate::dock::DockPlace>,
    /// Show the dock only while the mouse is over an AI app, IDE or AI-CLI terminal.
    pub dock_auto_show: bool,
    /// Native metadata only: manual, visible_ai or attach_ai. Temporary attachment never writes dock_place.
    #[serde(deserialize_with = "deserialize_dock_window_mode")]
    pub dock_window_mode: String,
    pub pinned: bool,
    pub work_type: String,
    pub activity_scope: String,
    #[serde(deserialize_with = "deserialize_activity_devices")]
    pub activity_devices: String,
    pub activity_range: i64,
    pub auto_renew_claude: bool,
    pub hide_emails: bool,
    pub hide_over_fullscreen: bool,
    /// A Windows notification when Codex or Claude announces a reset for every account.
    pub reset_alerts: bool,
    pub sync_enabled: bool,
    /// The dock shows rings without their percentages (macOS "Ring only").
    pub ring_only: bool,
    /// What the dock shows: "minimal" (the tightest provider only), "standard" (every provider)
    /// or "detailed" (every provider with its reset countdown and Codex credits).
    pub dock_mode: String,
    pub show_activity: bool,
    pub calibration_paused: Vec<Provider>,
    pub local_plan_telemetry: bool,
    pub telemetry_providers: Vec<Provider>,
    pub antigravity_combined: bool,
    /// Panel chart choices restored on launch, as macOS keeps them; see `CHART_PREFS`.
    pub charts: BTreeMap<String, String>,
    /// Local labels by exact account identity; never sent to the panel or peers as a map.
    pub(crate) account_categories: BTreeMap<String, AccountCategory>,
    /// Last automatic Claude sign-in renewal attempt (epoch seconds), shared with the CLI.
    pub last_renewal: Option<f64>,
    /// The last automatic renewal attempt per Claude Code folder; each renews at most every 3 hours.
    pub last_renewals: BTreeMap<String, f64>,
    /// Claude Code config folders to read besides `~/.claude` and `~/.claude-*`.
    pub claude_config_dirs: Vec<String>,
    /// The Claude Code config folder shown as the Claude reading when Claude Desktop's account
    /// has no sign-in here.
    // ponytail: settings.json only, no Options control yet; add a picker if this gets used.
    pub claude_primary: Option<String>,
}

fn deserialize_dock_window_mode<'de, D: serde::Deserializer<'de>>(deserializer: D) -> Result<String, D::Error> {
    let value = serde_json::Value::deserialize(deserializer)?;
    Ok(value.as_str().filter(|v| Settings::dock_window_mode_valid(v)).unwrap_or("manual").to_string())
}

fn deserialize_panel_opacity<'de, D: serde::Deserializer<'de>>(deserializer: D) -> Result<f64, D::Error> {
    let value = serde_json::Value::deserialize(deserializer)?;
    Ok(Settings::clamp_panel_opacity(value.as_f64().unwrap_or(0.92)))
}

fn deserialize_activity_devices<'de, D: serde::Deserializer<'de>>(deserializer: D) -> Result<String, D::Error> {
    let value = String::deserialize(deserializer)?;
    Ok(if value == "this" { "local".into() } else { value })
}

impl Default for Settings {
    fn default() -> Self {
        Settings {
            enabled: None,
            density: "standard".into(),
            panel_opacity: 0.92,
            show_dock: true,
            dock_offset: 0.0,
            dock_place: None,
            dock_auto_show: false,
            dock_window_mode: "manual".into(),
            pinned: false,
            work_type: "coding".into(),
            activity_scope: "all".into(),
            activity_devices: "all".into(),
            activity_range: 30,
            auto_renew_claude: true,
            hide_emails: false,
            hide_over_fullscreen: true,
            reset_alerts: true,
            sync_enabled: true,
            ring_only: false,
            dock_mode: "standard".into(),
            show_activity: true,
            calibration_paused: vec![], local_plan_telemetry: false, telemetry_providers: vec![], antigravity_combined: false,
            charts: BTreeMap::new(),
            account_categories: BTreeMap::new(),
            last_renewal: None,
            last_renewals: BTreeMap::new(),
            claude_config_dirs: vec![],
            claude_primary: None,
        }
    }
}

impl Settings {
    fn path() -> std::path::PathBuf {
        app_data_dir().join("settings.json")
    }

    pub fn load() -> Settings {
        std::fs::read(Self::path()).ok().and_then(|d| serde_json::from_slice(&d).ok()).unwrap_or_default()
    }

    pub fn save(&self) {
        let _ = self.save_checked();
    }

    pub(crate) fn save_checked(&self) -> std::io::Result<()> {
        let data = serde_json::to_vec_pretty(self)?;
        atomic_write(&Self::path(), &data)
    }

    /// Providers this PC appears to use (file existence only; no account data is read).
    pub fn detected() -> Vec<Provider> {
        Provider::ALL
            .into_iter()
            .filter(|p| match p {
                Provider::Codex => crate::codex::find().is_some() || crate::util::codex_home().exists(),
                Provider::Claude => crate::util::claude_config_dir().exists(),
                Provider::Cursor => crate::cursor::database_path().exists(),
                Provider::Antigravity => crate::util::local_app_data().join("Programs").join("Antigravity").exists(),
            })
            .collect()
    }

    pub fn enabled_providers(&self) -> Vec<Provider> {
        let mut list = self.enabled.clone().unwrap_or_else(Self::detected);
        list.sort();
        list.dedup();
        list
    }

    pub fn is_enabled(&self, provider: Provider) -> bool {
        self.enabled_providers().contains(&provider)
    }

    pub fn clamp_panel_opacity(value: f64) -> f64 {
        if value.is_finite() { value.clamp(0.65, 1.0) } else { 0.92 }
    }

    pub fn density_valid(value: &str) -> bool {
        matches!(value, "compact" | "standard" | "expanded")
    }

    pub fn dock_window_mode_valid(value: &str) -> bool {
        matches!(value, "manual" | "visible_ai" | "attach_ai")
    }

    pub fn dock_mode_valid(value: &str) -> bool {
        matches!(value, "minimal" | "standard" | "detailed")
    }

    pub fn activity_devices_valid(value: &str) -> bool {
        matches!(value, "all" | "local" | "this") || value.strip_prefix("peer:")
            .map(|id| !id.is_empty() && id.len() <= 256 && !id.chars().any(char::is_control)).unwrap_or(false)
    }

    pub fn chart_pref_valid(key: &str, value: &str) -> bool {
        CHART_PREFS.iter().any(|(k, values)| *k == key && values.contains(&value))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn panel_opacity_defaults_clamps_and_round_trips_without_losing_settings() {
        for (source, expected) in [(r#"{}"#, 0.92), (r#"{"panel_opacity":-10}"#, 0.65),
            (r#"{"panel_opacity":2}"#, 1.0), (r#"{"panel_opacity":null}"#, 0.92),
            (r#"{"panel_opacity":"invalid"}"#, 0.92)] {
            let settings: Settings = serde_json::from_str(source).unwrap();
            assert_eq!(settings.panel_opacity, expected);
        }
        let original = Settings { density: "compact".into(), panel_opacity: 0.78, ..Settings::default() };
        let saved = serde_json::to_string(&original).unwrap();
        assert_eq!(serde_json::from_str::<Settings>(&saved).unwrap(), original);
        assert_eq!(Settings::clamp_panel_opacity(f64::NAN), 0.92);
        assert_eq!(Settings::clamp_panel_opacity(f64::INFINITY), 0.92);
    }

    #[test]
    fn device_scope_migrates_local_and_keeps_unavailable_peer_identity() {
        let legacy: Settings = serde_json::from_str(r#"{"activity_devices":"this"}"#).unwrap();
        assert_eq!(legacy.activity_devices, "local");
        let peer: Settings = serde_json::from_str(r#"{"activity_devices":"peer:missing-device"}"#).unwrap();
        assert_eq!(peer.activity_devices, "peer:missing-device");
        assert_eq!(Settings::default().activity_devices, "all");
        assert!(Settings::activity_devices_valid("peer:stable-id"));
        assert!(!Settings::activity_devices_valid("peer:"));
        assert!(!Settings::activity_devices_valid("other"));
        assert!(!Settings::activity_devices_valid("peer:x\n"));
    }

    #[test]
    fn native_window_modes_are_opt_in_and_preserve_saved_manual_preferences() {
        let old: Settings = serde_json::from_str(r#"{"dock_auto_show":true,"dock_offset":-42.5}"#).unwrap();
        assert_eq!(old.dock_window_mode, "manual");
        assert!(old.dock_auto_show && old.dock_offset == -42.5);
        for mode in ["manual", "visible_ai", "attach_ai"] {
            let mut settings = old.clone();
            settings.dock_place = Some(crate::dock::migrate(25.0, "synthetic-monitor"));
            settings.dock_window_mode = mode.into();
            let restored: Settings = serde_json::from_str(&serde_json::to_string(&settings).unwrap()).unwrap();
            assert_eq!(restored, settings);
            assert!(Settings::dock_window_mode_valid(mode));
        }
        let invalid: Settings = serde_json::from_str(r#"{"dock_window_mode":"future-mode","dock_auto_show":true}"#).unwrap();
        assert_eq!(invalid.dock_window_mode, "manual");
        assert!(invalid.dock_auto_show && !Settings::dock_window_mode_valid("future-mode"));
    }

    #[test]
    fn older_settings_files_gain_defaults_and_chart_prefs_are_allowlisted() {
        let old: Settings = serde_json::from_str(r#"{"density":"compact","pinned":true,"dock_offset":-42.5}"#).unwrap();
        assert!(old.show_activity && !old.ring_only && old.charts.is_empty());
        assert_eq!(old.dock_mode, "standard");
        assert!(Settings::dock_mode_valid("minimal") && Settings::dock_mode_valid("detailed") && !Settings::dock_mode_valid("compact"));
        assert_eq!(old.density, "compact");
        // The legacy dock position is kept until the first drag migrates it; auto-show is off.
        assert!(old.dock_place.is_none() && !old.dock_auto_show);
        assert_eq!(old.dock_offset, -42.5);
        let saved = serde_json::to_string(&Settings { dock_place: Some(crate::dock::migrate(-42.5, r"\\.\DISPLAY1")), ..Settings::default() }).unwrap();
        let reread: Settings = serde_json::from_str(&saved).unwrap();
        assert_eq!(reread.dock_place.as_ref().map(|p| (p.x, p.monitor.as_str())), Some((-42.5, r"\\.\DISPLAY1")));
        assert!(Settings::chart_pref_valid("burn_range", "7d"));
        assert!(!Settings::chart_pref_valid("burn_range", "1y"));
        for split in ["model", "project", "category", "work_type"] {
            assert!(Settings::chart_pref_valid("activity_split", split), "{split} is a valid Activity split");
        }
        assert!(!Settings::chart_pref_valid("activity_split", "workType"));
        assert!(!Settings::chart_pref_valid("theme", "dark"));
    }
}
