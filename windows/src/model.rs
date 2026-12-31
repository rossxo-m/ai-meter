//! Provider-neutral usage types, ported from the macOS app (Provider.swift, UsageSnapshot.swift).

use serde::{Deserialize, Serialize};

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Provider {
    Codex,
    Claude,
    Cursor,
    Antigravity,
}

impl Provider {
    pub const ALL: [Provider; 4] = [Provider::Codex, Provider::Claude, Provider::Cursor, Provider::Antigravity];

    pub fn id(self) -> &'static str {
        match self {
            Provider::Codex => "codex",
            Provider::Claude => "claude",
            Provider::Cursor => "cursor",
            Provider::Antigravity => "antigravity",
        }
    }

    pub fn name(self) -> &'static str {
        match self {
            Provider::Codex => "Codex",
            Provider::Claude => "Claude",
            Provider::Cursor => "Cursor",
            Provider::Antigravity => "Antigravity",
        }
    }

    pub fn from_id(id: &str) -> Option<Provider> {
        Provider::ALL.into_iter().find(|p| p.id().eq_ignore_ascii_case(id))
    }

    /// Minimum seconds between automatic limit reads. Claude's endpoint rejects frequent polling.
    pub fn refresh_interval(self) -> f64 {
        if self == Provider::Codex {
            180.0
        } else {
            300.0
        }
    }
}

/// One quota window. `used` is 0–100; `resets_at` is epoch seconds.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize, Default)]
pub struct Window {
    pub used: Option<f64>,
    /// Provider-reported consumption before the quota headroom clamp, for overage charts.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reported_used: Option<f64>,
    pub duration_min: Option<i64>,
    pub resets_at: Option<f64>,
    /// A provider's own name for the period, such as a billing cycle.
    pub period_name: Option<String>,
}

impl Window {
    pub fn new(used: Option<f64>, duration_min: Option<i64>, resets_at: Option<f64>, period_name: Option<String>) -> Window {
        Window {
            // A negative percentage is malformed, so it is unknown rather than 0% used.
            used: used.filter(|v| v.is_finite() && *v >= 0.0).map(|v| v.min(100.0)),
            reported_used: used.filter(|v| v.is_finite() && *v >= 0.0),
            duration_min,
            resets_at: resets_at.filter(|v| v.is_finite()),
            period_name,
        }
    }

    /// Used up: anything that rounds to "0% left" (the iPhone's boundary, so the label and the
    /// state never disagree).
    pub fn exhausted(&self) -> bool {
        self.used.is_some_and(|used| 100.0 - used < 0.5)
    }

    pub fn label(&self) -> String {
        if let Some(name) = &self.period_name {
            return name.clone();
        }
        let minutes = match self.duration_min {
            Some(m) if m > 0 => m,
            _ => return "Unspecified period".into(),
        };
        if minutes == 300 {
            return "5 hours".into();
        }
        if minutes == 10_080 {
            return "Week".into();
        }
        if minutes % 1_440 == 0 {
            let days = minutes / 1_440;
            return format!("{days} {}", if days == 1 { "day" } else { "days" });
        }
        if minutes % 60 == 0 {
            let hours = minutes / 60;
            return format!("{hours} {}", if hours == 1 { "hour" } else { "hours" });
        }
        format!("{minutes} {}", if minutes == 1 { "minute" } else { "minutes" })
    }
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Entry {
    pub id: String,
    pub bucket_id: String,
    pub bucket_name: String,
    pub window: Window,
}

/// One of the provider's own limits (window id `<provider>/<kind>`: the Week and the 5 hours), as
/// opposed to a separate model or surface cap. Antigravity reports one quota per model, and none of
/// them limits the whole login.
pub fn is_main(provider: Provider, entry: &Entry) -> bool {
    if provider == Provider::Antigravity {
        return false;
    }
    entry.id.split_once('/').map_or(true, |(bucket, _)| bucket == provider.id())
}

/// Whether running out of this window stops the whole login. Cursor keeps serving past its
/// included usage (bonus or on-demand), so its plan running out never does.
pub fn blocks_login(provider: Provider, entry: &Entry) -> bool {
    is_main(provider, entry) && provider != Provider::Cursor
}

/// The provider's own bucket among `entries`, which holds its main limit. None when the provider
/// left that limit out: a model or surface cap never stands in for it.
pub fn main_bucket<'a>(entries: impl IntoIterator<Item = &'a Entry>) -> Option<&'a str> {
    entries.into_iter().map(|entry| entry.bucket_id.as_str())
        .find(|bucket| Provider::ALL.iter().any(|provider| provider.id() == *bucket))
}

/// The highest known consumption in the main bucket (ties keep the earlier entry).
pub fn most_constrained(entries: &[Entry]) -> Option<&Entry> {
    let bucket = main_bucket(entries)?;
    let mut best: Option<&Entry> = None;
    for entry in entries.iter().filter(|e| e.bucket_id == bucket) {
        best = match best {
            None => Some(entry),
            Some(current) => match (entry.window.used, current.window.used) {
                (None, _) => Some(current),
                (Some(_), None) => Some(entry),
                (Some(next), Some(prev)) => Some(if next > prev { entry } else { current }),
            },
        };
    }
    best
}

/// The provider's main limit: the longest known window in the provider's own bucket (the week rather
/// than the five-hour session; ties keep the earlier entry). Without durations, the most constrained.
pub fn main_limit(entries: &[Entry]) -> Option<&Entry> {
    let bucket = main_bucket(entries)?;
    entries
        .iter()
        .rev()
        .filter(|e| e.bucket_id == bucket && e.window.used.is_some() && e.window.duration_min.is_some())
        .max_by_key(|e| e.window.duration_min)
        .or_else(|| most_constrained(entries))
}

/// The most used shorter window beside the main limit in its bucket (the five-hour session), shown
/// as a sub-bar under the main limit.
pub fn short_limit<'a>(entries: impl IntoIterator<Item = &'a Entry>, main: &Entry) -> Option<&'a Entry> {
    let Some(limit) = main.window.duration_min else { return None };
    entries
        .into_iter()
        .filter(|e| e.bucket_id == main.bucket_id && e.window.used.is_some() && e.window.duration_min.map(|d| d < limit).unwrap_or(false))
        .fold(None, |best: Option<&Entry>, e| match best {
            Some(b) if b.window.used >= e.window.used => Some(b),
            _ => Some(e),
        })
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Detail {
    pub label: String,
    pub value: String,
    #[serde(default)]
    pub highlight: bool,
    #[serde(default)]
    pub help: Option<String>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum PromoKind {
    Credit,
    Reset,
    Bonus,
    Announcement,
}

impl PromoKind {
    pub fn id(self) -> &'static str {
        match self {
            PromoKind::Credit => "credit",
            PromoKind::Reset => "reset",
            PromoKind::Bonus => "bonus",
            PromoKind::Announcement => "announcement",
        }
    }
}

/// A credit, banked reset, bonus usage or reset announcement.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Promotion {
    pub id: String,
    pub provider: Provider,
    pub kind: PromoKind,
    pub title: String,
    pub value: String,
    pub expires: Option<f64>,
    pub date: Option<f64>,
    pub url: Option<String>,
    /// Can still be claimed or applied, as opposed to news or an already-flowing bonus.
    pub actionable: bool,
}

/// Account credits reported by Codex; separate from quota percentages and banked resets.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CodexCredits {
    pub has_credits: bool,
    pub unlimited: bool,
    pub balance: Option<String>,
    #[serde(default)]
    pub stale: bool,
}

impl CodexCredits {
    pub fn from_json(value: &serde_json::Value) -> Option<Self> {
        serde_json::from_value(value.clone()).ok()
    }

    pub fn label(&self) -> String {
        if self.unlimited { return "Unlimited".into(); }
        if !self.has_credits { return "No credits".into(); }
        self.known_balance()
            .map(|n| format!("{} credits", format!("{n:.2}").trim_end_matches('0').trim_end_matches('.')))
            .unwrap_or_else(|| "Available · balance unknown".into())
    }

    /// The detailed dock's credit note ("125.5 cr", "∞ cr"), only while credits are usable now.
    pub fn short_label(&self) -> Option<String> {
        if !self.actionable() { return None; }
        if self.unlimited { return Some("∞ cr".into()); }
        self.known_balance().map(|n| format!("{} cr", format!("{n:.2}").trim_end_matches('0').trim_end_matches('.')))
    }

    fn known_balance(&self) -> Option<f64> {
        let balance = self.balance.as_deref()?.trim();
        if !balance.bytes().all(|c| c.is_ascii_digit() || c == b'.')
            || balance.bytes().filter(|c| *c == b'.').count() > 1
            || !balance.bytes().any(|c| c.is_ascii_digit()) { return None; }
        balance.parse::<f64>().ok().filter(|n| n.is_finite() && *n >= 0.0)
    }

    pub fn actionable(&self) -> bool {
        !self.stale && (self.unlimited || (self.has_credits && self.known_balance().is_some_and(|n| n > 0.0)))
    }
}

/// Malformed optional credits must never discard otherwise usable quota/cache data.
pub fn optional_codex_credits<'de, D: serde::Deserializer<'de>>(deserializer: D) -> Result<Option<CodexCredits>, D::Error> {
    let value = serde_json::Value::deserialize(deserializer)?;
    Ok(CodexCredits::from_json(&value))
}

/// Identity established by a local provider quota read, never reconstructed from a peer,
/// the activity cache or a dashboard cookie suffix.
#[derive(Clone, Debug, Eq, Ord, PartialEq, PartialOrd, Serialize, Deserialize)]
#[serde(tag = "provider", content = "value", rename_all = "snake_case", deny_unknown_fields)]
pub enum QuotaIdentity {
    Cursor(String),
    Antigravity(String),
}

impl QuotaIdentity {
    pub fn provider(&self) -> Provider {
        match self { Self::Cursor(_) => Provider::Cursor, Self::Antigravity(_) => Provider::Antigravity }
    }

    /// Full and case-sensitive for opaque subjects; disjoint from earlier anonymous burn.
    pub fn key(&self) -> String {
        let value = match self { Self::Cursor(value) | Self::Antigravity(value) => value };
        format!("quota-v1/{}/{}:{value}", self.provider().id(), value.len())
    }

    pub fn valid(&self) -> bool {
        match self {
            Self::Cursor(subject) => !subject.trim().is_empty() && subject.len() <= 1024
                && !subject.chars().any(char::is_control) && subject.rsplit('|').next().is_some_and(|part| !part.is_empty()),
            Self::Antigravity(email) => antigravity_email(email).as_deref() == Some(email),
        }
    }
}

/// Conservative ASCII mailbox syntax, canonicalized like the local macOS account key.
pub fn antigravity_email(raw: &str) -> Option<String> {
    let email = raw.trim();
    let (local, domain) = email.split_once('@')?;
    if email.len() > 254 || local.is_empty() || local.len() > 64 || local.starts_with('.')
        || local.ends_with('.') || local.contains("..")
        || !local.bytes().all(|b| b.is_ascii_alphanumeric() || b".!#$%&'*+/=?^_`{|}~-".contains(&b)) {
        return None;
    }
    if !domain.contains('.') || !domain.split('.').all(|label| !label.is_empty() && label.len() <= 63
        && !label.starts_with('-') && !label.ends_with('-')
        && label.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')) {
        return None;
    }
    Some(email.to_ascii_lowercase())
}

pub fn uses_typed_quota(provider: Provider) -> bool {
    matches!(provider, Provider::Cursor | Provider::Antigravity)
}

/// Shared identity for display deduplication and exact burn-history ownership.
pub fn quota_account_id(provider: Provider, identity: Option<&QuotaIdentity>, email: Option<&str>,
                        kind: Option<&str>, workspace: Option<&str>) -> Option<String> {
    if uses_typed_quota(provider) {
        return identity.filter(|id| id.provider() == provider && id.valid()).map(QuotaIdentity::key);
    }
    email.filter(|value| !value.trim().is_empty()).map(|email| crate::activity::account_id(email, kind, workspace))
}

/// Quota windows for one account. The provider's own bucket is the main limit (`main_bucket`).
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct UsageReport {
    pub entries: Vec<Entry>,
    pub plan: Option<String>,
    pub account_type: Option<String>,
    pub workspace: Option<String>,
    pub available_reset_count: Option<i64>,
    #[serde(default, deserialize_with = "optional_codex_credits")]
    pub codex_credits: Option<CodexCredits>,
    pub account: Option<String>,
    #[serde(skip)]
    pub quota_identity: Option<QuotaIdentity>,
    /// Native Codex quota owner for local calibration. Never persisted or sent to peers.
    #[serde(skip)]
    pub native_account_id: Option<String>,
    /// Local prospective measurement, attached only by the verified provider reader.
    #[serde(skip)]
    pub calibration_reading: Option<crate::calibration::Reading>,
    /// Exact Antigravity model-to-allowance mapping for this observation.
    #[serde(skip)]
    pub calibration_mapping: Option<String>,
    pub details: Vec<Detail>,
    pub promotions: Vec<Promotion>,
    /// Claude's account UUID, when the reading came from an identified sign-in, so another device
    /// can match the account its Claude Desktop is signed in with.
    #[serde(default)]
    pub account_uuid: Option<String>,
    /// Claude's organization UUID from a verified credential-owner response.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub organization_uuid: Option<String>,
    /// Actual quota observation time, including a retained Claude Desktop sample.
    /// Its age counts for staleness even when the API request just completed.
    #[serde(default)]
    pub observed_at: Option<f64>,
    /// Non-API quota evidence; never a new burn/calibration observation.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub quota_source: Option<String>,
    /// Retained raw quota conflicts with newer reset evidence; capacity is unknown.
    #[serde(default)]
    pub quota_unconfirmed: bool,
    /// When conflicting reset evidence was discovered, separate from the raw read time.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub quota_unconfirmed_at: Option<f64>,
    /// A reset after this observation invalidates capacity without changing raw windows.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub announced_reset_at: Option<f64>,
    #[serde(default)]
    pub source_device: Option<String>,
    /// Latest origin read was unavailable; retained quota windows remain last-known.
    #[serde(default)]
    pub source_unavailable: bool,
}

impl UsageReport {
    pub fn preferred_entry(&self) -> Option<&Entry> {
        main_limit(&self.entries)
    }

    pub fn has_bonus(&self) -> bool {
        self.promotions.iter().any(|p| p.kind == PromoKind::Bonus)
    }
}

/// A one-click remedy shown with an error.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", content = "app", rename_all = "snake_case")]
pub enum Fix {
    RenewClaude,
    OpenApp(String),
}

impl Fix {
    pub fn title(&self) -> String {
        match self {
            Fix::RenewClaude => "Sign in to Claude Code".into(),
            Fix::OpenApp(name) => format!("Open {name}"),
        }
    }
}

/// A read failure with a user-facing message. Messages never contain credentials.
#[derive(Clone, Debug, PartialEq)]
pub struct ReadError {
    pub message: String,
    pub fix: Option<Fix>,
    /// The saved sign-in cannot authorize the read and needs revalidation or renewal.
    pub login_expired: bool,
    pub retry_at: Option<f64>,
    pub(crate) alternate_login: bool,
    /// The local Claude sign-in could not be tied to the requested account and organization.
    pub(crate) owner_unverified: bool,
}

impl ReadError {
    pub fn new(message: impl Into<String>) -> ReadError {
        ReadError { message: message.into(), fix: None, login_expired: false, retry_at: None, alternate_login: false, owner_unverified: false }
    }
    pub fn with_fix(mut self, fix: Fix) -> ReadError {
        self.fix = Some(fix);
        self
    }
    pub(crate) fn with_unverified_owner(mut self) -> ReadError {
        self.owner_unverified = true;
        self
    }
    pub fn network(service: &str) -> ReadError {
        ReadError::new(format!("Could not reach {service}. Check your connection."))
    }
    pub fn invalid(service: &str) -> ReadError {
        ReadError::new(format!("{service} returned an unrecognized usage response."))
    }
    pub fn failed(service: &str) -> ReadError {
        ReadError::new(format!("Could not read {service} usage. Try again shortly."))
    }
}

impl std::fmt::Display for ReadError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.message)
    }
}

/// Human-readable plan names such as `prolite` → "Pro Lite" or `pro_plus` → "Pro+".
pub fn plan_label(raw: Option<&str>) -> Option<String> {
    let raw = raw?.trim().to_lowercase();
    if raw.is_empty() || raw == "unknown" {
        return None;
    }
    let label = match raw.as_str() {
        "pro_plus" | "proplus" | "pro+" => "Pro+".to_string(),
        "prolite" => "Pro Lite".to_string(),
        "free_trial" => "Trial".to_string(),
        "edu_plus" => "Edu Plus".to_string(),
        "edu_pro" => "Edu Pro".to_string(),
        _ if raw.starts_with("enterprise") || raw == "ent26" => "Enterprise".to_string(),
        _ if raw.starts_with("self_serve_business") => "Business".to_string(),
        _ => raw.split('_').filter(|p| !p.is_empty()).map(capitalize).collect::<Vec<_>>().join(" "),
    };
    Some(label)
}

/// Cached Codex display identity omits the workspace name and native calibration ID, so a personal login and a Team, Business, Enterprise or Edu
/// workspace login on the same email are told apart by plan class: "personal" or "workspace". Two workspaces of
/// one class on the same email still share an identity. Accepts raw plan types and `plan_label` output; an
/// unrecognized plan stays unclassified (None), which keeps the email-only identity. Matches macOS.
pub fn codex_account_kind(plan: Option<&str>) -> Option<&'static str> {
    let key: String = plan?.chars().filter(|c| c.is_alphanumeric()).collect::<String>().to_lowercase();
    match key.as_str() {
        "free" | "go" | "plus" | "pro" | "prolite" | "promax" | "proplus" => Some("personal"),
        "team" | "business" | "ent26" | "edu" | "eduplus" | "edupro" => Some("workspace"),
        _ if key.starts_with("enterprise") || key.starts_with("selfservebusiness") => Some("workspace"),
        _ => None,
    }
}

pub fn capitalize(text: &str) -> String {
    let mut chars = text.chars();
    match chars.next() {
        Some(first) => first.to_uppercase().collect::<String>() + chars.as_str(),
        None => String::new(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn entry(id: &str, bucket: &str, used: Option<f64>) -> Entry {
        Entry { id: id.into(), bucket_id: bucket.into(), bucket_name: bucket.into(), window: Window::new(used, Some(300), None, None) }
    }

    #[test]
    fn most_constrained_stays_in_the_main_bucket() {
        let entries = vec![entry("codex/primary", "codex", Some(10.0)), entry("codex/secondary", "codex", Some(40.0)), entry("spark/primary", "spark", Some(99.0))];
        assert_eq!(most_constrained(&entries).unwrap().id, "codex/secondary");
        let ties = vec![entry("codex/primary", "codex", Some(40.0)), entry("codex/secondary", "codex", Some(40.0))];
        assert_eq!(most_constrained(&ties).unwrap().id, "codex/primary");
        let unknown = vec![entry("codex/primary", "codex", None), entry("codex/secondary", "codex", Some(5.0))];
        assert_eq!(most_constrained(&unknown).unwrap().id, "codex/secondary");
    }

    #[test]
    fn main_limit_is_the_week_and_the_session_is_its_sub_bar() {
        let timed = |id: &str, bucket: &str, used: Option<f64>, minutes: Option<i64>| Entry {
            id: id.into(), bucket_id: bucket.into(), bucket_name: bucket.into(), window: Window::new(used, minutes, None, None),
        };
        // The busier five-hour session no longer takes the headline from the week.
        let claude = vec![
            timed("claude/session", "claude", Some(15.0), Some(300)),
            timed("claude/weekly_all", "claude", Some(3.0), Some(10_080)),
            timed("fable/weekly_scoped", "fable", Some(90.0), Some(10_080)),
        ];
        let main = main_limit(&claude).unwrap();
        assert_eq!(main.id, "claude/weekly_all");
        assert_eq!(short_limit(&claude, main).unwrap().id, "claude/session");
        // An unknown week, or windows without durations, fall back to the most constrained.
        let unknown = vec![timed("codex/session", "codex", Some(15.0), Some(300)), timed("codex/week", "codex", None, Some(10_080))];
        assert_eq!(main_limit(&unknown).unwrap().id, "codex/session");
        assert!(short_limit(&unknown, main_limit(&unknown).unwrap()).is_none());
        let untimed = vec![timed("cursor/included", "cursor", Some(10.0), None), timed("cursor/on_demand", "cursor", Some(40.0), None)];
        assert_eq!(main_limit(&untimed).unwrap().id, "cursor/on_demand");
        assert!(short_limit(&untimed, main_limit(&untimed).unwrap()).is_none());
    }

    #[test]
    fn a_missing_main_limit_is_unknown_whatever_comes_first() {
        let spark = entry("codex_spark/primary", "codex_spark", Some(3.0));
        assert_eq!(main_limit(&[spark.clone()]), None, "a model limit never stands in for the main one");
        assert_eq!(most_constrained(&[spark.clone()]), None);
        let both = [spark, entry("codex/primary", "codex", Some(60.0))];
        assert_eq!(main_limit(&both).unwrap().id, "codex/primary");
    }

    #[test]
    fn a_negative_percentage_is_unknown() {
        let window = Window::new(Some(-1.0), Some(300), None, None);
        assert_eq!((window.used, window.reported_used), (None, None), "not 0% used, which reads as 100% left");
        assert_eq!(Window::new(Some(0.0), Some(300), None, None).used, Some(0.0));
    }

    #[test]
    fn exhaustion_uses_the_same_boundary_as_the_label() {
        // LoginBoardTests.testExhaustionUsesTheSameBoundaryAsTheLabel: 99.5% used still reads "1% left".
        assert!(!Window::new(Some(99.4), Some(300), None, None).exhausted());
        assert!(!Window::new(Some(99.5), Some(300), None, None).exhausted());
        assert!(Window::new(Some(99.6), Some(300), None, None).exhausted());
        assert!(Window::new(Some(140.0), Some(300), None, None).exhausted());
        assert!(!Window::new(None, Some(300), None, None).exhausted(), "unknown is never exhausted");
    }

    #[test]
    fn main_windows_are_the_providers_own_bucket() {
        let window = |id: &str| Entry { id: id.into(), bucket_id: String::new(), bucket_name: String::new(), window: Window::default() };
        assert!(is_main(Provider::Claude, &window("claude/five_hour")));
        assert!(!is_main(Provider::Claude, &window("fable/week")));
        assert!(is_main(Provider::Codex, &window("codex/primary")));
        assert!(is_main(Provider::Cursor, &window("cursor/plan")));
        assert!(!is_main(Provider::Cursor, &window("auto/plan")));
        assert!(is_main(Provider::Codex, &window("legacy")));
        assert!(!is_main(Provider::Antigravity, &window("antigravity/Gemini 3.1 Pro")));
        assert!(!blocks_login(Provider::Cursor, &window("cursor/plan")), "Cursor keeps serving past its included usage");
        assert!(blocks_login(Provider::Claude, &window("claude/five_hour")));
    }

    #[test]
    fn window_labels() {
        assert_eq!(Window::new(None, Some(300), None, None).label(), "5 hours");
        assert_eq!(Window::new(None, Some(10_080), None, None).label(), "Week");
        assert_eq!(Window::new(None, Some(2_880), None, None).label(), "2 days");
        assert_eq!(Window::new(None, None, None, Some("Billing cycle".into())).label(), "Billing cycle");
        assert_eq!(Window::new(Some(140.0), None, None, None).used, Some(100.0));
    }

    #[test]
    fn plan_labels() {
        assert_eq!(plan_label(Some("prolite")).as_deref(), Some("Pro Lite"));
        assert_eq!(plan_label(Some("pro_plus")).as_deref(), Some("Pro+"));
        assert_eq!(plan_label(Some("self_serve_business_x")).as_deref(), Some("Business"));
        assert_eq!(plan_label(Some("plus")).as_deref(), Some("Plus"));
        assert_eq!(plan_label(Some("unknown")), None);
    }
}
