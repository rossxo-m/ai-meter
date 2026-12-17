//! Claude Desktop's own plan-usage samples in `%APPDATA%\Claude\plan-usage-history.json`
//! (`{"version":2,"samples":[{"t":ms,"org":uuid,"u":{"fh":5h%,"sd":7d%}}]}`), written when its usage
//! tray opens. After a redeemed reset the OAuth usage endpoint can keep reporting the old window
//! while Desktop already shows the new one. Usage never falls inside one window, so Desktop's own
//! samples dropping inside the API's current window (an earlier, higher figure followed by the
//! latest, lower one) prove a reset the API has not caught up with; that window then shows
//! Desktop's latest figure. A single Desktop sample below the API's figure proves nothing: it is
//! older than the API read, and usage normally grows between the two. Samples carry no reset
//! times, so the old reset time is dropped rather than shown. Mirrors `DesktopPlanUsage` on the Mac.

use crate::model::{Detail, Entry, UsageReport, Window};
use crate::util::{clock_text, json_number, roaming_app_data};
use serde_json::Value;

const MAX_FILE_BYTES: u64 = 4 * 1024 * 1024;
const EVIDENCE_SECS: f64 = 8.0 * 86_400.0;

#[derive(Clone, Debug, PartialEq)]
pub struct Sample {
    /// Unix seconds.
    pub time: f64,
    pub session: Option<f64>,
    pub week: Option<f64>,
    /// The organization's earlier samples from the 8 days before this one, oldest first, each
    /// without its own `earlier`. A higher figure among them is the evidence of a reset.
    pub earlier: Vec<Sample>,
}

impl Sample {
    pub fn new(time: f64, session: Option<f64>, week: Option<f64>) -> Sample {
        Sample { time, session, week, earlier: Vec::new() }
    }

    fn percent(&self, minutes: i64) -> Option<f64> {
        match minutes {
            300 => self.session,
            10_080 => self.week,
            _ => None,
        }
    }
}

/// Desktop's latest sample for an organization on this PC, if its history file is readable.
pub fn latest(organization: &str) -> Option<Sample> {
    let file = roaming_app_data().join("Claude").join("plan-usage-history.json");
    if std::fs::metadata(&file).ok()?.len() > MAX_FILE_BYTES { return None; }
    latest_from(&std::fs::read(file).ok()?, organization)
}

pub fn latest_from(data: &[u8], organization: &str) -> Option<Sample> {
    let root: Value = serde_json::from_slice(data).ok()?;
    let mut found: Vec<Sample> = root
        .get("samples")?
        .as_array()?
        .iter()
        .filter_map(|sample| {
            if !sample.get("org")?.as_str()?.eq_ignore_ascii_case(organization) { return None; }
            let millis = sample.get("t").and_then(json_number).filter(|t| *t > 0.0)?;
            let usage = sample.get("u").filter(|u| u.is_object())?;
            let percent = |key: &str| usage.get(key).and_then(json_number).filter(|p| (0.0..=100.0).contains(p));
            let candidate = Sample::new(millis / 1000.0, percent("fh"), percent("sd"));
            (candidate.session.is_some() || candidate.week.is_some()).then_some(candidate)
        })
        .collect();
    found.sort_by(|a, b| a.time.total_cmp(&b.time));
    let mut best = found.pop()?;
    let horizon = best.time - EVIDENCE_SECS;
    best.earlier = found.into_iter().filter(|s| s.time >= horizon && s.time < best.time).collect();
    Some(best)
}

pub fn reconcile(report: UsageReport, sample: Option<&Sample>, now: f64) -> UsageReport {
    let Some(sample) = sample.filter(|s| s.time.is_finite() && s.time > 0.0 && s.time <= now) else { return report };
    let mut corrected: Vec<String> = Vec::new();
    let mut result = report;
    for entry in result.entries.iter_mut() {
        if let Some(window) = desktop_window(entry, sample) {
            corrected.push(format!("{} {}% (API {}%)", entry.window.label(),
                                   window.used.unwrap_or(0.0).round() as i64,
                                   entry.window.used.unwrap_or(0.0).round() as i64));
            entry.window = window;
        }
    }
    if corrected.is_empty() { return result; }
    result.observed_at = Some(sample.time);
    result.quota_source = Some("claude_desktop".into());
    result.details.insert(0, Detail {
        label: "From Claude Desktop".into(),
        value: format!("{} at {}", corrected.join(" · "), clock_text(sample.time, now)),
        highlight: true,
        help: Some("Claude's usage API still reports the window from before a reset. These figures are Claude Desktop's own reading, which only updates when its usage view opens. The new reset time is not known yet.".into()),
    });
    result
}

/// Desktop's figure for this entry when its own samples prove a reset inside the API's window.
fn desktop_window(entry: &Entry, sample: &Sample) -> Option<Window> {
    if entry.bucket_id != "claude" { return None; }
    let minutes = entry.window.duration_min?;
    let desktop = sample.percent(minutes)?;
    let used = entry.window.used?;
    let start = entry.window.resets_at? - minutes as f64 * 60.0;
    // Desktop's own figure fell inside the API's window: an earlier, higher sample there.
    let dropped = sample.earlier.iter()
        .any(|earlier| earlier.time > start && earlier.time < sample.time && earlier.percent(minutes).is_some_and(|p| p > desktop + 1.0));
    (sample.time > start && desktop + 1.0 < used && dropped)
        .then(|| Window::new(Some(desktop), Some(minutes), None, entry.window.period_name.clone()))
}

#[cfg(test)]
mod tests {
    //! A redeemed Claude reset reached Claude Desktop's own usage samples while the OAuth usage
    //! endpoint kept reporting the old week at 100%. Shapes follow the live responses of
    //! 29 Oct 2026; all values are synthetic. Same cases as the Mac's DesktopPlanUsageTests.
    use super::*;

    const ORG: &str = "org-synthetic-a";
    // 2026-10-29T22:53:00Z; the old week started 25 Oct 13:00 and resets 1 Nov 13:00 UTC.
    const NOW: f64 = 1_793_314_380.0;
    const WEEK_RESET: f64 = 1_793_538_000.0;
    const SESSION_RESET: f64 = 1_793_316_000.0;

    const API: &str = r#"{"five_hour":{"utilization":35,"resets_at":"2026-10-29T23:20:00Z"},
     "seven_day":{"utilization":100,"resets_at":"2026-11-01T13:00:00Z"},
     "limits":[
      {"group":"session","kind":"session","is_active":false,"percent":35,"resets_at":"2026-10-29T23:20:00Z","scope":null,"severity":"normal"},
      {"group":"weekly","kind":"weekly_all","is_active":true,"percent":100,"resets_at":"2026-11-01T13:00:00Z","scope":null,"severity":"critical"},
      {"group":"weekly","kind":"weekly_scoped","is_active":false,"percent":5,"resets_at":"2026-11-01T13:00:00Z","scope":{"model":{"display_name":"Fable","id":null},"surface":null},"severity":"normal"}]}"#;

    fn history(samples: &[(f64, &str, &str)]) -> Vec<u8> {
        let rows: Vec<String> = samples.iter()
            .map(|(t, org, u)| format!(r#"{{"t":{},"org":"{org}","u":{u}}}"#, (t * 1000.0) as i64))
            .collect();
        format!(r#"{{"version":2,"samples":[{}]}}"#, rows.join(",")).into_bytes()
    }

    fn api() -> UsageReport { crate::claude::report(API.as_bytes(), Some("Max 20x".into())).unwrap() }

    fn entry<'a>(report: &'a UsageReport, id: &str) -> &'a Entry { report.entries.iter().find(|e| e.id == id).unwrap() }

    fn reset_sample() -> Sample {
        let data = history(&[
            (1_792_942_786.533, ORG, r#"{"fh":0,"sd":100,"xu":100}"#),
            (1_793_306_196.922, &ORG.to_uppercase(), r#"{"fh":2,"sd":0,"xu":100}"#),
            (1_793_310_000.0, "org-other", r#"{"fh":86,"sd":3}"#),
            (1_792_000_000.0, ORG, r#"{"fh":50,"sd":60}"#),
        ]);
        latest_from(&data, ORG).unwrap()
    }

    #[test]
    fn newest_sample_for_the_organization_keeps_recent_evidence() {
        let sample = reset_sample();
        assert_eq!((sample.session, sample.week), (Some(2.0), Some(0.0)), "newest sample, matched case-insensitively");
        assert!((sample.time - 1_793_306_196.922).abs() < 0.01);
        assert_eq!(sample.earlier.len(), 1, "only the same organization's samples from the last 8 days");
        assert_eq!((sample.earlier[0].session, sample.earlier[0].week), (Some(0.0), Some(100.0)));
        let data = history(&[(1_793_306_196.0, ORG, r#"{"fh":2,"sd":0}"#)]);
        assert!(latest_from(&data, "org-missing").is_none(), "no sample for an unknown organization");
        assert!(latest_from(b"[]", ORG).is_none(), "malformed history is ignored");
        assert!(latest_from(&history(&[(1_793_306_196.0, ORG, r#"{"fh":120,"sd":"x"}"#)]), ORG).is_none(),
                "out-of-range or non-numeric percents are ignored");
    }

    #[test]
    fn a_drop_in_desktops_own_samples_inside_the_api_window_shows_the_reset() {
        let report = api();
        assert_eq!(entry(&report, "claude/weekly_all").window.used, Some(100.0), "the API still reports the old week");
        let fixed = reconcile(report.clone(), Some(&reset_sample()), NOW);
        let week = &entry(&fixed, "claude/weekly_all").window;
        assert_eq!((week.used, week.resets_at, week.duration_min), (Some(0.0), None, Some(10_080)), "week follows Desktop");
        assert_eq!(entry(&fixed, "claude/session"), entry(&report, "claude/session"),
                   "the 5-hour window grew from Desktop's 2% to the API's 35% with no drop, so it stays as read");
        assert_eq!(entry(&fixed, "fable/weekly_scoped"), entry(&report, "fable/weekly_scoped"), "model limits stay as read");
        assert_eq!(fixed.observed_at, Some(reset_sample().time));
        assert_eq!(fixed.quota_source.as_deref(), Some("claude_desktop"));
        assert_eq!(fixed.details[0].label, "From Claude Desktop");
        assert!(fixed.details[0].highlight && fixed.details[0].value.contains("Week 0% (API 100%)"), "{}", fixed.details[0].value);
    }

    #[test]
    fn retained_sample_never_becomes_a_new_observation_and_api_recovery_is_unmodified() {
        let sample = reset_sample();
        let first = reconcile(api(), Some(&sample), NOW);
        let later = reconcile(api(), Some(&sample), NOW + 3_600.0);
        assert_eq!(first.observed_at, later.observed_at);
        let mut recovered = api();
        for entry in recovered.entries.iter_mut().filter(|entry| entry.window.duration_min == Some(10_080)) {
            entry.window = Window::new(Some(5.0), Some(10_080), Some(sample.time + 7.0 * 86_400.0), None);
        }
        assert_eq!(reconcile(recovered.clone(), Some(&sample), NOW), recovered,
            "the earlier high sample is outside the recovered API window");
    }

    #[test]
    fn future_and_non_earlier_evidence_cannot_confirm_a_reset() {
        let mut sample = reset_sample();
        sample.time = NOW + 0.001;
        assert_eq!(reconcile(api(), Some(&sample), NOW), api());
        sample.time = NOW;
        for earlier in &mut sample.earlier { earlier.time = sample.time; }
        assert_eq!(reconcile(api(), Some(&sample), NOW), api());
        for earlier in &mut sample.earlier { earlier.time = sample.time + 1.0; }
        assert_eq!(reconcile(api(), Some(&sample), NOW), api());
    }

    #[test]
    fn ordinary_reads_are_untouched() {
        let report = api();
        let unchanged = |sample: Sample| reconcile(report.clone(), Some(&sample), NOW).entries == report.entries;
        assert!(unchanged(Sample::new(WEEK_RESET - 7.0 * 86_400.0 - 60.0, None, Some(0.0))), "older window is not a reset");
        assert!(unchanged(Sample::new(SESSION_RESET - 3_600.0, Some(34.5), Some(99.5))), "rounding and lag are not a reset");
        assert!(unchanged(Sample::new(NOW + 3_600.0, Some(0.0), Some(0.0))), "a future sample is ignored");
        assert_eq!(reconcile(report.clone(), None, NOW), report, "no Desktop history changes nothing");

        // A sample from earlier in the same window is lower simply because usage grew since.
        let mut early = Sample::new(WEEK_RESET - 5.0 * 86_400.0, Some(2.0), Some(20.0));
        early.earlier = vec![Sample::new(WEEK_RESET - 6.0 * 86_400.0, Some(0.0), Some(10.0))];
        assert!(unchanged(early), "ordinary growth is not a reset");
        assert!(unchanged(Sample::new(SESSION_RESET - 3_600.0, Some(2.0), Some(0.0))), "one lower sample is not evidence");
        let mut before = Sample::new(reset_sample().time, Some(2.0), Some(0.0));
        before.earlier = vec![Sample::new(WEEK_RESET - 7.0 * 86_400.0 - 60.0, Some(0.0), Some(100.0))];
        assert!(unchanged(before), "a high sample from before the API's window is the previous week, not evidence");
    }
}
