//! Display model for the dock, panel and tooltip: all text is formatted here so the web UI only
//! lays it out. Account emails are masked when "Hide account emails" is on.

use crate::activity::{visible_accounts, CachedCodexAccount, ClaudeOwner, Ledger};
use crate::engine::{ClaudeLogin, Reading, State};
use crate::model::{blocks_login, is_main, main_bucket, Entry, PromoKind, Promotion, Provider, QuotaIdentity, Window};
use crate::routing::{work_title, WORK_TYPES};
use crate::runway::{hours, Budget, RunwayState, SessionPace};
use crate::util::{age_text, clock_text, day_key, mask_email, now_secs, remaining_time, reset_date, short_countdown, short_day};
use serde_json::{json, Map, Value};
use std::collections::{BTreeMap, BTreeSet};

fn level(used: Option<f64>) -> &'static str {
    match used {
        Some(u) if u >= 95.0 => "crit",
        Some(u) if u >= 80.0 => "warn",
        Some(_) => "ok",
        None => "none",
    }
}

/// How a meter draws (the iPhone's LimitMeter): health colours only for a current reading; a
/// used-up window is an empty track with a red stop mark ("exhausted"); an older or relayed value is
/// neutral gray ("stale"); a missing one is a dashed track ("unknown"). `fresh` is a usable read
/// (status ok, relayed or not); `current` is a fresh read made here.
fn meter(window: &Window, fresh: bool, current: bool, now: f64) -> &'static str {
    let reset_passed = window.resets_at.is_some_and(|reset| reset <= now);
    match window.used {
        None => "unknown",
        Some(_) if fresh && !reset_passed && window.exhausted() => "exhausted",
        Some(_) if !current || reset_passed => "stale",
        used => level(used),
    }
}

/// The headline is a reading made on this PC that is usable now: neither stale, relayed from
/// another device, nor a reset assumed since the last read (StripState.current).
fn is_current(reading: &Reading, now: f64) -> bool {
    !reading.uncertain(now) && reading.headline_assumed_reset().is_none() && reading.via.is_none()
}

/// How one window of a reading draws. Each is judged on its own: a reset assumed for one is not a
/// current value and says nothing about the others.
fn window_meter(entry: &Entry, reading: &Reading, now: f64) -> &'static str {
    let fresh = reading.status == "ok" && !reading.assumed_resets.contains_key(&entry.id);
    meter(&entry.window, fresh, fresh && reading.via.is_none(), now)
}

/// A last-known value: read by a failed or old read, and not shown as an assumed reset.
fn last_known(entry: &Entry, reading: &Reading, now: f64) -> bool {
    !reading.assumed_resets.contains_key(&entry.id)
        && (reading.status != "ok" || entry.window.resets_at.is_some_and(|reset| reset <= now))
}

/// One login's limit state as the iPhone's LoginBoard derives it. The Week decides how much room
/// a login has, but any current main window that is used up stops the whole login, so an exhausted
/// 5 hours under a healthy Week is "at limit". Antigravity's per-model quotas stop it only when
/// every model is used up; Cursor's included plan never does.
struct Limits<'a> {
    /// Current main windows that are used up and stop the login.
    blocking: Vec<&'a (Entry, String)>,
    /// Current windows at their limit that leave the login usable: model caps, single
    /// Antigravity models and Cursor's included plan.
    caps: Vec<&'a (Entry, String)>,
    /// When the login is back: the latest reset among the blocking windows, only when each has a
    /// reset time and every other window that could block is known and current.
    back_at: Option<f64>,
    /// Antigravity models in the reading, for "1 of 3 models at limit".
    models: usize,
}

fn limits(reading: &Reading, now: f64) -> Limits<'_> {
    limits_of(reading.provider, |entry| reading.status == "ok" && !reading.assumed_resets.contains_key(&entry.id), &reading.windows, now)
}

/// The limit state of one login's windows: a provider's live reading or a saved login's last read.
/// `read` says whether a window has a usable read; nothing older, failed or assumed is current.
fn limits_of(provider: Provider, read: impl Fn(&Entry) -> bool, windows: &[(Entry, String)], now: f64) -> Limits<'_> {
    // Only a usable read is current, and a passed reset may already have refilled a window.
    let current = |entry: &Entry| read(entry) && entry.window.used.is_some()
        && entry.window.resets_at.map_or(true, |reset| reset > now);
    let used_up = |entry: &Entry| current(entry) && entry.window.exhausted();
    let latest = |windows: &[&(Entry, String)], pick: fn(f64, f64) -> f64| windows.iter()
        .map(|(entry, _)| entry.window.resets_at).collect::<Option<Vec<f64>>>()
        .and_then(|resets| resets.into_iter().reduce(pick));
    if provider == Provider::Antigravity {
        // Every model must be known, current and used up: one whose reset passed may have
        // refilled and an unknown one may have room, so either leaves the login usable.
        let models = windows.len();
        let capped: Vec<_> = windows.iter().filter(|(entry, _)| used_up(entry)).collect();
        if capped.is_empty() || capped.len() < models {
            return Limits { blocking: vec![], caps: capped, back_at: None, models };
        }
        // Every model is used up: the login is back as soon as the first one resets.
        let back_at = latest(&capped, f64::min);
        return Limits { blocking: capped, caps: vec![], back_at, models };
    }
    let (blocking, caps): (Vec<_>, Vec<_>) = windows.iter().filter(|(entry, _)| used_up(entry))
        .partition(|(entry, _)| blocks_login(provider, entry));
    let others_current = windows.iter()
        .filter(|(entry, _)| blocks_login(provider, entry) && !used_up(entry))
        .all(|(entry, _)| current(entry));
    let back_at = if others_current { latest(&blocking, f64::max) } else { None };
    Limits { blocking, caps, back_at, models: 0 }
}

impl Limits<'_> {
    fn at_limit(&self) -> bool {
        !self.blocking.is_empty()
    }

    /// "5 hours: at limit · back 14:20", worded as on the iPhone.
    fn blocked_text(&self, provider: Provider, now: f64) -> Option<String> {
        if self.blocking.is_empty() {
            return None;
        }
        let labels = if provider == Provider::Antigravity { "Every model".to_string() }
            else { self.blocking.iter().map(|(_, label)| label.as_str()).collect::<Vec<_>>().join(" and ") };
        // A reset is named only when every blocking window has one, so a window without a reset
        // time never borrows another's.
        let reset = self.blocking.iter().map(|(entry, _)| entry.window.resets_at)
            .collect::<Option<Vec<f64>>>().and_then(|resets| resets.into_iter().reduce(f64::max));
        Some(match (self.back_at, reset) {
            (Some(back), _) => format!("{labels}: at limit · back {}", clock_text(back, now)),
            (None, Some(reset)) => format!("{labels}: at limit · resets {}", clock_text(reset, now)),
            (None, None) => format!("{labels}: at limit · back time unknown"),
        })
    }

    /// The chip and tray form: "at limit · back 14:20".
    fn short_text(&self, now: f64) -> String {
        match self.back_at {
            Some(back) => format!("at limit · back {}", clock_text(back, now)),
            None => "at limit".into(),
        }
    }

    /// One line per limit that is used up without stopping the login.
    fn cap_notes(&self, provider: Provider, now: f64) -> Vec<String> {
        if provider == Provider::Antigravity {
            return if self.caps.is_empty() { vec![] } else {
                vec![format!("{} of {} models at limit · the others are still available", self.caps.len(), self.models)]
            };
        }
        self.caps.iter().map(|(entry, label)| {
            let when = entry.window.resets_at.map(|reset| format!(" · resets {}", clock_text(reset, now))).unwrap_or_default();
            if is_main(provider, entry) {
                format!("{label}: included usage used{when} · bonus or on-demand usage may continue")
            } else {
                format!("{label}: at limit{when} · other limits still apply")
            }
        }).collect()
    }
}

fn percent(value: Option<f64>) -> String {
    value.filter(|v| v.is_finite()).map(|v| format!("{}%", v.round() as i64)).unwrap_or_else(|| "—".into())
}

fn quota_amount(value: f64) -> String {
    if value > 0.0 && value < 0.1 {
        return "<0.1%".into();
    }
    let text = format!("{:.1}", value);
    format!("{}%", text.strip_suffix(".0").unwrap_or(&text))
}

/// Countdown text for a window. An unused window without a reset time has not started yet.
fn reset_summary(window: &crate::model::Window, now: f64) -> String {
    match window.resets_at {
        None if window.used == Some(0.0) => "Not started".into(),
        None => "Reset time unavailable".into(),
        Some(reset) if reset <= now => "Reset unconfirmed".into(),
        Some(reset) => format!("Resets in {}", remaining_time(reset, now)),
    }
}

fn saved_reset_summary(window: &Window, now: f64) -> &'static str {
    match window.resets_at {
        Some(reset) if reset <= now => "Reset unconfirmed",
        Some(_) => "Reported reset",
        None => "Reset time unavailable",
    }
}

fn saved_quota_note(reading: &Reading) -> Option<String> {
    if !reading.saved_quota { return None; }
    let observed = chrono::DateTime::from_timestamp(reading.updated_at?.floor() as i64, 0)?;
    let time = observed.with_timezone(&chrono::Local).format("%Y-%m-%d %H:%M:%S %:z");
    Some(format!("Saved quota · Last read {time} · Current quota unknown"))
}

fn post_date_label(date: f64, now: f64) -> String {
    let _ = now;
    let (day, today, yesterday) = (day_key(date), crate::util::day_key_days_ago(0), crate::util::day_key_days_ago(1));
    if day == today {
        "Today".into()
    } else if day == yesterday {
        "Yesterday".into()
    } else {
        short_day(&day)
    }
}

fn email_text(email: &str, hide: bool) -> String {
    if hide {
        mask_email(email)
    } else {
        email.to_string()
    }
}

fn window_view(entry: &crate::model::Entry, label: &str, reading: &Reading, now: f64) -> Value {
    let budget = if reading.saved_quota { None } else { Budget::new(&entry.window, now) };
    let reset_text = if reading.saved_quota {
        saved_reset_summary(&entry.window, now).to_string()
    } else if reading.provider == Provider::Antigravity && entry.window.resets_at.is_none() {
        "Reset time unavailable".to_string()
    } else if let Some(assumed) = reading.assumed_resets.get(&entry.id) {
        assumed.summary()
    } else {
        reset_summary(&entry.window, now)
    };
    json!({
        "id": entry.id,
        "label": label,
        "used": entry.window.used,
        "used_text": percent(entry.window.used),
        "left_text": percent(entry.window.used.map(|u| 100.0 - u)),
        "reset_text": reset_text,
        "reset_date": entry.window.resets_at.map(reset_date),
        "elapsed": budget.and_then(|b| b.elapsed_fraction).map(|e| (e * 10_000.0).round() / 10_000.0),
        "level": level(entry.window.used),
        "meter": window_meter(entry, reading, now),
        "last_known": last_known(entry, reading, now),
    })
}

fn budget_rows(budget: &Budget, now: f64) -> Vec<Value> {
    let daily = budget.remaining_seconds >= 86_400.0;
    let mut rows = vec![json!({
        "label": if daily { "Daily budget" } else { "Hourly budget" },
        "value": quota_amount(if daily { budget.budget_per_day() } else { budget.budget_per_hour() }),
        "prominent": true,
        "help": format!("Remaining quota divided by time until reset: points of the whole quota available every {}.", if daily { "24 hours" } else { "hour" }),
    })];
    let local = chrono::Local::now();
    let midnight = (local.date_naive() + chrono::Duration::days(1)).and_hms_opt(0, 0, 0).and_then(|n| n.and_local_timezone(chrono::Local).single());
    if let Some(midnight) = midnight {
        let to_midnight = midnight.timestamp() as f64 - now;
        if to_midnight > 0.0 && to_midnight < budget.remaining_seconds {
            rows.push(json!({"label": "Today, from now", "value": quota_amount(budget.remaining_percent * to_midnight / budget.remaining_seconds),
                "help": "Quota available from now until midnight at the budgeted pace."}));
        }
    }
    rows.push(json!({
        "label": if daily { "Average / day" } else { "Average / hour" },
        "value": budget.average_per_day.map(|a| quota_amount(if daily { a } else { a / 24.0 })).unwrap_or_else(|| "—".into()),
        "help": "Average since the window started: usage divided by elapsed time.",
    }));
    if budget.remaining_percent <= 0.0 {
        rows.push(json!({"label": "Quota used up", "value": "Wait for reset", "warning": true}));
    } else if let Some(exhaustion) = budget.projected_exhaustion.filter(|e| e - now < budget.remaining_seconds) {
        rows.push(json!({"label": "Runway at this pace", "value": remaining_time(exhaustion, now), "warning": true,
            "help": "Estimate at the average pace since the window started."}));
    } else if let Some(left) = budget.projected_remaining_at_reset {
        rows.push(json!({"label": "Projected at reset", "value": format!("{} remaining", quota_amount(left))}));
    } else {
        rows.push(json!({"label": "Pace estimate", "value": "Not enough data"}));
    }
    rows
}

/// The runway's short and full text. Cursor's included plan running out does not stop the login
/// (bonus or on-demand usage may continue), so it reads "Plan used" as on the iPhone, never "Used up".
fn runway_text(reading: &Reading, runway: &crate::runway::Runway) -> (String, String) {
    if runway.state == RunwayState::Exhausted && reading.provider == Provider::Cursor {
        return ("Plan used".into(), format!("Plan used · resets in {}", hours(runway.hours_to_reset)));
    }
    (runway.short_summary(), runway.summary())
}

fn runway_chip(reading: &Reading, now: f64) -> Value {
    if let Some(note) = saved_quota_note(reading) {
        let used = reading.headline_entry().and_then(|(entry, _)| entry.window.used);
        let text = used.map_or_else(|| "Quota unknown".into(), |used| format!("{} last known", percent(Some(100.0 - used))));
        return json!({"id": reading.provider.id(), "text": text, "state": "unknown", "help": note});
    }
    let runway = reading.runway(now);
    let limits = limits(reading, now);
    let beyond_plan = runway.as_ref().map(|r| r.state == RunwayState::Exhausted).unwrap_or(false) && reading.has_bonus();
    let (text, state) = match &runway {
        // Current blocking evidence decides the chip even when the Week gives no runway (its reset
        // has just passed, or it has no reset time). `limits` needs a usable read, so never an error.
        None if limits.at_limit() => match &reading.via {
            Some(via) => (format!("at limit · via {via}"), "relayed"),
            None => (limits.short_text(now), "at_limit"),
        },
        None if reading.status == "error" && reading.via.is_none() => match &reading.fix {
            Some(crate::model::Fix::RenewClaude) => ("sign-in needed".to_string(), "error"),
            Some(crate::model::Fix::OpenApp(_)) => ("not running".to_string(), "unknown"),
            None => ("unavailable".to_string(), "unknown"),
        },
        None => ("—".to_string(), "unknown"),
        // Another device's reading is never shown as this login's current state.
        Some(r) if reading.via.is_some() => {
            let value = if limits.at_limit() { "at limit".to_string() } else { percent(Some(r.remaining_percent)) };
            (format!("{value} · via {}", reading.via.as_deref().unwrap_or_default()), "relayed")
        }
        Some(_) if limits.at_limit() => (limits.short_text(now), "at_limit"),
        Some(_) if beyond_plan => ("beyond plan · bonus".to_string(), "bonus"),
        Some(r) if !limits.caps.is_empty() && reading.provider == Provider::Antigravity => {
            (format!("{} · {} of {} at limit", percent(Some(r.remaining_percent)), limits.caps.len(), limits.models), "tight")
        }
        // Cursor's included plan running out does not stop the login.
        Some(r) if r.state == RunwayState::Exhausted && reading.provider == Provider::Cursor => (format!("plan used · {}", hours(r.hours_to_reset)), "tight"),
        Some(r) if r.state == RunwayState::Exhausted => (format!("used up · {}", hours(r.hours_to_reset)), "exhausted"),
        // A used-up limit that leaves the login usable is never "ok" (the iPhone's Plan used / Cap at limit).
        Some(r) if !limits.caps.is_empty() => {
            let plan = limits.caps.iter().any(|(entry, _)| is_main(reading.provider, entry));
            (if plan { format!("plan used · {}", hours(r.hours_to_reset)) } else { format!("{} · cap at limit", percent(Some(r.remaining_percent))) }, "tight")
        }
        // The Week decides how much room is left; pace only qualifies a healthy Week.
        Some(r) => match (level(Some(100.0 - r.remaining_percent)), r.state) {
            ("crit", _) => (format!("{} · nearly out", percent(Some(r.remaining_percent))), "nearly_out"),
            ("warn", _) => (format!("{} · low", percent(Some(r.remaining_percent))), "low"),
            (_, RunwayState::Tight) => (format!("empties {}", hours(r.hours_to_empty.unwrap_or(0.0))), "tight"),
            _ => (format!("{} · ok", percent(Some(r.remaining_percent))), "ok"),
        },
    };
    let label = reading.headline_entry().map(|(_, l)| l.clone()).unwrap_or_default();
    let blocked = limits.blocked_text(reading.provider, now).map(|text| format!("\n{text}")).unwrap_or_default();
    let help = match &runway {
        Some(r) => format!("{} · {}\n{}{blocked}{}", reading.provider.name(), label, runway_text(reading, r).1,
            reading.via.as_ref().map(|via| format!("\nReading from {via}")).unwrap_or_default()),
        None => format!("{}: runway unknown{blocked}{}", reading.provider.name(), reading.error.as_ref().map(|e| format!("\n{e}")).unwrap_or_default()),
    };
    json!({"id": reading.provider.id(), "text": text, "state": state, "help": help})
}

fn codex_credits_view(credits: Option<&crate::model::CodexCredits>, stale: bool) -> Value {
    let stale = stale || credits.is_some_and(|c| c.stale);
    let label = credits.map(|c| c.label()).unwrap_or_else(|| "Unavailable".into());
    json!({"text": if stale && credits.is_some() { format!("{label} · Out of date") } else { label },
        "stale": stale && credits.is_some(),
        "help": "Provider-reported credits for this Codex account, separate from quota percentages and banked usage resets. No currency or token conversion is assumed."})
}

fn account_view(account: &CachedCodexAccount, provider: Provider, now: f64, hide: bool) -> Value {
    let stale = account.source_unavailable || !account.updated_at.is_finite() || now - account.updated_at > 600.0 || now < account.updated_at;
    // Each saved login gets the live login's limit rules, from its own read while that is current.
    let entries: Vec<(Entry, String)> = account.entries.iter().map(|e| (e.clone(), e.window.label())).collect();
    let limits = limits_of(provider, |_| !stale && !account.quota_unconfirmed && !account.awaits_announced_reset(now), &entries, now);
    json!({
        "email": email_text(&account.email, hide),
        "device": account.device,
        "plan": account.plan,
        "account_type": account.account_type,
        "workspace": if hide { None } else { account.workspace.as_deref() },
        "age": age_text(account.updated_at, now),
        "stale": stale,
        "codex_credits": codex_credits_view(account.codex_credits.as_ref(), stale),
        "at_limit": limits.at_limit(),
        "blocked": limits.blocked_text(provider, now),
        "windows": account.windows(now).iter().map(|w| json!({
            "label": w.entry.window.label(),
            "used": w.used,
            "left_text": if account.quota_unconfirmed { "Unknown".to_string() } else if w.refilled { "Unknown".to_string() } else if stale {
                format!("{} then", percent(w.used.map(|u| 100.0 - u)))
            } else { format!("{} left", percent(w.used.map(|u| 100.0 - u))) },
            "refilled": w.refilled,
            "help": if account.quota_unconfirmed {
                format!("Claude Desktop showed a reset that conflicts with this later API reading. Current capacity is unknown. Last reported {} used{}.",
                    percent(w.entry.window.used), w.entry.window.resets_at.map(|date| format!(" · reported reset {}", reset_date(date))).unwrap_or_default())
            } else if w.refilled {
                format!("Reset since this account was last read; current usage is unknown. Last reported {} used{}.",
                    percent(w.entry.window.used), w.entry.window.resets_at.map(|date| format!(" · reported reset {}", reset_date(date))).unwrap_or_default())
            } else {
                format!("Last read {}; capacity may have changed. {}{}", age_text(account.updated_at, now),
                    reset_summary(&w.entry.window, now), w.entry.window.resets_at.map(|r| format!(" · {}", reset_date(r))).unwrap_or_default()) },
        })).collect::<Vec<_>>(),
    })
}

/// A Claude Code sign-in's own state on an account row: its folder and whether its last read
/// worked, with a Renew action for an expired sign-in.
fn login_view(login: &ClaudeLogin, state: &State) -> Value {
    let error = login.result.as_ref().err();
    let status = match error {
        None => "ok",
        Some(error) if error.retry_at.is_some() => "cooldown",
        Some(error) if error.login_expired => "expired",
        Some(_) if login.can_sign_in() => "signed_out",
        Some(_) => "error",
    };
    json!({
        "dir": login.login.key(),
        "name": login.login.name(),
        "status": status,
        "error": error.map(|error| error.message.as_str()),
        "retry_at": error.and_then(|error| error.retry_at).map(crate::util::iso),
        "renewable": login.can_sign_in(),
        "generation": login.can_sign_in().then(|| state.claude_action_generation()),
        "renewing": state.renewing.as_deref() == Some(login.login.dir.as_path()),
    })
}

fn account_pool(reading: &Reading, accounts: &[CachedCodexAccount], now: f64) -> Option<Value> {
    if !matches!(reading.provider, Provider::Codex | Provider::Claude) { return None; }
    #[derive(Default)]
    struct WindowPool { label: String, recent: usize, observed: usize, oldest_at: Option<f64> }
    let saved = accounts.iter().filter(|account| !reading.supersedes_legacy_claude_account(account));
    let saved_live = saved.clone().find(|account| reading.matches_saved_account(account));
    let live = reading.account_id().is_some() && !reading.legacy_claude_superseded(accounts);
    let use_live = live && saved_live.map_or(true, |account| {
        !reading.uncertain(now) && reading.updated_at.unwrap_or(0.0) >= account.updated_at
    });
    let total = saved.clone().count() + usize::from(live && saved_live.is_none());
    if total <= 1 { return None; }
    let mut windows: std::collections::BTreeMap<i64, WindowPool> = std::collections::BTreeMap::new();
    let mut add = |entries: Vec<&Entry>, updated_at: Option<f64>, current: bool| {
        let Some(at) = updated_at else { return };
        let age = now - at;
        if age < -60.0 { return; }
        let recent = current && (0.0..=600.0).contains(&age);
        let mut best: std::collections::BTreeMap<i64, (String, f64)> = std::collections::BTreeMap::new();
        for entry in entries {
            let (Some(duration), Some(used)) = (entry.window.duration_min, entry.window.used) else { continue };
            if entry.window.resets_at.map(|reset| reset <= now).unwrap_or(age > 600.0) { continue; }
            let candidate = best.entry(duration).or_insert_with(|| (entry.window.label(), used));
            if used > candidate.1 { *candidate = (entry.window.label(), used); }
        }
        for (duration, (label, _used)) in best {
            let pool = windows.entry(duration).or_default();
            pool.label = label;
            pool.observed += 1;
            pool.oldest_at = Some(pool.oldest_at.map_or(at, |old| old.min(at)));
            if recent {
                pool.recent += 1;
            }
        }
    };
    if use_live {
        if let Some(main) = main_bucket(reading.windows.iter().map(|(entry, _)| entry)) {
            // A reset assumed since the last read is not an observation.
            add(reading.windows.iter().filter(|(entry, _)| entry.bucket_id == main && !reading.assumed_resets.contains_key(&entry.id)).map(|(entry, _)| entry).collect(),
                reading.updated_at, reading.status == "ok");
        }
    }
    for account in saved.filter(|account| !use_live || !reading.matches_saved_account(account)) {
        add(account.windows(now).iter().filter(|window| window.used.is_some()).map(|window| window.entry).collect(), Some(account.updated_at), !account.source_unavailable && !account.quota_unconfirmed && !account.awaits_announced_reset(now));
    }
    let rows: Vec<Value> = windows.into_iter().map(|(duration, pool)| json!({
        "label": pool.label, "duration_min": duration, "total": total,
        "recent": pool.recent, "observed": pool.observed,
        "unknown": total - pool.observed, "saved": pool.observed - pool.recent,
        "oldest_read": pool.oldest_at.map(|at| age_text(at, now)),
    })).collect();
    let headline = rows.first().cloned().unwrap_or_else(|| json!({
        "recent": 0, "observed": 0,
    }));
    Some(json!({
        "total": total, "known": headline["observed"], "recent": headline["recent"],
        "unknown": total - headline["observed"].as_u64().unwrap_or(0) as usize,
        "windows": rows,
        "basis": "Plans and reset windows may differ. Compare each login's percentage; saved readings are not current capacity.",
    }))
}

/// The card's limit lines: at limit first, then limits used up without stopping the login (not
/// while Cursor serves bonus usage, which has its own line), then a shorter main window that is
/// nearly out while the Week still decides. A relayed reading says whose it is.
fn limit_notes(reading: &Reading, limits: &Limits, beyond_plan: bool, now: f64) -> Vec<Value> {
    let via = reading.via.as_ref().map(|via| format!(" · via {via}")).unwrap_or_default();
    let mut notes: Vec<Value> = limits.blocked_text(reading.provider, now).into_iter()
        .map(|text| json!({"text": text + &via, "tone": "crit"})).collect();
    if !beyond_plan {
        notes.extend(limits.cap_notes(reading.provider, now).into_iter().map(|text| json!({"text": text + &via, "tone": "warn"})));
    }
    if !limits.at_limit() && reading.status == "ok" {
        let nearly_out = reading.windows.iter().filter(|(entry, _)| is_main(reading.provider, entry)
            && Some(&entry.id) != reading.headline.as_ref() && !entry.window.exhausted() && level(entry.window.used) == "crit"
            && entry.window.resets_at.map_or(true, |reset| reset > now));
        notes.extend(nearly_out.map(|(entry, label)| {
            let reset = entry.window.resets_at.map(|reset| format!("resets {}", clock_text(reset, now))).unwrap_or_else(|| "no reset time".into());
            json!({"text": format!("{label} nearly out · {reset}{via}"), "tone": "warn"})
        }));
    }
    notes
}

pub(crate) fn quota_labels(state: &State, extra: impl IntoIterator<Item = QuotaIdentity>) -> BTreeMap<QuotaIdentity, String> {
    let ids: BTreeSet<_> = state.quota_accounts.rows().map(|row| row.identity.clone())
        .chain(state.cursor_activity_accounts.accounts.keys().cloned().map(QuotaIdentity::Cursor))
        .chain(extra).collect();
    let base = |identity: &QuotaIdentity| match identity {
        QuotaIdentity::Cursor(subject) => {
            let last = subject.rsplit('|').next().unwrap_or(subject);
            let suffix: String = last.chars().rev().take(10).collect::<Vec<_>>().into_iter().rev().collect();
            // A short, unqualified subject is still the entire account identifier.
            (!suffix.is_empty() && suffix != *subject).then(|| format!("Cursor account · {suffix}"))
        }
        QuotaIdentity::Antigravity(email) => Some(email.to_string()),
    };
    let mut counts = BTreeMap::new();
    for identity in &ids { if let Some(label) = base(identity) { *counts.entry(label).or_insert(0) += 1; } }
    let mut numbers = BTreeMap::new();
    ids.into_iter().map(|identity| {
        let index = numbers.entry(identity.provider()).or_insert(0);
        *index += 1;
        let label = match base(&identity).filter(|_| !state.settings.hide_emails) {
            Some(label) if counts[&label] > 1 => format!("{label} · {index}"),
            Some(label) => label,
            None => format!("{} account {index}", identity.provider().name()),
        };
        (identity, label)
    }).collect()
}

fn retained_quota_card(state: &State, reading: &Reading, labels: &BTreeMap<QuotaIdentity, String>, now: f64) -> Option<Value> {
    if !crate::model::uses_typed_quota(reading.provider) { return None; }
    let rows: Vec<_> = state.quota_accounts.rows().filter(|row| row.identity.provider() == reading.provider).map(|row| {
        let current = !reading.saved_quota && reading.via.is_none() && reading.quota_identity.as_ref() == Some(&row.identity);
        let stale = !row.available || row.observed_at > now || now - row.observed_at > 600.0;
        let windows: Vec<_> = row.entries().iter().map(|entry| {
            let window = &entry.window;
            let reset = window.resets_at;
            let reset_passed = reset.is_some_and(|reset| reset <= now);
            let remaining = window.used.map(|used| 100.0 - used);
            json!({
                "label": snapshot_quota_label(entry, reading.provider),
                "remaining": if reset_passed { None } else { remaining },
                "last_remaining": remaining,
                "reset": reset.map(reset_date),
                "reset_passed": reset_passed,
            })
        }).collect();
        json!({"account": labels[&row.identity], "plan": row.plan, "current": current, "available": row.available,
            "stale": stale, "observed": row.observed_at, "windows": windows})
    }).collect();
    Some(json!({"rows": rows, "warning": state.quota_accounts_warning}))
}

fn snapshot_quota_label(entry: &Entry, provider: Provider) -> String {
    if provider == Provider::Antigravity { entry.window.label() }
    else if entry.bucket_id != "cursor" { entry.bucket_name.clone() }
    else { entry.window.label() }
}

fn card(state: &State, reading: &Reading, codex_accounts: &[CachedCodexAccount], claude_accounts: &[CachedCodexAccount], now: f64) -> Value {
    let accounts = if reading.provider == Provider::Claude { claude_accounts } else { codex_accounts };
    let hide = state.settings.hide_emails;
    let quota_labels = quota_labels(state, reading.quota_identity.clone());
    let quota_label = reading.quota_identity.as_ref().and_then(|identity| quota_labels.get(identity)).cloned();
    let density = state.settings.density.as_str();
    let headline = reading.headline_entry();
    let uncertain = reading.uncertain(now);
    let runway = reading.runway(now);
    let limits = limits(reading, now);
    let beyond_plan = runway.as_ref().map(|r| r.state == RunwayState::Exhausted).unwrap_or(false) && reading.has_bonus();
    let runway_view = runway.as_ref().map(|r| {
        let show = r.state != RunwayState::Ok || (r.pace_ratio.is_some() && density != "compact");
        let (short, summary) = runway_text(reading, r);
        json!({
            "state": r.state.id(), "short": short, "summary": summary,
            "pace": r.pace_ratio.map(|p| format!("{:.1}× pace", p)), "show": show && !beyond_plan && !limits.at_limit(),
        })
    });
    let limit_notes = limit_notes(reading, &limits, beyond_plan, now);
    let others: Vec<Value> = reading.windows.iter().filter(|(e, _)| Some(&e.id) != reading.headline.as_ref()).map(|(e, l)| window_view(e, l, reading, now)).collect();
    let budget = if density == "expanded" && !uncertain && !beyond_plan {
        headline.and_then(|(e, _)| Budget::new(&e.window, now)).map(|b| budget_rows(&b, now))
    } else {
        None
    };
    let resets = (reading.provider == Provider::Codex && reading.via.is_none()).then(|| {
        match reading.available_resets {
            Some(count) => {
                let stale = reading.status != "ok";
                json!({"text": if stale { format!("{count} · Out of date") } else { format!("{count} available") },
                       "tone": if stale { "warn" } else if count > 1 { "good" } else { "crit" }})
            }
            None => json!({"text": "Unavailable", "tone": "none"}),
        }
    });
    let claude_logins: &[ClaudeLogin] = if reading.provider == Provider::Claude { &state.claude_logins } else { &[] };
    let retry_at = claude_logins.iter().find(|row| row.headline)
        .and_then(|row| row.result.as_ref().err()?.retry_at).map(crate::util::iso);
    let other_accounts: Vec<Value> = if matches!(reading.provider, Provider::Codex | Provider::Claude) && density != "compact" && (accounts.len() > 1 || claude_logins.len() > 1) {
        let mut unmatched: Vec<&ClaudeLogin> = claude_logins.iter().collect();
        let mut logins: Vec<&CachedCodexAccount> = accounts.iter()
            .filter(|account| !account.entries.is_empty() && !reading.supersedes_legacy_claude_account(account)).collect();
        logins.sort_by(|a, b| (&a.plan, &a.account_type, &a.email).cmp(&(&b.plan, &b.account_type, &b.email)));
        let mut rows: Vec<Value> = logins.into_iter().map(|a| {
            let mut value = account_view(a, reading.provider, now, hide);
            if reading.provider != Provider::Codex { value["codex_credits"] = Value::Null; }
            value["current"] = json!(reading.matches_saved_account(a));
            if let Some(index) = unmatched.iter().position(|login| login.matches_saved_account(a)) {
                value["login"] = login_view(unmatched.remove(index), state);
            }
            value
        }).collect();
        // Sign-ins with no saved reading yet (never read, or expired before their first read).
        rows.extend(unmatched.into_iter().map(|login| json!({
            "email": login.identity.as_ref().map(|i| email_text(&i.email, hide)).unwrap_or_else(|| login.login.name()),
            "device": null, "plan": null, "account_type": login.identity.as_ref().and_then(|i| i.account_type.clone()),
            "workspace": if hide { None } else { login.identity.as_ref().and_then(|i| i.workspace.clone()) },
            "age": "never read", "stale": true, "windows": [], "current": login.headline, "login": login_view(login, state),
        })));
        rows
    } else {
        vec![]
    };
    let stale_note = if !reading.saved_quota && reading.error.is_none() && uncertain && reading.headline.is_some() {
        let reset_pending = reading.reset_pending(now);
        Some(if reset_pending { "Reset unconfirmed. Stats paused." } else { "Data is out of date. Stats paused." })
    } else {
        None
    };
    json!({
        "id": reading.provider.id(),
        "name": reading.provider.name(),
        "plan": reading.plan,
        "account": quota_label.or_else(|| reading.account.as_ref().map(|a| email_text(a, hide))),
        "saved_quota_note": saved_quota_note(reading),
        "retained_quota": retained_quota_card(state, reading, &quota_labels, now),
        "status": reading.status,
        "error": reading.error,
        "retry_at": retry_at,
        "fix": reading.fix.as_ref().and_then(|fix| {
            if fix == &crate::model::Fix::RenewClaude {
                state.claude_headline_sign_in().map(|dir| json!({
                    "title": fix.title(), "dir": dir, "generation": state.claude_action_generation()
                }))
            } else {
                Some(json!({"title": fix.title()}))
            }
        }),
        "claude_generation": (reading.provider == Provider::Claude).then(|| state.claude_action_generation()),
        "renewing": reading.provider == Provider::Claude && state.renewing.is_some(),
        "login_basis": if reading.provider == Provider::Claude { state.claude_basis.clone() } else { None },
        "desktop_unlinked": reading.provider == Provider::Claude && state.claude_desktop_unlinked,
        // One-time setup offered while Desktop's account has no sign-in here; the label is its email when known.
        "desktop_setup": if reading.provider == Provider::Claude {
            state.claude_desktop_setup.as_ref().map(|(_, email)| email.clone().unwrap_or_else(|| "Claude Desktop's account".into()))
        } else { None },
        "via": reading.via,
        "refreshing": reading.refreshing,
        "uncertain": uncertain,
        "stale_note": stale_note,
        "updated": reading.updated_at.map(|u| age_text(u, now)),
        "headline": headline.map(|(e, l)| window_view(e, l, reading, now)),
        "at_limit": limits.at_limit(),
        "limit_notes": limit_notes,
        "runway": runway_view,
        "five_hour_pace": pace_view(reading, now),
        "beyond_plan": beyond_plan,
        "others": others,
        "details": reading.details.iter().map(|d| json!({"label": d.label, "value": d.value, "highlight": d.highlight, "help": d.help})).collect::<Vec<_>>(),
        "budget": budget,
        "resets": resets,
        "codex_credits": (reading.provider == Provider::Codex).then(|| codex_credits_view(reading.codex_credits.as_ref(), reading.status != "ok")),
        "accounts": other_accounts,
        "account_pool": account_pool(reading, accounts, now),
        "accounts_title": format!("{} accounts by plan and type", reading.provider.name()),
    })
}

/// The 5-hour pace for the overview card and the dock, shown in every density.
fn pace_view(reading: &Reading, now: f64) -> Option<Value> {
    reading.five_hour_pace(now).map(|p| json!({"text": p.text(), "glance": p.glance(), "tone": p.tone(), "help": SessionPace::HELP}))
}

fn dock_item(reading: &Reading, now: f64) -> Value {
    let headline = reading.headline_entry();
    let used = headline.and_then(|(e, _)| e.window.used);
    let runway = reading.runway(now);
    let limits = limits(reading, now);
    let current = is_current(reading, now);
    let assumed = reading.headline_assumed_reset().map(|reset| reset.summary());
    let blocked = limits.blocked_text(reading.provider, now);
    let mut lines: Vec<String> = Vec::new();
    // Indices of lines the tooltip shows as warnings, and of those that stop the login (critical).
    let mut alerts: Vec<usize> = Vec::new();
    let mut crit: Vec<usize> = Vec::new();
    if let Some(text) = &blocked {
        alerts.push(lines.len());
        crit.push(lines.len());
        lines.push(text.clone());
    }
    if let Some((entry, _)) = headline {
        let left = percent(used.map(|u| 100.0 - u));
        lines.push(if reading.saved_quota { format!("{left} remaining at last read") }
            else { format!("{} used · {left} left", percent(used)) });
        let reset = if reading.saved_quota {
            let summary = saved_reset_summary(&entry.window, now);
            entry.window.resets_at.map_or_else(|| summary.into(), |reset| format!("{summary} · {}", reset_date(reset)))
        } else if let Some(assumed) = &assumed {
            assumed.clone()
        } else {
            let mut reset = reset_summary(&entry.window, now);
            if let Some(date) = entry.window.resets_at.filter(|r| *r > now).map(reset_date) {
                reset += &format!(" · {date}");
            }
            reset
        };
        lines.push(reset);
    }
    if reading.provider == Provider::Codex && (reading.codex_credits.is_some() || headline.is_none()) {
        let credits = codex_credits_view(reading.codex_credits.as_ref(), reading.status != "ok");
        if credits["text"] != "Unavailable" || headline.is_none() {
            lines.push(format!("Codex credits: {}", credits["text"].as_str().unwrap_or("Unavailable")));
        }
    }
    let short = reading.short_entry();
    if let Some((entry, label)) = short {
        let mut text = format!("{label}: {} used", percent(entry.window.used));
        if let Some(assumed) = short.as_ref().and_then(|(e, _)| reading.assumed_resets.get(&e.id)) {
            text += &format!(" · {}", assumed.summary().to_lowercase());
        } else if !reading.saved_quota && entry.window.resets_at.is_some() {
            text += &format!(" · {}", reset_summary(&entry.window, now).to_lowercase());
        }
        // The headline's own "Last known" line is absent while its reset is assumed.
        if assumed.is_some() && last_known(entry, reading, now) {
            text += " · last known";
        }
        if !reading.saved_quota && matches!(level(entry.window.used), "warn" | "crit") {
            alerts.push(lines.len());
        }
        lines.push(text);
    }
    if let Some(runway) = &runway {
        let mut text = runway_text(reading, runway).1;
        if let Some(pace) = runway.pace_ratio {
            text += &format!(" · {:.1}× pace", pace);
        }
        if runway.state != RunwayState::Ok {
            alerts.push(lines.len());
        }
        lines.push(text);
    }
    let pace = reading.five_hour_pace(now);
    if let Some(pace) = &pace {
        if pace.tone() == "ahead" {
            alerts.push(lines.len());
        }
        lines.push(format!("5-hour pace · {}", pace.text()));
    }
    let beyond_plan = reading.has_bonus() && runway.as_ref().map(|r| r.state == RunwayState::Exhausted).unwrap_or(false);
    if beyond_plan {
        lines.push("Beyond plan: Cursor is serving bonus usage".into());
    } else {
        for note in limits.cap_notes(reading.provider, now) {
            alerts.push(lines.len());
            lines.push(note);
        }
    }
    // Older and relayed readings say so, so the tooltip never presents them as current.
    let saved_note = saved_quota_note(reading);
    if let Some(note) = &saved_note {
        lines.push(note.clone());
    } else if reading.uncertain(now) && reading.error.is_none() && headline.is_some() {
        alerts.push(lines.len());
        lines.push(format!("Last known · read {}", reading.updated_at.map(|at| age_text(at, now)).unwrap_or_else(|| "at an unknown time".into())));
    }
    if let Some(via) = &reading.via {
        lines.push(format!("Reading from {via}{}", reading.updated_at.map(|at| format!(" · {}", age_text(at, now))).unwrap_or_default()));
    }
    if let Some(error) = &reading.error {
        alerts.push(lines.len());
        lines.push(error.clone());
    }
    let title = match headline {
        Some((_, label)) => format!("{} · {}", reading.provider.name(), label),
        None => reading.provider.name().to_string(),
    };
    json!({
        "id": reading.provider.id(),
        "name": reading.provider.name(),
        "used": used,
        "left_text": if headline.is_some() { percent(used.map(|u| 100.0 - u)) } else { "—".into() },
        "level": level(used),
        "meter": headline.map_or("unknown", |(e, _)| window_meter(e, reading, now)),
        "current": current,
        "at_limit": limits.at_limit(),
        "blocked": limits.at_limit().then(|| limits.short_text(now)),
        "via": reading.via,
        "saved_quota_note": saved_note,
        "assumed_reset": assumed,
        "faded": reading.uncertain(now) || assumed.is_some(),
        "error": reading.error.is_some() && reading.via.is_none() && headline.is_none(),
        "refreshing": reading.refreshing,
        "runway": runway.map(|r| r.state.id()),
        "pace": pace_view(reading, now),
        "sub": short.map(|(e, label)| json!({"used": e.window.used, "level": level(e.window.used),
            "meter": window_meter(e, reading, now), "label": label})),
        // Detailed dock: the headline window's countdown and usable Codex credits.
        "reset_short": headline.filter(|_| !reading.saved_quota).and_then(|(e, _)| e.window.resets_at).and_then(|r| short_countdown(r, now)),
        "credits_short": if reading.provider == Provider::Codex { reading.codex_credits.as_ref().and_then(|c| c.short_label()) } else { None },
        "tip": {"title": title, "plan": reading.plan, "lines": lines, "alerts": alerts, "crit": crit},
    })
}

fn promotion_view(promotion: &Promotion, now: f64) -> Value {
    let when = match (promotion.expires, promotion.date) {
        (Some(expires), _) if promotion.actionable => Some(format!("until {}", short_day(&day_key(expires)))),
        (_, Some(date)) => Some(post_date_label(date, now)),
        _ => None,
    };
    let icon = match promotion.kind {
        PromoKind::Credit => "gift",
        PromoKind::Reset => "reset",
        PromoKind::Bonus => "spark",
        PromoKind::Announcement => "news",
    };
    // A reset the feed announced for every account: the panel marks it on the token chart and says
    // it under the overview. Scoped resets carry their scope in the title (promo.rs) and never count.
    let universal = promotion.kind == PromoKind::Announcement && promotion.title == "Limits reset";
    json!({
        "id": promotion.id, "provider": promotion.provider.id(), "kind": promotion.kind.id(), "icon": icon,
        "title": promotion.title, "value": promotion.value, "when": when, "url": promotion.url, "actionable": promotion.actionable,
        "date": promotion.date, "universal": universal,
    })
}

/// The newest official update per enabled provider for the "What's new" strip (WhatsNewStrip in
/// OfficialUpdatesView.swift). Reads the saved feed states only; fetching keeps its own schedule.
fn whats_new_view(state: &State, now: f64) -> Vec<Value> {
    let enabled = state.enabled();
    crate::official_updates::Updates::sources(&enabled)
        .map(|source| {
            let feed = state.official_updates.state(source);
            let stale = feed.failed || feed.last_success.is_some_and(|t| now - t > 86_400.0);
            let item = feed.items.first().map(|item| {
                let badge = if now - item.date <= 7.0 * 86_400.0 {
                    Some("NEW")
                } else if item.is_feature() {
                    Some(if item.is_model() { "MODEL" } else { "FEATURE" })
                } else {
                    None
                };
                json!({"title": item.title, "summary": item.summary, "url": item.url, "date": item.date,
                    "when": post_date_label(item.date, now), "badge": badge})
            });
            let status = if feed.loading { "checking feed…" } else if feed.failed { "feed unavailable" } else { "no updates yet" };
            json!({
                "source": source.id(), "provider": source.provider().id(), "title": source.title(),
                "attribution": source.attribution(), "history_url": source.history_url(),
                "item": item, "stale": stale, "status": status,
            })
        })
        .collect()
}

fn cached_overrides() -> Value {
    type Stamp = Option<(std::time::SystemTime, u64)>;
    static CACHE: std::sync::Mutex<Option<(std::path::PathBuf, Stamp, Value)>> = std::sync::Mutex::new(None);
    let path = crate::util::app_data_dir().join("overrides.json");
    let stamp: Stamp = match std::fs::metadata(&path) {
        Ok(meta) => match meta.modified() {
            Ok(mtime) => Some((mtime, meta.len())),
            Err(_) => return crate::util::read_overrides_at(&path),
        },
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => None,
        Err(_) => return crate::util::read_overrides_at(&path),
    };
    let settled = stamp.map_or(true, |(mtime, _)| {
        mtime.checked_add(std::time::Duration::from_secs(2))
            .is_some_and(|t| t <= std::time::SystemTime::now())
    });
    if settled {
        let guard = CACHE.lock().unwrap_or_else(|p| p.into_inner());
        if let Some((cached_path, cached_stamp, cached_val)) = guard.as_ref() {
            if cached_path == &path && cached_stamp == &stamp {
                return cached_val.clone();
            }
        }
    }
    let fresh = if stamp.is_none() { json!({}) } else { crate::util::read_overrides_at(&path) };
    if settled {
        let mut guard = CACHE.lock().unwrap_or_else(|p| p.into_inner());
        *guard = Some((path, stamp, fresh.clone()));
    }
    fresh
}

fn cached_zone_day_bounds(zone: &str, now: f64) -> Option<Value> {
    static CACHE: std::sync::Mutex<BTreeMap<String, (String, Value)>> = std::sync::Mutex::new(BTreeMap::new());
    let timezone = jiff::tz::TimeZone::get(zone).ok()?;
    let stamp = jiff::Timestamp::from_second(now.floor() as i64).ok()?;
    let today = stamp.to_zoned(timezone.clone()).date();
    let today_label = today.to_string();
    {
        let guard = CACHE.lock().unwrap_or_else(|p| p.into_inner());
        if let Some((cached_day, cached_bounds)) = guard.get(zone) {
            if cached_day == &today_label {
                return Some(cached_bounds.clone());
            }
        }
    }
    let mut date = today;
    let mut keyer = crate::util::DayKeyer::with_zone(Some(timezone.clone()));
    let mut bounds = Map::new();
    for _ in 0..371 {
        if let Ok(start) = date.to_zoned(timezone.clone()) {
            if let Some(bucket) = keyer.bucket(start.timestamp().as_second() as f64) {
                if bucket.label == date.to_string() {
                    bounds.insert(bucket.label, json!([bucket.start, bucket.end]));
                }
            }
        }
        let Ok(previous) = date.yesterday() else { break };
        date = previous;
    }
    let result = Value::Object(bounds);
    let mut guard = CACHE.lock().unwrap_or_else(|p| p.into_inner());
    if guard.len() >= 16 && !guard.contains_key(zone) {
        guard.clear();
    }
    guard.insert(zone.to_string(), (today_label, result.clone()));
    Some(result)
}

/// Slim dock/tooltip payload (`dock-state`) so hidden-panel updates skip full card/burn/routing construction.
pub fn dock_view(state: &State) -> Value {
    let now = now_secs();
    let readings = state.readings(now);
    let displayed: Vec<_> = readings.iter().cloned().map(|reading| state.with_saved_quota(reading, now)).collect();
    let refreshing = readings.iter().any(|r| r.refreshing) || state.running.iter().any(|j| j.starts_with("scan") || *j == "cursor-events");
    let badge = state.promotions(&readings, true).iter().filter(|p| p.actionable).count();
    let mut value = json!({
        "theme": {"light": crate::win::light_theme(), "accent": crate::win::accent_color()},
        "settings": {
            "dock_mode": state.settings.dock_mode,
            "ring_only": state.settings.ring_only,
            "pinned": state.settings.pinned,
            "panel_opacity": state.settings.panel_opacity,
        },
        "dock": displayed.iter().map(|r| dock_item(r, now)).collect::<Vec<_>>(),
        "refreshing": refreshing,
        "badge": badge,
    });
    calibration_headline(&mut value, state, &displayed, now);
    value
}

pub fn view(state: &State, extra: &Value) -> Value {
    let now = now_secs();
    let readings = state.readings(now);
    let displayed: Vec<_> = readings.iter().cloned().map(|reading| state.with_saved_quota(reading, now)).collect();
    // A superseded email-only login is history, not another login to list, count or route to.
    let accounts = visible_accounts(&state.merged_accounts_for(Provider::Codex, false));
    let claude_accounts = visible_accounts(&state.merged_accounts_for(Provider::Claude, false));
    let promotions = state.promotions(&readings, true);
    let work = state.settings.work_type.clone();
    let limit = if state.settings.density == "compact" { 1 } else { 3 };
    let hide = state.settings.hide_emails;
    let picks: Vec<Value> = state
        .recommendations(&work, &readings, &accounts, &claude_accounts, now, limit)
        .into_iter()
        .enumerate()
        .map(|(index, pick)| json!({
            "rank": index + 1, "provider": pick.seat.provider.id(), "display": pick.display, "confidence": pick.confidence,
            "account": if pick.seat.live { None } else { pick.seat.account.as_ref().map(|a| {
                if hide { mask_email(a) } else {
                    let name = a.split('@').next().unwrap_or(a);
                    pick.seat.workspace.as_deref().or(pick.seat.account_type.as_deref())
                        .filter(|scope| !scope.trim().is_empty()).map_or_else(|| name.to_string(), |scope| format!("{name} ({scope})"))
                }
            }) },
            "left_text": format!("{}%", pick.seat.remaining.round() as i64), "stale": pick.seat.stale, "state": pick.seat.state.id(),
            "reason": if hide { pick.reason.split(" on ").next().unwrap_or("").to_string() + pick.reason.split_once(" · ").map(|(_, r)| format!(" · {r}")).unwrap_or_default().as_str() } else { pick.reason.clone() },
        }))
        .collect();
    // The oldest successful read among providers that have one.
    let updated = readings.iter().filter_map(|r| r.updated_at).fold(None, |acc: Option<f64>, d| Some(acc.map_or(d, |a| a.min(d))));
    let refreshing = readings.iter().any(|r| r.refreshing) || state.running.iter().any(|j| j.starts_with("scan") || *j == "cursor-events");
    let peers: Vec<Value> = state.peers.values().map(|p| json!({"name": p.name, "platform": p.platform, "age": age_text(p.fetched_at, now), "stale": p.stale(now)})).collect();
    let peer_quota: Vec<Value> = state.peers.values().enumerate().flat_map(|(index, peer)| {
        // Receipt time alone gates health: a peer clock running ahead counts as received, not as a
        // snapshot from the future (the snapshot gate already refused stamps beyond PEER_CLOCK_SKEW).
        let healthy = state.settings.sync_enabled && !peer.stale(now) && peer.fetched_at <= now
            && state.sync.contacts.get(&peer.device_id).is_some_and(|contact| contact.error.is_none());
        crate::typed_peer::view_rows(peer, index, now, healthy, hide)
    }).collect();
    let mut value = json!({
        "theme": {"light": crate::win::light_theme(), "accent": crate::win::accent_color()},
        "settings": {
            "density": state.settings.density, "panel_opacity": state.settings.panel_opacity, "pinned": state.settings.pinned, "show_dock": state.settings.show_dock,
            "work_type": work, "activity_scope": state.settings.activity_scope, "activity_devices": state.settings.activity_devices,
            "activity_range": state.settings.activity_range, "hide_emails": hide,
            "sync_enabled": state.settings.sync_enabled, "hide_over_fullscreen": state.settings.hide_over_fullscreen,
            "reset_alerts": state.settings.reset_alerts,
            "ring_only": state.settings.ring_only, "show_activity": state.settings.show_activity, "charts": state.settings.charts,
            "dock_auto_show": state.settings.dock_auto_show, "dock_mode": state.settings.dock_mode,
            "dock_window_mode": state.settings.dock_window_mode,
            "enabled": state.enabled().iter().map(|p| p.id()).collect::<Vec<_>>(),
        },
        "providers_all": Provider::ALL.iter().map(|p| json!({"id": p.id(), "name": p.name()})).collect::<Vec<_>>(),
        "refreshing": refreshing,
        "updated_text": match updated { Some(u) => format!("Updated {}", age_text(u, now)), None => if refreshing { "Reading usage…".into() } else { "Not read yet".into() } },
        "cards": displayed.iter().map(|r| card(state, r, &accounts, &claude_accounts, now)).collect::<Vec<_>>(),
        "burn": burn_view(state, &readings, now),
        "quota_history_revision": state.burn.revision,
        "plan_calibration": state.calibration_view(now),
        "peer_quota": {"enabled":state.settings.sync_enabled,"rows":peer_quota},
        "dock": displayed.iter().map(|r| dock_item(r, now)).collect::<Vec<_>>(),
        "badge": promotions.iter().filter(|p| p.actionable).count(),
        "overview": {
            "chips": displayed.iter().map(|r| runway_chip(r, now)).collect::<Vec<_>>(),
            "work_type": work, "work_title": work_title(&work),
            "work_types": WORK_TYPES.iter().map(|(id, title)| json!({"id": id, "title": title})).collect::<Vec<_>>(),
            "has_capabilities": state.capabilities.is_some(),
            "catalog": state.capabilities.as_ref().map(|table| table.catalog_json()),
            "picks": picks,
            "promotions": promotions.iter().take(10).map(|p| promotion_view(p, now)).collect::<Vec<_>>(),
            "whats_new": whats_new_view(state, now),
        },
        "sync": {
            "enabled": state.settings.sync_enabled, "listening": state.sync.listening, "error": state.sync.error,
            "peers": peers, "last_poll": state.sync.last_poll.map(|t| age_text(t, now)),
            "poll_error": state.sync.poll_error, "missing_sources": state.sync.missing_sources,
        },
        "renewing": state.renewing,
        "activity_version": state.activity_version,
        "prices": state.capabilities.as_ref().map(|table| table.prices_json()),
        "device": {"name": state.device_name, "app_version": crate::APP_VERSION, "build": crate::build_info::metadata()},
        // Project rules and any problem reading them; the panel validates and applies them.
        "overrides": cached_overrides(),
    });
    calibration_headline(&mut value, state, &displayed, now);
    if let (Some(target), Some(extra)) = (value.as_object_mut(), extra.as_object()) {
        for (key, item) in extra {
            target.insert(key.clone(), item.clone());
        }
    }
    value
}

/// Display-only workload estimate. The raw readings still drive limits, routing,
/// activity, planning and every peer quota window.
fn calibration_headline(value: &mut Value, state: &State, readings: &[Reading], now: f64) {
    if !state.settings.antigravity_combined { return; }
    let Some(reading) = readings.iter().find(|r| r.provider == Provider::Antigravity && r.via.is_none() && !r.saved_quota) else { return; };
    let aggregate = crate::calibration::combined_antigravity(&state.plan_yield(Provider::Antigravity, now));
    let used = aggregate.remaining_percent.map(|remaining| 100.0 - remaining);
    let left = aggregate.remaining_percent.map_or_else(|| "Not calibrated".into(), |remaining| format!("{remaining:.1}%"));
    let dock_left = aggregate.remaining_percent.map_or_else(|| "—".into(), |remaining| format!("{remaining:.1}%"));
    if let Some(card) = value["cards"].as_array_mut().and_then(|rows| rows.iter_mut().find(|row| row["id"] == "antigravity")) {
        let previous = card["headline"].clone();
        if !previous.is_null() {
            if let Some(others) = card["others"].as_array_mut() { others.insert(0, previous); }
        }
        card["headline"] = json!({"id":"antigravity/combined-estimate","label":"Combined estimate",
            "used":used,"used_text":percent(used),"left_text":left,"reset_text":aggregate.context,
            "reset_date":null,"elapsed":null,"level":level(used),"meter":if used.is_some() {level(used)} else {"unknown"}});
        card["uncertain"] = json!(reading.status != "ok" || reading.uncertain(now) || used.is_none());
    }
    if let Some(dock) = value["dock"].as_array_mut().and_then(|rows| rows.iter_mut().find(|row| row["id"] == "antigravity")) {
        dock["used"] = json!(used); dock["left_text"] = json!(dock_left);
        dock["level"] = json!(level(used)); dock["meter"] = json!(if used.is_some() {level(used)} else {"unknown"});
        dock["current"] = json!(used.is_some()); dock["faded"] = json!(used.is_none()); dock["assumed_reset"] = Value::Null;
        dock["reset_short"] = Value::Null; dock["sub"] = Value::Null;
        dock["tip"] = json!({"title":"Antigravity · Combined estimate","plan":reading.plan,
            "lines":[aggregate.context,"Estimated from local workload; individual model quotas remain in the panel."],"alerts":[],"crit":[]});
    }
}

/// Lower is more urgent: at limit, then soonest to empty, then least remaining (BurnView.swift).
/// Any blocking window counts, not only the headline, and a used-up limit that leaves the login
/// usable (Cursor's plan, one capped Antigravity model) is not urgent.
fn urgency(reading: &Reading, now: f64) -> f64 {
    if limits(reading, now).at_limit() {
        return 0.0;
    }
    let Some(runway) = reading.runway(now) else { return 10_000.0 };
    if runway.state == RunwayState::Exhausted && (reading.has_bonus() || matches!(reading.provider, Provider::Cursor | Provider::Antigravity)) {
        return 5_000.0;
    }
    match runway.state {
        RunwayState::Exhausted => 0.0,
        RunwayState::Tight => 1.0 + runway.hours_to_empty.unwrap_or(0.0),
        RunwayState::Ok => 1_000.0 + runway.remaining_percent,
    }
}

/// Burn chart inputs per provider: the headline window's span and its recorded readings.
fn burn_view(state: &State, readings: &[Reading], now: f64) -> Value {
    let mut providers = Vec::new();
    let mut best: Option<(f64, &str)> = None;
    for reading in readings {
        if reading.uncertain(now) { continue; }
        let Some((headline, _)) = reading.headline_entry() else { continue };
        let identity = reading.account_id();
        let exact = exact_planning_key(reading.provider, identity.as_deref(), reading.claude_owner(),
            reading.account_type.as_deref(), reading.plan.as_deref());
        let history_key = if reading.provider == Provider::Claude { exact.as_deref() } else { identity.as_deref() };
        let local_history = reading.via.is_none();
        // Every window with a reset time: 5 hours, week, model caps, per-model quotas.
        let windows: Vec<Value> = reading
            .windows
            .iter()
            .filter(|(entry, _)| entry.window.used.is_some() && entry.window.resets_at.is_some_and(|reset| reset > now))
            .map(|(entry, label)| {
                let end = entry.window.resets_at.unwrap_or(now);
                let retained = if local_history { state.burn.current(reading.provider, entry) } else { vec![] };
                let verified = if local_history {
                    state.burn.verified(reading.provider, entry, history_key, reading.plan.as_deref())
                } else {
                    vec![]
                };
                let mut samples = Vec::new();
                let mut reported_samples = Vec::new();
                for s in verified {
                    if s.resets_at.zip(entry.window.resets_at).is_some_and(|(a, b)| (a - b).abs() < 90.0) {
                        samples.push(json!([s.time, s.used]));
                        reported_samples.push(json!([s.time, s.display_used()]));
                    }
                }
                let earlier: Vec<Value> = retained.iter().filter(|s| identity.is_some() && (s.account.is_none()
                    || (reading.provider == Provider::Claude && s.account.as_deref() == identity.as_deref())))
                    .map(|s| json!([s.time, s.used])).collect();
                json!({
                    "id": entry.id, "label": label, "used": entry.window.used,
                    "reported_used": entry.window.reported_used.or(entry.window.used),
                    "start": entry.window.duration_min.map(|m| end - m as f64 * 60.0),
                    "end": end, "samples": samples, "reported_samples": reported_samples, "earlier_samples": earlier,
                    "cadence_evidence": reading.updated_at.zip(exact.as_deref()).filter(|_| local_history)
                        .map(|(at, key)| state.burn.cadence_hours(reading.provider, entry, key, reading.plan.as_deref(), at)),
                    "weekly": if local_history { state.burn.weekly(reading.provider, entry, history_key, reading.plan.as_deref(), now) } else { None },
                })
            })
            .collect();
        if windows.is_empty() {
            continue;
        }
        let score = urgency(reading, now);
        if best.map(|(s, _)| score < s).unwrap_or(true) {
            best = Some((score, reading.provider.id()));
        }
        // `observed` and `identified` gate the panel's cadence forecast as on macOS: no outlook
        // from a reading older than 10 minutes or from a provider that names no account.
        providers.push(json!({
            "id": reading.provider.id(), "name": reading.provider.name(), "via": reading.via,
            "headline": headline.id, "windows": windows, "observed": reading.updated_at, "healthy": reading.status == "ok" && !reading.quota_unconfirmed && reading.quota_source.is_none() && !reading.assumed_resets.values().any(|reset| matches!(reset, crate::universal_reset::AssumedReset::Announced(_))),
            "identified": reading.account_id().is_some(),
            "cadence_supported": exact.is_some() && reading.plan.is_some(),
            "extra_usage": reading.details.iter().filter(|d| d.label == "Extra usage").map(|d| json!({"label": d.label, "value": d.value, "help": d.help})).collect::<Vec<_>>(),
            "credits": reading.promotions.iter().filter(|p| p.kind == PromoKind::Credit).map(|p| json!({"title": p.title, "value": p.value})).collect::<Vec<_>>(),
        }));
    }
    json!({"providers": providers, "default": "all", "provider_default": best.map(|(_, id)| id), "accounts": all_plan_rows(state, readings, now),
        "planning": planning_view(state, now)})
}

/// Process-local IDs are stable as rows move without exposing a reusable digest.
pub(crate) fn local_action_token(namespace: &str, key: &str) -> String {
    use std::hash::{BuildHasher, RandomState};
    use std::sync::OnceLock;
    static KEYS: OnceLock<(RandomState, RandomState)> = OnceLock::new();
    let (first, second) = KEYS.get_or_init(|| (RandomState::new(), RandomState::new()));
    format!("{:016x}{:016x}", first.hash_one((namespace, key)), second.hash_one((namespace, key)))
}

pub(crate) fn quota_display_id(identity: &QuotaIdentity) -> String {
    format!("{}/quota/{}", identity.provider().id(), local_action_token("quota", &identity.key()))
}

fn exact_planning_key(provider: Provider, id: Option<&str>, owner: Option<ClaudeOwner<'_>>,
                      kind: Option<&str>, plan: Option<&str>) -> Option<String> {
    match provider {
        Provider::Claude => owner.map(crate::burn::claude_series_key),
        Provider::Codex => crate::burn::codex_planning_key(id?, kind, plan),
        Provider::Cursor | Provider::Antigravity => id.map(str::to_string),
    }
}

/// Provider-neutral planning evidence. Identity keys are used only inside this process;
/// UI identifiers are opaque, and typed quota identities never come from peer metadata.
struct PlanningRow {
    provider: Provider,
    key: Option<String>,
    typed: Option<QuotaIdentity>,
    exact_key: Option<String>,
    invalidated: bool,
    email: Option<String>,
    plan: Option<String>,
    kind: Option<String>,
    workspace: Option<String>,
    entries: Vec<Entry>,
    observed: Option<f64>,
    source: Option<String>,
    available: bool,
    healthy: bool,
    current: bool,
}

impl PlanningRow {
    fn cached(provider: Provider, account: CachedCodexAccount, now: f64) -> Self {
        let invalidated = account.quota_unconfirmed || account.awaits_announced_reset(now) || account.quota_source.is_some();
        let healthy = !account.source_unavailable && !invalidated;
        let id = account.id();
        let exact_key = exact_planning_key(provider, Some(&id), account.claude_owner(), account.account_type.as_deref(), account.plan.as_deref());
        Self { provider, key: Some(id), typed: None, exact_key, invalidated, email: Some(account.email), plan: account.plan,
            kind: account.account_type, workspace: account.workspace, entries: account.entries, observed: Some(account.updated_at),
            source: account.device, available: !account.source_unavailable, healthy, current: false }
    }

    fn retained(account: &crate::quota_accounts::Observation) -> Self {
        Self { provider: account.identity.provider(), key: Some(account.identity.key()), typed: Some(account.identity.clone()),
            exact_key: Some(account.identity.key()), invalidated: false, email: None, plan: account.plan.clone(), kind: None, workspace: None, entries: account.entries(),
            observed: Some(account.observed_at), source: None, available: account.available,
            healthy: account.available, current: false }
    }

    fn live(reading: &Reading, now: f64) -> Self {
        let typed_provider = crate::model::uses_typed_quota(reading.provider);
        let available = if typed_provider { reading.error.is_none() } else { reading.status == "ok" };
        let invalidated = reading.quota_unconfirmed || reading.quota_source.is_some()
            || reading.assumed_resets.values().any(|reset| matches!(reset, crate::universal_reset::AssumedReset::Announced(reset) if reset.date <= now));
        let healthy = available && !invalidated;
        let key = reading.account_id();
        let exact_key = exact_planning_key(reading.provider, key.as_deref(), reading.claude_owner(),
            reading.account_type.as_deref(), reading.plan.as_deref());
        Self { provider: reading.provider, key, typed: reading.quota_identity.clone(), exact_key, invalidated,
            email: (!typed_provider).then(|| reading.account.clone()).flatten(), plan: reading.plan.clone(), kind: reading.account_type.clone(),
            workspace: reading.workspace.clone(),
            entries: if reading.raw_entries.is_empty() { reading.windows.iter().map(|(entry, _)| entry.clone()).collect() } else { reading.raw_entries.clone() },
            observed: reading.updated_at, source: reading.via.clone(), available, healthy, current: !typed_provider || reading.via.is_none() }
    }

    fn has_scope(&self) -> bool {
        [self.kind.as_deref(), self.workspace.as_deref()].into_iter().flatten().any(|value| !value.trim().is_empty())
    }

    fn account_label(&self, labels: &BTreeMap<QuotaIdentity, String>, hide: bool) -> String {
        self.typed.as_ref().and_then(|id| labels.get(id)).cloned()
            .or_else(|| self.email.as_deref().map(|email| email_text(email, hide))).unwrap_or_else(|| "Identity unknown".into())
    }

    fn render(&self, state: &State, labels: &BTreeMap<QuotaIdentity, String>, now: f64, index: usize) -> Value {
        let hide = state.settings.hide_emails;
        let key = if self.provider == Provider::Claude { self.exact_key.as_deref() } else { self.key.as_deref() };
        let main = main_bucket(&self.entries);
        let windows: Vec<_> = self.entries.iter().filter(|entry| Some(entry.bucket_id.as_str()) == main).map(|entry| {
            let history: Vec<_> = state.burn.verified(self.provider, entry, key, self.plan.as_deref())
                .into_iter().map(|sample| json!({"t": sample.time, "u": sample.used, "reset": sample.resets_at, "provenance": "observed"})).collect();
            json!({"id": entry.id, "label": entry.window.label(), "bucket": entry.bucket_id,
                "bucket_name": entry.bucket_name, "duration": entry.window.duration_min, "period_name": entry.window.period_name,
                "used": entry.window.used, "reset": entry.window.resets_at, "history": history})
        }).collect();
        let label = self.account_label(labels, hide);
        let stale = !self.available || self.observed.map_or(true, |at| !at.is_finite() || at > now || now - at > 600.0);
        let id = self.typed.as_ref().map(quota_display_id).unwrap_or_else(|| format!("{}/{}", self.provider.id(), index));
        json!({"id": id, "provider": self.provider.id(), "identified": self.key.is_some(),
            "account": label, "plan": self.plan, "account_type": self.kind,
            "workspace": if hide { None } else { self.workspace.as_deref() },
            "observed": self.observed, "current": self.current, "source": self.source, "available": self.available,
            "healthy": self.healthy, "stale": stale, "windows": windows})
    }
}

#[derive(PartialEq, Eq, PartialOrd, Ord)]
enum PlanningKey {
    Display(String),
    Claude(String, String),
}

impl PlanningKey {
    fn new(display: String, owner: Option<ClaudeOwner<'_>>) -> Self {
        match owner {
            Some(owner) => Self::Claude(owner.account.to_ascii_lowercase(), owner.organization.to_ascii_lowercase()),
            None => Self::Display(display),
        }
    }
}

fn collect_plan_rows(state: &State, readings: &[Reading], now: f64, local_only: bool) -> Vec<PlanningRow> {
    let mut accounts = BTreeMap::new();
    let enabled = state.enabled();
    let claude_live = readings.iter().find(|reading| reading.provider == Provider::Claude);
    let mut skip_legacy_claude_live = false;
    for provider in [Provider::Codex, Provider::Claude].into_iter().filter(|p| enabled.contains(p)) {
        let saved = if local_only { state.local_planning_accounts(provider, now) } else { state.merged_accounts_for(provider, false) };
        let claude_live = claude_live.filter(|_| provider == Provider::Claude);
        skip_legacy_claude_live |= claude_live.is_some_and(|reading| reading.legacy_claude_superseded(&saved));
        for account in saved.into_iter().filter(|account| !account.email.trim().is_empty()) {
            if claude_live.is_some_and(|reading| reading.supersedes_legacy_claude_account(&account)) { continue; }
            let key = PlanningKey::new(account.id(), account.claude_owner());
            accounts.insert((provider, key), PlanningRow::cached(provider, account, now));
        }
    }
    for account in state.quota_accounts.rows().filter(|a| enabled.contains(&a.identity.provider())) {
        let row = PlanningRow::retained(account);
        accounts.insert((row.provider, PlanningKey::Display(account.identity.key())), row);
    }
    let mut anonymous = Vec::new();
    for reading in readings.iter().filter(|reading| if local_only { reading.via.is_none() && (!reading.windows.is_empty()
        || reading.account_id().is_some() || reading.claude_owner().is_some()) } else { !reading.windows.is_empty() }) {
        if reading.provider == Provider::Claude && skip_legacy_claude_live { continue; }
        let mut row = PlanningRow::live(reading, now);
        if local_only {
            // Freshness is enforced at evaluation time. A stale successful source is
            // distinct from a failed or invalidated reading and can still anchor cadence.
            row.available = reading.error.is_none() && matches!(reading.status.as_str(), "ok" | "stale");
            row.healthy = row.available && !row.invalidated;
        }
        let Some(key) = row.key.clone().or_else(|| row.exact_key.clone()) else { anonymous.push(row); continue; };
        let key = (row.provider, PlanningKey::new(key, reading.claude_owner()));
        let replace = accounts.get(&key).map_or(true, |saved| row.observed > saved.observed
            || (row.observed == saved.observed && if local_only {
                row.invalidated || (row.typed.is_none() && !saved.invalidated)
            } else { row.typed.is_none() || !row.available }));
        if replace { accounts.insert(key, row); }
        else if let Some(saved) = accounts.get_mut(&key) {
            saved.current = row.current;
            if local_only && row.observed == saved.observed && !row.healthy { saved.healthy = false; }
        }
    }
    let scoped: Vec<_> = accounts.values().filter(|row| row.has_scope())
        .filter_map(|row| Some((row.provider, row.email.as_ref()?.trim().to_lowercase(), row.observed))).collect();
    accounts.retain(|(_, key), row| matches!(key, PlanningKey::Claude(..)) || row.has_scope() || !row.email.as_ref().is_some_and(|email| scoped.iter().any(|(other, scoped_email, at)| {
        row.provider == *other && email.trim().to_lowercase() == *scoped_email && *at > row.observed
    })));
    accounts.into_values().chain(anonymous).collect()
}

fn all_plan_rows(state: &State, readings: &[Reading], now: f64) -> Vec<Value> {
    let rows = collect_plan_rows(state, readings, now, false);
    let labels = quota_labels(state, rows.iter().filter_map(|row| row.typed.clone()));
    rows.iter().enumerate().map(|(index, row)| row.render(state, &labels, now, index)).collect()
}

impl PlanningRow {
    fn preference_key(&self) -> Option<String> {
        let key = self.exact_key.as_ref().filter(|_| self.source.is_none())?;
        Some(format!("{}/{}", self.provider.id(), key))
    }

    fn planning_evidence(&self, state: &State, label: &str) -> Value {
        let key = self.preference_key().expect("identified local row");
        let action = local_action_token("category", &key);
        let category = state.settings.account_categories.get(&key).copied()
            .unwrap_or_default();
        let first = main_bucket(&self.entries);
        let windows: Vec<_> = self.entries.iter().map(|entry| {
            let main = self.provider != Provider::Antigravity && first == Some(entry.bucket_id.as_str());
            let label = entry.window.label();
            let label = if main || self.provider == Provider::Antigravity { label } else { format!("{} · {label}", entry.bucket_name) };
            let cadence = self.observed.zip(self.exact_key.as_deref()).filter(|_| self.healthy).map(|(observed, key)|
                state.burn.cadence_hours(self.provider, entry, key, self.plan.as_deref(), observed));
            json!({"id": entry.id, "main": main, "label": label, "used": entry.window.used,
                "reset": entry.window.resets_at, "duration": entry.window.duration_min, "cadence": cadence})
        }).collect();
        json!({"id": action, "action": action, "provider": self.provider.id(), "identified": true, "account": label,
            "category": category, "observed": self.observed, "healthy": self.healthy,
            "invalidated": self.invalidated, "current": self.current, "windows": windows})
    }
}

fn local_plan_rows(state: &State, readings: &[Reading], now: f64) -> Vec<PlanningRow> {
    collect_plan_rows(state, readings, now, true).into_iter()
        .filter(|row| row.preference_key().is_some()).collect()
}

fn planning_view(state: &State, now: f64) -> Value {
    let readings = state.own_readings(now);
    let rows = local_plan_rows(state, &readings, now);
    let labels = quota_labels(state, rows.iter().filter_map(|row| row.typed.clone()));
    let hide = state.settings.hide_emails;
    let base_label = |row: &PlanningRow| {
        [Some(row.account_label(&labels, hide)), row.plan.clone(), (!hide).then(|| row.workspace.clone()).flatten()]
            .into_iter().flatten().collect::<Vec<_>>().join(" · ")
    };
    let mut counts = BTreeMap::new();
    for row in &rows { *counts.entry((row.provider, base_label(row))).or_insert(0) += 1; }
    let mut numbers = BTreeMap::new();
    let mut result: Vec<_> = rows.iter().map(|row| {
        let label = base_label(row);
        let group = (row.provider, label.clone());
        let label = if counts[&group] > 1 {
            let index = numbers.entry(group).or_insert(0);
            *index += 1;
            format!("{label} · Account {index}")
        } else { label };
        row.planning_evidence(state, &label)
    }).collect();
    for reading in &readings {
        if rows.iter().any(|row| row.provider == reading.provider) { continue; }
        let status = if reading.refreshing { "loading" } else if reading.error.is_some() { "unavailable" }
            else if reading.updated_at.is_none() { "pending" } else { "unverified" };
        result.push(json!({"id": format!("unknown/{}", reading.provider.id()), "provider": reading.provider.id(),
            "identified": false, "account": "Unverified provider", "category": "uncategorized", "status": status, "windows": []}));
    }
    json!({"rows": result, "enabled": readings.iter().map(|r| r.provider.id()).collect::<Vec<_>>(),
        "warning": state.quota_accounts_warning.as_ref().map(|_| "Some saved quota accounts could not be loaded or saved.")})
}

pub(crate) fn resolve_planning_token(state: &State, token: &str, now: f64) -> Option<String> {
    if token.len() != 32 || !token.bytes().all(|byte| byte.is_ascii_hexdigit()) { return None; }
    let readings = state.own_readings(now);
    let mut matches = local_plan_rows(state, &readings, now).into_iter().filter_map(|row| row.preference_key())
        .filter(|key| local_action_token("category", key) == token);
    let matched = matches.next()?;
    matches.next().is_none().then_some(matched)
}

fn ledger_arrays(ledger: &Ledger, since: &str) -> Value {
    let mut days = Map::new();
    for (day, models) in ledger.days.range(since.to_string()..) {
        let mut entry = Map::new();
        for (model, c) in models {
            entry.insert(model.clone(), json!([c.input, c.output, c.cache_read, c.cache_write, c.requests, (c.cents * 10.0).round() / 10.0]));
        }
        days.insert(day.clone(), Value::Object(entry));
    }
    Value::Object(days)
}

/// `{day: {provider: {model: {input, …}}}}` (snapshot shape) → `{provider: {day: {model: [..]}}}`.
fn device_arrays(value: &Value, since: &str) -> Value {
    let mut providers: Map<String, Value> = Map::new();
    for (day, per_provider) in value.as_object().into_iter().flatten() {
        if day.as_str() < since {
            continue;
        }
        for (provider, models) in per_provider.as_object().into_iter().flatten() {
            if !matches!(provider.as_str(), "claude" | "codex") { continue; }
            let slot = providers.entry(provider.clone()).or_insert_with(|| Value::Object(Map::new()));
            let mut entry = Map::new();
            for (model, c) in models.as_object().into_iter().flatten() {
                let n = |k: &str| c.get(k).and_then(Value::as_f64).unwrap_or(0.0);
                entry.insert(model.clone(), json!([n("input"), n("output"), n("cache_read"), n("cache_write"), n("requests"), n("cents")]));
            }
            slot.as_object_mut().unwrap().insert(day.clone(), Value::Object(entry));
        }
    }
    Value::Object(providers)
}

fn model_days_arrays(value: &Value, since: &str) -> Value {
    let mut days = Map::new();
    for (day, models) in value.as_object().into_iter().flatten() {
        if day.as_str() < since {
            continue;
        }
        let mut entry = Map::new();
        for (model, c) in models.as_object().into_iter().flatten() {
            let n = |k: &str| c.get(k).and_then(Value::as_f64).unwrap_or(0.0);
            entry.insert(model.clone(), json!([n("input"), n("output"), n("cache_read"), n("cache_write"), n("requests"), n("cents")]));
        }
        days.insert(day.clone(), Value::Object(entry));
    }
    Value::Object(days)
}

/// Retained peer observations have no implied dating, coverage or account identity.
fn peer_evidence(doc: &Value) -> Value {
    json!({
        "device": doc.pointer("/activity/device"),
        "device_projects": doc.pointer("/activity/device_projects"),
        "cursor": doc.pointer("/activity/account/cursor"),
        "cursor_day_history": doc.pointer("/activity/account_day_history/cursor"),
        "cursor_read_at": doc.pointer("/activity/account_day_read_at/cursor"),
        "generated_at": doc.get("generated_at"),
    })
}

/// Everything the activity section aggregates in the page: per-device logs, account-wide Cursor
/// Events and Codex account history for every retained day; the UI chooses the visible range.
pub fn activity_view(state: &State) -> Value {
    let now = now_secs();
    let enabled = state.enabled();
    let since = "0000-01-01".to_string();
    let first_hour = crate::util::utc_hour_key(now - crate::activity::HOUR_DAYS as f64 * 86_400.0);
    let hours_of = |ledger: &Ledger| -> Value { json!(ledger.hours.range(first_hour.clone()..).map(|(k, v)| (k.clone(), json!(v))).collect::<Map<String, Value>>()) };
    let mut hours = Map::new();
    let mut own_hours = Map::new();
    if enabled.contains(&Provider::Claude) {
        own_hours.insert("claude".into(), hours_of(&state.claude_log));
    }
    if enabled.contains(&Provider::Codex) {
        own_hours.insert("codex".into(), hours_of(&state.codex_log));
    }
    hours.insert(state.device_id.clone(), Value::Object(own_hours));
    for peer in state.peers.values() {
        let map: Map<String, Value> = peer.hours.iter().map(|(p, h)| (p.clone(), json!(h.range(first_hour.clone()..).map(|(k, v)| (k.clone(), json!(v))).collect::<Map<String, Value>>()))).collect();
        hours.insert(peer.device_id.clone(), Value::Object(map));
    }
    // 5-minute buckets by model (last 48 h): this PC's logs, each peer's, and Cursor events.
    let first_fine = crate::util::utc_fine_key(now - crate::activity::FINE_HOURS * 3_600.0);
    let fine_of = |fine: &std::collections::BTreeMap<String, std::collections::BTreeMap<String, i64>>| -> Value {
        json!(fine.range(first_fine.clone()..).map(|(k, models)| (k.clone(), json!(models))).collect::<Map<String, Value>>())
    };
    let mut fine = Map::new();
    let mut own_fine = Map::new();
    if enabled.contains(&Provider::Claude) {
        own_fine.insert("claude".into(), fine_of(&state.claude_log.fine));
    }
    if enabled.contains(&Provider::Codex) {
        own_fine.insert("codex".into(), fine_of(&state.codex_log.fine));
    }
    fine.insert(state.device_id.clone(), Value::Object(own_fine));
    for peer in state.peers.values() {
        let map: Map<String, Value> = peer.fine.iter().map(|(p, f)| (p.clone(), fine_of(f))).collect();
        fine.insert(peer.device_id.clone(), Value::Object(map));
    }
    let enabled = state.enabled();
    let mut devices = vec![json!({"id": state.device_id, "name": state.device_name, "platform": "windows", "self": true, "stale": false, "age": "now"})];
    let mut coverage = Map::new();
    coverage.insert(state.device_id.clone(), json!({"claude": state.device_coverage("claude"), "codex": state.device_coverage("codex")}));
    let claude_qualified = enabled.contains(&Provider::Claude).then(|| state.claude_log.qualified());
    let codex_qualified = enabled.contains(&Provider::Codex).then(|| state.codex_log.qualified());
    let mut days = Map::new();
    let mut own = Map::new();
    if let Some(qualified) = &claude_qualified {
        own.insert("claude".into(), ledger_arrays(qualified, &since));
    }
    if let Some(qualified) = &codex_qualified {
        own.insert("codex".into(), ledger_arrays(qualified, &since));
    }
    days.insert(state.device_id.clone(), Value::Object(own));
    let projects_of = |ledger: &Ledger| -> Value {
        json!(ledger.projects.range(since.clone()..).map(|(day, names)| (day.clone(), names.clone())).collect::<std::collections::BTreeMap<_, _>>())
    };
    let mut projects = Map::new();
    let mut own_projects = Map::new();
    if let Some(qualified) = &claude_qualified { own_projects.insert("claude".into(), projects_of(qualified)); }
    if let Some(qualified) = &codex_qualified { own_projects.insert("codex".into(), projects_of(qualified)); }
    projects.insert(state.device_id.clone(), Value::Object(own_projects));
    // Dated Cursor events require this PC's qualified read. Peer observations are
    // exposed separately below; account-wide event sets must never be summed.
    let cursor = (!state.cursor.is_empty()).then(|| ledger_arrays(&state.cursor.qualified(), &since));
    let mut peer_recording_evidence = Map::new();
    for peer in state.peers.values() {
        coverage.insert(peer.device_id.clone(), peer.coverage.clone());
        let contact = state.sync.contacts.get(&peer.device_id);
        // Poll warnings can belong to another peer or to saving the local archive.
        let connected = state.settings.sync_enabled && state.sync.error.is_none() && contact.is_some_and(|contact| {
            contact.error.is_none() && now - contact.received_at <= crate::sync::STALE_AFTER
        });
        devices.push(json!({"id": peer.device_id, "name": peer.name, "platform": peer.platform, "self": false,
            "stale": peer.stale(now), "age": age_text(peer.fetched_at.min(peer.generated_at), now),
            "received": contact.is_some(), "connected": connected,
            "last_received": contact.map(|c| age_text(c.received_at, now)),
            "sync_error": contact.and_then(|c| c.error.as_deref())}));
        days.insert(peer.device_id.clone(), json!({}));
        projects.insert(peer.device_id.clone(), json!({}));
        // Preserve opaque labels, model casing, zeros and count fields verbatim.
        // This payload is used only by the paged retained-evidence disclosure.
        peer_recording_evidence.insert(peer.device_id.clone(), peer_evidence(&peer.doc));
    }
    let mut recording_day_histories = Map::new();
    let mut own_histories = Map::new();
    if enabled.contains(&Provider::Claude) && state.scanned.contains("claude") { own_histories.insert("claude".into(), crate::snapshot::day_history(&state.claude_log)); }
    if enabled.contains(&Provider::Codex) && state.scanned.contains("codex") { own_histories.insert("codex".into(), crate::snapshot::day_history(&state.codex_log)); }
    recording_day_histories.insert(state.device_id.clone(), Value::Object(own_histories));
    for peer in state.peers.values() { if let Some(h) = peer.doc.pointer("/activity/device_day_history") { recording_day_histories.insert(peer.device_id.clone(),h.clone()); } }
    let cursor_day_history = state.cursor_read().then(|| crate::snapshot::day_history(&state.cursor));
    let mut recording_day_coverage = Map::new();
    recording_day_coverage.insert(state.device_id.clone(), json!({"claude":state.device_day_coverage("claude"),"codex":state.device_day_coverage("codex")}));
    for peer in state.peers.values() { if let Some(proof)=peer.doc.pointer("/activity/device_day_coverage") { recording_day_coverage.insert(peer.device_id.clone(),proof.clone()); } }
    // Prepare recent civil boundaries on the Rust side. The browser does not infer
    // them from its own timezone or repeatedly solve timezone rules during rendering.
    let cursor_day_coverage = state.cursor_day_coverage();
    let mut zones=std::collections::BTreeSet::new();
    if let Some(zone)=cursor_day_coverage.pointer("/context/timeZone").and_then(Value::as_str) { zones.insert(zone.to_string()); }
    for providers in recording_day_coverage.values().filter_map(Value::as_object) {
        for proof in providers.values() { if let Some(zone)=proof.pointer("/context/timeZone").and_then(Value::as_str) { zones.insert(zone.to_string()); } }
    }
    let mut recording_day_bounds=Map::new();
    for zone in zones {
        if let Some(bounds) = cached_zone_day_bounds(&zone, now) {
            recording_day_bounds.insert(zone, bounds);
        }
    }

    let mut history = Map::new();
    let merged = crate::activity::AccountCache::from_accounts(state.merged_accounts_for(Provider::Codex, true));
    for (day, tokens) in merged.history_daily() {
        if day >= since {
            history.insert(day, json!(tokens));
        }
    }
    // Display names for model ids (and their aliases) from the capability table.
    let names = state.capabilities.as_ref().map(|t| t.model_names_json()).unwrap_or_else(|| json!({}));
    let scan: Map<String, Value> = state.scan_stats.iter().map(|(k, s)| (k.to_string(), json!({"seconds": (s.seconds * 10.0).round() / 10.0, "files": s.files, "gb": (s.total_bytes as f64 / 1e8).round() / 10.0}))).collect();
    let labels = quota_labels(state, None);
    let cursor_accounts = &state.cursor_activity_accounts;
    let cursor_owner = cursor_accounts.last_selected_subject.as_ref().map(|subject|
        quota_display_id(&QuotaIdentity::Cursor(subject.clone())));
    let cursor_owned_histories: Map<String, Value> = cursor_accounts.accounts.iter().map(|(subject, account)| {
        let identity = QuotaIdentity::Cursor(subject.clone());
        (quota_display_id(&identity), json!({"label": labels[&identity], "history": crate::snapshot::day_history(&account.ledger),
            "read_at": account.fetched_through, "reported_cost_history": crate::snapshot::day_history(&account.reported_cost)}))
    }).collect();
    json!({
        "version": state.activity_version,
        "hide_emails": state.settings.hide_emails,
        "usage_tracking": crate::usage_tracking::stub_view(state),
        "recording_day_histories": recording_day_histories,
        "peer_recording_evidence": peer_recording_evidence,
        "recording_day_coverage": recording_day_coverage,
        "recording_day_bounds": recording_day_bounds,
        "cursor_activity_owner": cursor_owner,
        "cursor_owner_state": state.cursor_owner_state(),
        "cursor_reported_cost": state.cursor_reported_cost(),
        "cursor_reported_cost_history": state.cursor_activity_accounts.last_selected_subject.as_ref().and_then(|key|state.cursor_activity_accounts.accounts.get(key)).map(|account|crate::snapshot::day_history(&account.reported_cost)),
        "cursor_owned_histories": cursor_owned_histories,
        "cursor_unowned_history": crate::snapshot::day_history(&state.cursor_unowned),
        "cursor_day_history": cursor_day_history,
        "cursor_day_coverage": cursor_day_coverage,
        "today": day_key(now),
        "devices": devices,
        "coverage": coverage,
        "days": days,
        "projects": projects,
        "cursor": if enabled.contains(&Provider::Cursor) { cursor.unwrap_or(json!({})) } else { json!({}) },
        "codex_history": if enabled.contains(&Provider::Codex) { Value::Object(history) } else { json!({}) },
        "enabled": enabled.iter().filter(|p| **p != Provider::Antigravity).map(|p| p.id()).collect::<Vec<_>>(),
        "loading": state.running.iter().filter(|j| j.starts_with("scan") || **j == "cursor-events").map(|j| j.trim_start_matches("scan-").trim_end_matches("-events")).collect::<Vec<_>>(),
        "scanned": state.scanned.iter().collect::<Vec<_>>(),
        "cursor_read": state.cursor_read(),
        "cursor_coverage": state.cursor_coverage(),
        "errors": state.activity_errors.iter().map(|(k, v)| (k.to_string(), json!(v))).collect::<Map<String, Value>>(),
        "notes": state.scan_stats.iter().filter_map(|(k, s)| s.notice.as_ref().map(|n| (k.to_string(), json!(n)))).collect::<Map<String, Value>>(),
        "scan": scan,
        "model_names": names,
        "hours": hours,
        "cursor_hours": if enabled.contains(&Provider::Cursor) { hours_of(&state.cursor) } else { json!({}) },
        "fine": fine,
        "cursor_fine": if enabled.contains(&Provider::Cursor) { fine_of(&state.cursor.fine) } else { json!({}) },
    })
}

/// What the tray ring draws: one login's headline window, filled by what is left.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct TrayMeter {
    /// Percent used of the window drawn, rounded; None draws the track only.
    pub used: Option<i64>,
    /// A red stop mark at the top: the window drawn is used up, or the login is at its limit.
    pub stop: bool,
    /// The login is at its limit (the dock's `blocked`): the track is tinted red as well. A used-up
    /// window that leaves the login usable (Cursor's included plan) gets only the stop mark.
    pub blocked: bool,
    /// False draws the arc in neutral gray: only an older or relayed value is known.
    pub current: bool,
}

/// Short tray tooltip (Windows limits it to 127 characters) and the tray ring. Each line says
/// when a value is last known, assumed from a reset or from another device; only current readings made here drive the
/// ring, a login at its limit first, and older or relayed values draw it gray when nothing current
/// is known.
pub fn tray_summary(state: &State) -> (String, TrayMeter) {
    let now = now_secs();
    let readings: Vec<_> = state.readings(now).into_iter().map(|reading| state.with_saved_quota(reading, now)).collect();
    tray_summary_at(&readings, now)
}

fn tray_summary_at(readings: &[Reading], now: f64) -> (String, TrayMeter) {
    let mut parts = Vec::new();
    // The login drawn: at its limit, the headline's percent used, and whether that value is current.
    let mut current: Option<(bool, f64, bool)> = None;
    let mut older: Option<f64> = None;
    for reading in readings {
        let name = reading.provider.name();
        let limits = limits(reading, now);
        let used = reading.headline_entry().and_then(|(e, _)| e.window.used);
        let live = is_current(reading, now);
        let value = match used {
            _ if limits.at_limit() => limits.short_text(now),
            Some(_) if reading.headline_assumed_reset().is_some() => "reset · not read since".into(),
            Some(used) if reading.uncertain(now) => format!("{}% last known", (100.0 - used).round() as i64),
            Some(used) => format!("{}% left", (100.0 - used).round() as i64),
            None => "—".into(),
        };
        // A long device name is clipped, never the word "via", so the line still says it is relayed.
        let via = reading.via.as_ref().filter(|_| used.is_some()).map(|via| match via.chars().count() {
            0..=20 => format!(" via {via}"),
            _ => format!(" via {}…", via.chars().take(19).collect::<String>()),
        }).unwrap_or_default();
        // The 5-hour pace for a current reading made here, so the tray says it without opening anything.
        let pace = reading.five_hour_pace(now).filter(|_| live && !limits.at_limit())
            .map(|p| format!(" · 5h {}", p.glance())).unwrap_or_default();
        parts.push(format!("{name} {value}{via}{pace}"));
        let Some(used) = used else { continue };
        // Current blocking evidence made here drives the ring even when the Week's own value is
        // older (its reset just passed): the stop mark shows, the arc stays gray.
        if live || (limits.at_limit() && reading.via.is_none()) {
            let candidate = (limits.at_limit(), used, live);
            if current.map_or(true, |best| candidate.0 > best.0 || (candidate.0 == best.0 && candidate.1 > best.1)) {
                current = Some(candidate);
            }
        } else {
            older = Some(older.map_or(used, |o: f64| o.max(used)));
        }
    }
    // The tip holds about 120 characters. Whole lines only, so a cut never leaves a bare value
    // without its "last known" or "via"; the last line counts the logins left out.
    let mut text = String::from("AI Meter");
    for (shown, line) in parts.iter().enumerate() {
        let after = parts.len() - shown - 1;
        let reserve = if after > 0 { format!("\n+{after} more").chars().count() } else { 0 };
        if text.chars().count() + 1 + line.chars().count() + reserve > 120 {
            text += &format!("\n+{} more", parts.len() - shown);
            break;
        }
        text += &format!("\n{line}");
    }
    let meter = match (current, older) {
        (Some((at_limit, used, live)), _) => TrayMeter { used: Some(used.round() as i64), stop: at_limit || 100.0 - used < 0.5,
            blocked: at_limit, current: live },
        (None, Some(used)) => TrayMeter { used: Some(used.round() as i64), stop: false, blocked: false, current: false },
        (None, None) => TrayMeter::default(),
    };
    (text, meter)
}

/// The 32×32 tray icon: a track, an arc for what is left of the window, a centre dot, a red stop
/// mark at the top for a used-up window or a login at its limit, and a red-tinted track only for a
/// login at its limit, so used up never draws as a full red ring. RGBA, row-major.
pub fn tray_rgba(meter: &TrayMeter, light_taskbar: bool) -> Vec<u8> {
    let size = 32usize;
    let mut rgba = vec![0u8; size * size * 4];
    let left = meter.used.map(|u| (100 - u.clamp(0, 100)) as f64 / 100.0).filter(|f| *f >= 0.005);
    let arc = match meter.used {
        _ if !meter.current => if light_taskbar { [0x6e, 0x6e, 0x6e] } else { [0xa8, 0xa8, 0xa8] },
        Some(u) if u >= 95 => [0xe8, 0x3b, 0x3b],
        Some(u) if u >= 80 => [0xf2, 0x8c, 0x28],
        _ => [0x3b, 0x8e, 0xea],
    };
    let stop = [0xe8, 0x3b, 0x3b];
    let track = if meter.blocked { [0xe8, 0x3b, 0x3b, 0x55] } else if light_taskbar { [0x1b, 0x1b, 0x1b, 0x55] } else { [0xff, 0xff, 0xff, 0x4a] };
    let dot = if light_taskbar { [0x1b, 0x1b, 0x1b] } else { [0xf3, 0xf3, 0xf3] };
    let (outer, inner) = (14.5f64, 9.5f64);
    for y in 0..size {
        for x in 0..size {
            let (mut cover_arc, mut cover_track, mut cover_dot, mut cover_stop) = (0.0, 0.0, 0.0, 0.0);
            for sy in 0..4 {
                for sx in 0..4 {
                    let px = x as f64 + (sx as f64 + 0.5) / 4.0 - 16.0;
                    let py = y as f64 + (sy as f64 + 0.5) / 4.0 - 16.0;
                    let r = (px * px + py * py).sqrt();
                    if r <= 3.2 {
                        cover_dot += 1.0 / 16.0;
                    } else if meter.stop && px.abs() <= 1.6 && py < 0.0 && r >= inner - 1.5 && r <= outer + 1.0 {
                        cover_stop += 1.0 / 16.0;
                    } else if r >= inner && r <= outer {
                        let angle = (px.atan2(-py) / std::f64::consts::TAU).rem_euclid(1.0);
                        if left.map(|f| angle <= f).unwrap_or(false) {
                            cover_arc += 1.0 / 16.0;
                        } else {
                            cover_track += 1.0 / 16.0;
                        }
                    }
                }
            }
            let i = (y * size + x) * 4;
            let track_alpha = cover_track * track[3] as f64 / 255.0;
            let alpha = (cover_arc + track_alpha + cover_dot + cover_stop).min(1.0);
            if alpha > 0.0 {
                for c in 0..3 {
                    let value = (arc[c] as f64 * cover_arc + track[c] as f64 * track_alpha + dot[c] as f64 * cover_dot
                        + stop[c] as f64 * cover_stop) / alpha;
                    rgba[i + c] = value.round().clamp(0.0, 255.0) as u8;
                }
                rgba[i + 3] = (alpha * 255.0).round() as u8;
            }
        }
    }
    rgba
}

#[cfg(test)]
mod account_pool_tests {
    use super::*;
    use crate::activity::CachedAccount;
    use crate::model::Window;

    fn entry(id: &str, used: f64, duration: i64, reset: f64) -> Entry {
        Entry { id: id.into(), bucket_id: "codex".into(), bucket_name: "Codex".into(),
            window: Window::new(Some(used), Some(duration), Some(reset), None) }
    }

    #[test]
    fn peer_evidence_preserves_opaque_legacy_observations_separately() {
        let doc = json!({"generated_at":"2026-10-14T12:00:00Z","activity":{
            "device":{"1447-05-01":{"claude":{"CLAUDE-MixedCase":{
                "input":1234567,"output":0,"cache_read":13,"cache_write":17,"requests":0,"cents":1.25}}},
                "opaque <label>":{"codex":{}}},
            "device_projects":{"project-only":{"claude":{"Synthetic Zero":0}}},
            "account":{"cursor":{"raw-account-label":{"CursorCase":{"input":0}}}},
            "account_day_history":{"cursor":{"daySchema":1,"priorPublisherTotals":{"prior":0}}}
        }});
        let evidence = peer_evidence(&doc);
        assert_eq!(evidence["device"], doc["activity"]["device"]);
        assert_eq!(evidence["device_projects"], doc["activity"]["device_projects"]);
        assert_eq!(evidence["cursor"], doc["activity"]["account"]["cursor"]);
        assert_eq!(evidence["cursor_day_history"], doc["activity"]["account_day_history"]["cursor"]);
        assert!(evidence["cursor_read_at"].is_null(), "snapshot time is not source-read time");
        assert!(peer_evidence(&json!({}))["device"].is_null(), "missing evidence is not a zero read");
        assert_eq!(evidence["generated_at"], doc["generated_at"]);
    }

    #[test]
    fn one_failed_peer_does_not_mark_a_recent_healthy_peer_cached() {
        use crate::engine::SessionContact;
        use crate::sync::Peer;
        use std::sync::Arc;
        let now = now_secs();
        let mut state = crate::engine::test_state();
        state.settings.sync_enabled = true;
        let warning = "Peer unreachable";
        state.sync.poll_error = Some(warning.into());
        for (id, error) in [("failed", Some(warning)), ("healthy", None)] {
            let doc = json!({"schema": crate::snapshot::SCHEMA, "generated_at": crate::util::iso(now),
                "device": {"id": id, "name": id, "platform": "macos"}});
            state.peers.insert(id.into(), Arc::new(Peer::from_doc(doc, now).unwrap()));
            state.sync.contacts.insert(id.into(), SessionContact { received_at: now, error: error.map(str::to_owned) });
        }

        let activity = activity_view(&state);
        let devices = activity["devices"].as_array().unwrap();
        let failed = devices.iter().find(|device| device["id"] == "failed").unwrap();
        let healthy = devices.iter().find(|device| device["id"] == "healthy").unwrap();
        assert_eq!(failed["connected"], false);
        assert_eq!(failed["sync_error"], warning);
        assert_eq!(healthy["connected"], true);
        assert!(healthy["sync_error"].is_null());
    }

    #[test]
    fn new_earlier_sorting_account_does_not_retarget_an_antigravity_model_selection() {
        let mut state = crate::engine::test_state();
        state.settings.enabled = Some(vec![Provider::Antigravity]);
        let insert = |email, at| {
            let data = json!({"userStatus":{"email":email, "models":[{"label":"Model (High)","quotaInfo":{"remainingFraction":0.3}}]}});
            let mut report = crate::antigravity::report(&serde_json::to_vec(&data).unwrap()).unwrap();
            report.observed_at = Some(at);
            crate::quota_accounts::Observation::from_report(Provider::Antigravity, &report).unwrap()
        };
        std::sync::Arc::make_mut(&mut state.quota_accounts).record(insert("b@example.com", 1000.0));
        let id = all_plan_rows(&state, &[], 1500.0)[0]["id"].clone();
        std::sync::Arc::make_mut(&mut state.quota_accounts).record(insert("a@example.com", 1200.0));
        state.settings.hide_emails = true;
        let rows = all_plan_rows(&state, &[], 1500.0);
        assert_ne!(rows[0]["id"], id);
        assert_eq!(rows[1]["id"], id, "the selected owner keeps the same opaque identifier");
        assert!(!id.as_str().unwrap().contains("example"));
    }

    #[test]
    fn cursor_activity_uses_opaque_owner_keys_and_distinct_private_labels() {
        use crate::cursor::ActivityAccount;
        use std::sync::Arc;
        let mut state = crate::engine::test_state();
        let saved = "Issuer-B|same-tail-12345";
        let current = "issuer-b|same-tail-12345";
        let earlier = "A_RAW_9";
        let account = |subject: &str, at| ActivityAccount {
            subject: subject.into(), fetched_through: Some(at), ..Default::default()
        };
        let accounts = Arc::make_mut(&mut state.cursor_activity_accounts);
        accounts.accounts.extend([(saved.into(), account(saved, 100.0)), (current.into(), account(current, 200.0))]);
        accounts.last_selected_subject = Some(current.into());
        let initial = activity_view(&state);
        let selected = initial["cursor_activity_owner"].as_str().unwrap();
        let histories = initial["cursor_owned_histories"].as_object().unwrap();
        let saved_key = histories.keys().find(|key| key.as_str() != selected).unwrap().as_str();
        assert_eq!(histories.len(), 2);
        assert_eq!(histories[selected]["read_at"], 200.0);
        assert_eq!(histories[saved_key]["read_at"], 100.0);
        assert_ne!(histories[selected]["label"], histories[saved_key]["label"], "equal suffixes must still be distinguishable");
        assert!(histories[selected]["label"].as_str().unwrap().starts_with("Cursor account · tail-12345"));

        Arc::make_mut(&mut state.cursor_activity_accounts).accounts.insert(earlier.into(), account(earlier, 50.0));
        let unmasked = activity_view(&state);
        state.settings.hide_emails = true;
        let masked = activity_view(&state);
        for doc in [&initial, &unmasked, &masked] {
            let text = doc.to_string();
            assert!(![current, saved, earlier].into_iter().any(|subject| text.contains(subject)));
            assert_eq!(doc["cursor_activity_owner"], selected);
            assert_eq!(doc["cursor_owned_histories"][selected]["read_at"], 200.0);
            assert_eq!(doc["cursor_owned_histories"][saved_key]["read_at"], 100.0);
        }
        assert_eq!(unmasked["hide_emails"], false);
        assert_eq!(masked["hide_emails"], true);
        assert!(!masked.to_string().contains("tail-12345"));
        assert_eq!(unmasked["cursor_owned_histories"][quota_display_id(&QuotaIdentity::Cursor(earlier.into()))]["label"], "Cursor account 1");
        assert_eq!(masked["cursor_owned_histories"][selected]["label"], "Cursor account 3");
        assert_eq!(state.cursor_activity_accounts.last_selected_subject.as_deref(), Some(current));
    }

    #[test]
    fn retained_quota_rows_deduplicate_exact_identity_and_preserve_privacy_and_unknown_reset() {
        let now = 10_000.0;
        use std::sync::Arc;
        let mut state = crate::engine::test_state();
        state.settings.enabled = Some(vec![Provider::Cursor, Provider::Antigravity]);
        let subjects = ["PrivateA|private-suffix", "privatea|private-suffix", "PrivateB|private-suffix"];
        let mut live = Reading::default();
        for (index, subject) in subjects.into_iter().enumerate() {
            let identity = QuotaIdentity::Cursor(subject.into());
            let mut window = entry("cursor/plan", 30.0, 43200, now - 1.0);
            window.bucket_id = "cursor".into();
            window.bucket_name = "Included".into();
            let report = crate::model::UsageReport { quota_identity: Some(identity.clone()), entries: vec![window.clone()],
                observed_at: Some(now - 30.0 - index as f64), ..Default::default() };
            Arc::make_mut(&mut state.quota_accounts).record(crate::quota_accounts::Observation::from_report(Provider::Cursor, &report).unwrap());
            if index == 0 {
                live = Reading { provider: Provider::Cursor, quota_identity: Some(identity), status: "ok".into(),
                    windows: vec![(window, "Billing cycle".into())], updated_at: Some(now - 30.0), ..Default::default() };
            }
        }
        let mut ag = crate::antigravity::report(br#"{"userStatus":{"email":"private@example.com",
            "models":[{"label":"Model (High)","quotaInfo":{"remainingFraction":0.3,"resetTime":9900}},
            {"label":"Model (Low)","quotaInfo":{"remainingFraction":null}}]}}"#).unwrap();
        ag.observed_at = Some(now - 90.0);
        Arc::make_mut(&mut state.quota_accounts).record(crate::quota_accounts::Observation::from_report(Provider::Antigravity, &ag).unwrap());
        let peer = Reading { provider: Provider::Antigravity, account: Some("private@example.com".into()),
            via: Some("Sample peer".into()), windows: ag.entries.iter().map(|e| (e.clone(), e.window.label())).collect(),
            updated_at: Some(now - 50.0), ..Default::default() };
        state.settings.hide_emails = false;
        let rows = all_plan_rows(&state, &[live.clone(), peer.clone()], now);
        let cursor: Vec<_> = rows.iter().filter(|row| row["provider"] == "cursor").collect();
        assert_eq!(cursor.len(), 3);
        assert_eq!(cursor.iter().filter(|row| row["current"] == true).count(), 1);
        assert_eq!(cursor.iter().map(|row| row["account"].as_str().unwrap()).collect::<BTreeSet<_>>().len(), 3);
        let peer_row = rows.iter().find(|row| row["source"] == "Sample peer").unwrap();
        assert_eq!(peer_row["current"], false);
        assert_eq!(peer_row["identified"], false);
        state.settings.hide_emails = true;
        let masked = all_plan_rows(&state, &[live.clone(), peer], now);
        let text = serde_json::to_string(&masked).unwrap();
        assert!(!text.contains("private-suffix") && !text.contains("private@example.com"));
        let card = retained_quota_card(&state, &live, &quota_labels(&state, live.quota_identity.clone()), now).unwrap();
        assert!(card["rows"][0]["windows"][0]["remaining"].is_null(), "a passed reset leaves current remaining unknown");
        assert_eq!(card["rows"][0]["windows"][0]["last_remaining"], 70.0);
    }

    #[test]
    fn saved_quota_is_faded_and_timed_in_the_provider_card_dock_and_tray() {
        let provider = Provider::Antigravity;
        let mut state = crate::engine::test_state();
        state.settings.enabled = Some(vec![provider]);
        state.settings.hide_emails = true;
        state.settings.antigravity_combined = true;
        let mut report = crate::antigravity::report(br#"{"userStatus":{"email":"fixture@example.test",
            "models":[{"label":"Fixture model","quotaInfo":{"remainingFraction":0.28,"resetTime":9900}}]}}"#).unwrap();
        report.observed_at = Some(9800.0);
        std::sync::Arc::make_mut(&mut state.quota_accounts).record(crate::quota_accounts::Observation::from_report(provider, &report).unwrap());
        let value = view(&state, &Value::Null);
        let card = &value["cards"][0];
        let dock = &value["dock"][0];
        assert_eq!(card["status"], "stale");
        assert_eq!(card["account"], "Antigravity account 1");
        assert_eq!(card["retained_quota"]["rows"][0]["current"], false);
        assert_eq!(card["headline"]["left_text"], "28%");
        assert_eq!(card["headline"]["meter"], "stale");
        assert_eq!(card["headline"]["reset_text"], "Reset unconfirmed");
        assert!(card["headline"]["elapsed"].is_null());
        assert!(card["runway"].is_null());
        let note = card["saved_quota_note"].as_str().unwrap();
        let observed = chrono::DateTime::from_timestamp(9800, 0).unwrap().with_timezone(&chrono::Local);
        assert_eq!(note, format!("Saved quota · Last read {} · Current quota unknown", observed.format("%Y-%m-%d %H:%M:%S %:z")));
        assert_eq!(dock["saved_quota_note"], note);
        assert_eq!(dock["faded"], true);
        assert_eq!(dock["current"], false);
        assert!(dock["reset_short"].is_null());
        assert!(dock["tip"]["lines"].as_array().unwrap().iter().any(|line| line == note));
        let (tray, meter) = tray_summary(&state);
        assert!(tray.contains("Antigravity 28% last known"));
        assert!(!meter.current);
        assert_eq!(value["overview"]["chips"][0]["text"], "28% last known");
    }

    #[test]
    fn display_punctuation_remains_utf8() {
        assert_eq!(percent(None), "\u{2014}");
        let source = include_str!("view.rs");
        for broken in ["\u{00e2}\u{20ac}", "\u{00c2}\u{00b7}", "\u{00c3}\u{2014}"] {
            assert!(!source.contains(broken), "display source contains corrupt UTF-8 punctuation");
        }
    }

    #[test]
    fn credits_row_keeps_unavailable_zero_and_stale_states_explicit() {
        assert_eq!(codex_credits_view(None, false)["text"], "Unavailable");
        let credits = crate::model::CodexCredits { has_credits: true, unlimited: false, balance: Some("125.5000000000".into()), stale: false };
        assert_eq!(codex_credits_view(Some(&credits), false)["text"], "125.5 credits");
        assert_eq!(codex_credits_view(Some(&credits), true)["text"], "125.5 credits · Out of date");
        let zero = crate::model::CodexCredits { has_credits: false, balance: Some("0".into()), ..credits };
        assert_eq!(codex_credits_view(Some(&zero), false)["text"], "No credits");
        // The detailed dock shows only credits usable now.
        assert_eq!(credits.short_label().as_deref(), Some("125.5 cr"));
        assert_eq!(zero.short_label(), None);
        assert_eq!(crate::model::CodexCredits { stale: true, ..credits.clone() }.short_label(), None);
    }

    #[test]
    fn fresh_cached_account_age_cannot_hide_stale_credit_metadata() {
        let now = 10_000.0;
        let account = CachedAccount { email:"user@example.com".into(),plan:None,account_type:None,workspace:None,
            entries:vec![],available_reset_count:None,updated_at:now,token_usage:None,device:Some("Mac".into()),account_uuid:None,organization_uuid:None,source_unavailable:false, quota_source: None, quota_unconfirmed: false, quota_unconfirmed_at: None, announced_reset_at: None,
            codex_credits:Some(crate::model::CodexCredits { has_credits:true,unlimited:false,balance:Some("125.5".into()),stale:true }) };
        let view = account_view(&account, Provider::Codex, now, false);
        assert_eq!(view["stale"], false);
        assert_eq!(view["codex_credits"]["stale"], true);
        assert_eq!(view["codex_credits"]["text"], "125.5 credits · Out of date");
        assert!(!account.codex_credits.as_ref().unwrap().actionable());
    }

    #[test]
    fn fresh_timestamp_with_failed_source_is_stale_and_not_recent_capacity() {
        let now = 10_000.0;
        let window = entry("claude/session", 25.0, 300, 20_000.0);
        let reading = Reading { provider: Provider::Claude, plan: None, account: Some("live@example.com".into()),
            account_type: None, workspace: None, updated_at: Some(now), status: "ok".into(), error: None,
            windows: vec![(window.clone(), "5 hours".into())], headline: Some(window.id.clone()), details: vec![],
            promotions: vec![], available_resets: None, codex_credits: None, via: None, fix: None, refreshing: false,
            ..Default::default() };
        let account = CachedAccount { email: "saved@example.com".into(), plan: None, account_type: None, workspace: None,
            entries: vec![window], available_reset_count: None, codex_credits: None, updated_at: now - 60.0,
            token_usage: None, device: Some("Peer".into()), account_uuid: None, organization_uuid: None, source_unavailable: true, quota_source: None, quota_unconfirmed: false, quota_unconfirmed_at: None, announced_reset_at: None };
        let row = account_view(&account, Provider::Claude, now, false);
        assert_eq!(row["stale"], true);
        assert_eq!(row["windows"][0]["left_text"], "75% then");
        let pool = account_pool(&reading, &[account], now).unwrap();
        assert_eq!(pool["windows"][0]["recent"], 1, "only the healthy local sign-in counts as recent");
        assert_eq!(pool["windows"][0]["saved"], 1);
    }

    #[test]
    fn aggregates_each_window_with_recent_and_last_known_coverage() {
        let now = 10_000.0;
        let recent = vec![entry("codex/5h", 40.0, 300, 20_000.0), entry("codex/week", 60.0, 10_080, 30_000.0)];
        let reading = Reading {
            provider: Provider::Codex, plan: Some("Pro".into()), account: Some("live@example.com".into()),
            account_type: None, workspace: None,
            updated_at: Some(now - 60.0), status: "ok".into(), error: None,
            windows: recent.iter().cloned().map(|e| (e.clone(), e.window.label())).collect(),
            headline: Some("codex/5h".into()), details: vec![], promotions: vec![], available_resets: None,
            codex_credits: None,
            via: None, fix: None, refreshing: false,
            ..Default::default()
        };
        let stale = CachedAccount { email: "older@example.com".into(), plan: Some("Pro Lite".into()),
            account_type: None, workspace: Some("Private workspace".into()),
            entries: vec![entry("codex/5h", 20.0, 300, 20_000.0), entry("codex/5h-scoped", 50.0, 300, 20_000.0),
                entry("codex/week", 30.0, 10_080, 9_000.0)],
            available_reset_count: None, codex_credits: None, updated_at: now - 1_000.0, token_usage: None, device: None,
            account_uuid: None, organization_uuid: None, source_unavailable: false, quota_source: None, quota_unconfirmed: false, quota_unconfirmed_at: None, announced_reset_at: None };
        let private_view = account_view(&stale, Provider::Codex, now, true);
        assert!(private_view["workspace"].is_null(), "workspace follows email privacy setting");
        let pool = account_pool(&reading, &[stale], now).unwrap();
        assert_eq!(pool["total"], 2);
        assert_eq!(pool["windows"][0]["label"], "5 hours");
        assert_eq!(pool["windows"][0]["recent"], 1);
        assert_eq!(pool["windows"][0]["observed"], 2);
        assert_eq!(pool["windows"][0]["saved"], 1);
        assert!(pool.get("limit_shares_left").is_none(), "unlike paid tiers have no combined quota");
        assert_eq!(pool["windows"][0]["observed"], 2, "one account contributes once per duration");
        assert_eq!(pool["windows"][1]["label"], "Week");
        assert_eq!(pool["windows"][1]["observed"], 1, "reset saved reading is excluded");
    }

    #[test]
    fn planning_actions_follow_exact_local_identity_and_preserve_unknown_providers() {
        use crate::model::UsageReport;
        use crate::settings::AccountCategory;
        let now = 10_000.0;
        let mut state = crate::engine::test_state();
        state.settings.enabled = Some(Provider::ALL.to_vec());
        state.settings.hide_emails = true;
        for (plan, kind) in [("Plus", "personal"), ("Team", "workspace")] {
            std::sync::Arc::make_mut(&mut state.accounts).record(&UsageReport {
                account: Some("private@example.com".into()), plan: Some(plan.into()), account_type: Some(kind.into()),
                entries: vec![entry("codex/session", 60.0, 300, now + 1200.0)], ..Default::default()
            }, now - 200.0, None);
        }
        let claude = |org: &str, email: &str| UsageReport {
            account: Some(email.into()), plan: Some("Team".into()), workspace: Some("Fixture workspace".into()),
            account_uuid: Some("fixture-account".into()), organization_uuid: Some(org.into()),
            entries: vec![Entry { bucket_id: "claude".into(), ..entry("claude/session", 60.0, 300, now + 1200.0) }],
            ..Default::default()
        };
        std::sync::Arc::make_mut(&mut state.claude_accounts).record(&claude("local-org", "private@example.com"), now - 100.0, None);
        std::sync::Arc::make_mut(&mut state.claude_accounts).record(&claude("peer-org", "peer@example.com"), now - 50.0, Some("Peer"));
        let subject = "fixture-provider|very-private-subject";
        let cursor = UsageReport { quota_identity: Some(QuotaIdentity::Cursor(subject.into())), observed_at: Some(now - 100.0),
            plan: Some("Fixture".into()), entries: vec![Entry { bucket_id: "cursor".into(),
                ..entry("cursor/plan", 35.0, 300, now + 1200.0) }], ..Default::default() };
        let observation = crate::quota_accounts::Observation::from_report(Provider::Cursor, &cursor).unwrap();
        crate::quota_accounts::QuotaUpdate::Observed(observation).apply(std::sync::Arc::make_mut(&mut state.quota_accounts));
        let payload = planning_view(&state, now);
        let rows = payload["rows"].as_array().unwrap();
        assert_eq!(rows.len(), 5, "two Codex plan classes, local Claude, local Cursor, one unknown Antigravity");
        let unknown = rows.iter().find(|row| row["provider"] == "antigravity").unwrap();
        assert_eq!(unknown["identified"], false);
        assert!(unknown["action"].is_null());
        assert_eq!(unknown["status"], "pending");
        let wire = payload.to_string();
        for private in [subject, "private@example.com", "peer@example.com", "local-org", "peer-org", "Fixture workspace"] {
            assert!(!wire.contains(private), "{private} is not exposed by planning");
        }

        let tokens: Vec<_> = rows.iter().filter_map(|row| row["action"].as_str().map(str::to_owned)).collect();
        let keys: BTreeSet<_> = tokens.iter().map(|token| resolve_planning_token(&state, token, now).unwrap()).collect();
        assert_eq!(keys.len(), 4);
        assert!(resolve_planning_token(&state, subject, now).is_none());
        let claude_row = rows.iter().find(|row| row["provider"] == "claude").unwrap();
        assert_eq!(claude_row["category"], "uncategorized", "plan and workspace do not infer a category");
        let token = claude_row["action"].as_str().unwrap();
        let key = resolve_planning_token(&state, token, now).unwrap();
        state.settings.account_categories.insert(key.clone(), AccountCategory::Work);
        std::sync::Arc::make_mut(&mut state.claude_accounts).record(&claude("LOCAL-ORG", "renamed@example.com"), now - 10.0, None);
        let next = planning_view(&state, now);
        let renamed = next["rows"].as_array().unwrap().iter().find(|row| row["provider"] == "claude").unwrap();
        assert_eq!(renamed["action"], token, "presentation and row order cannot redirect a category edit");
        assert_eq!(renamed["category"], "work", "an explicit category survives a presentation change");
        assert_eq!(resolve_planning_token(&state, token, now), Some(key));
        state.settings.enabled = Some(vec![Provider::Codex]);
        assert!(resolve_planning_token(&state, token, now).is_none());
    }

    #[test]
    fn planning_distinguishes_an_unavailable_read_from_invalidation() {
        let now = 10_000.0;
        let mut state = crate::engine::test_state();
        state.settings.enabled = Some(vec![Provider::Codex]);
        let report = crate::model::UsageReport {
            account: Some("fixture@example.com".into()), account_type: Some("personal".into()), plan: Some("Plus".into()),
            entries: vec![entry("codex/session", 60.0, 300, now + 1200.0)], ..Default::default()
        };
        std::sync::Arc::make_mut(&mut state.accounts).record(&report, now - 30.0, None);
        let mut meter = crate::engine::Meter::default();
        meter.report = Some(report); meter.updated_at = Some(now - 30.0); meter.error = Some("Synthetic failure".into());
        state.meters.insert(Provider::Codex, meter);
        let failed = &planning_view(&state, now)["rows"][0];
        assert_eq!(failed["healthy"], false);
        assert_eq!(failed["invalidated"], false, "the last successful observation remains available for the idle assumption");
        assert_eq!(failed["observed"], now - 30.0);
        assert_eq!(failed["windows"][0]["used"], 60.0);
        std::sync::Arc::make_mut(&mut state.accounts).accounts[0].quota_unconfirmed = true;
        let conflicted = &planning_view(&state, now)["rows"][0];
        assert_eq!(conflicted["healthy"], false);
        assert_eq!(conflicted["invalidated"], true, "an equal-timestamp headline cannot replace an invalidated cache row");
    }

    #[test]
    fn claude_aliases_group_by_owner_without_merging_same_display_organizations() {
        let now = 10_000.0;
        let mut state = crate::engine::test_state();
        state.settings.enabled = Some(vec![Provider::Claude]);
        state.settings.density = "standard".into();
        state.settings.hide_emails = false;
        let report = |email: &str, org: Option<&str>, used| crate::model::UsageReport {
            account: Some(email.into()), account_uuid: Some("acct".into()), organization_uuid: org.map(str::to_string),
            plan: Some("Team".into()), workspace: Some("Same workspace".into()),
            entries: vec![Entry { bucket_id: "claude".into(), bucket_name: "Claude".into(),
                ..entry("claude/session", used, 300, now + 1200.0) }],
            ..Default::default()
        };
        let live = report("old@example.com", Some("ORG-A"), 30.0);
        let mut meter = crate::engine::Meter::default();
        meter.report = Some(live);
        meter.updated_at = Some(now - 60.0);
        let reading = Reading::from_meter(Provider::Claude, &meter, now);
        for (org, used) in [("org-a", 40.0), ("org-b", 60.0)] {
            let verified = report("renamed@example.com", Some(org), used);
            std::sync::Arc::make_mut(&mut state.claude_accounts).record(&verified, now - 30.0, None);
            std::sync::Arc::make_mut(&mut state.burn).record(Provider::Claude, &verified, now - 30.0);
            state.claude_logins.make_mut().push(ClaudeLogin {
                login: crate::claude::Login { dir: org.into(), custom: true },
                identity: Some(crate::claude::Identity {
                    email: "renamed@example.com".into(), account_uuid: Some("acct".into()),
                    organization_uuid: Some(org.into()), workspace: Some("Same workspace".into()), ..Default::default()
                }),
                result: if org == "org-a" { Ok(verified) } else {
                    Err(crate::model::ReadError::new("Synthetic expired sign-in").with_fix(crate::model::Fix::RenewClaude))
                },
                read_at: now - 30.0,
                headline: org == "org-a",
            });
        }
        let accounts = state.merged_accounts_for(Provider::Claude, false);
        let pool = account_pool(&reading, &accounts, now).unwrap();
        assert_eq!(pool["total"], 2);
        assert_eq!(pool["known"], 2);
        let card = card(&state, &reading, &[], &accounts, now);
        let rows = card["accounts"].as_array().unwrap();
        assert_eq!(rows.len(), 2);
        let current = rows.iter().find(|row| row["current"] == true).unwrap();
        assert_eq!(current["login"]["name"], "org-a");
        let other = rows.iter().find(|row| row["current"] == false).unwrap();
        assert_eq!(other["login"]["name"], "org-b");
        assert_eq!(other["login"]["renewable"], true);
        let rows = all_plan_rows(&state, &[reading], now);
        assert_eq!(rows.len(), 2);
        assert!(rows.iter().all(|row| row["account"] == "renamed@example.com"));
        assert_eq!(state.burn.samples["claude"]["claude/session"].len(), 2, "the raw history stays stored");
        assert_eq!(rows[0]["windows"][0]["history"][0]["u"], 40.0);
        assert_eq!(rows[1]["windows"][0]["history"][0]["u"], 60.0);
        let current = rows.iter().find(|row| row["current"] == true).unwrap();
        assert_eq!(current["windows"][0]["used"], 40.0);
        let other = rows.iter().find(|row| row["current"] == false).unwrap();
        assert_eq!(other["windows"][0]["used"], 60.0);
    }

    #[test]
    fn same_email_claude_team_counts_as_a_separate_login() {
        let now = 10_000.0;
        let live_entry = entry("claude/session", 25.0, 300, 20_000.0);
        let reading = Reading {
            provider: Provider::Claude, plan: Some("Pro".into()), account: Some("a@example.com".into()),
            account_type: Some("claude_pro".into()), workspace: None,
            updated_at: Some(now - 30.0), status: "ok".into(), error: None,
            windows: vec![(live_entry.clone(), live_entry.window.label())], headline: Some("claude/session".into()),
            details: vec![], promotions: vec![], available_resets: None, codex_credits: None, via: None, fix: None, refreshing: false,
            ..Default::default()
        };
        let team = CachedAccount { email: "A@example.com".into(), plan: Some("Team".into()),
            account_type: Some("claude_for_teams".into()), workspace: Some("Studio".into()),
            entries: vec![entry("claude/session", 50.0, 300, 20_000.0)],
            available_reset_count: None, codex_credits: None, updated_at: now - 60.0, token_usage: None, device: None,
            account_uuid: None, organization_uuid: None, source_unavailable: false, quota_source: None, quota_unconfirmed: false, quota_unconfirmed_at: None, announced_reset_at: None };
        let pool = account_pool(&reading, &[team], now).unwrap();
        assert_eq!(pool["total"], 2);
        assert_eq!(pool["windows"][0]["observed"], 2);
    }
}

/// The iPhone's LoginBoard rules on Windows (LoginBoardTests): the Week leads, any used-up main
/// window puts the login at limit with a time it is back, Cursor's plan and single Antigravity
/// models never block, and older or relayed readings never look current.
#[cfg(test)]
mod login_limit_tests {
    use super::*;

    const NOW: f64 = 1_800_000_000.0;

    fn window(id: &str, used: Option<f64>, minutes: Option<i64>, reset_in: Option<f64>) -> Entry {
        Entry { id: id.into(), bucket_id: id.split('/').next().unwrap_or(id).into(), bucket_name: "Fixture".into(),
            window: Window::new(used, minutes, reset_in.map(|r| NOW + r), None) }
    }

    fn reading(provider: Provider, windows: Vec<(Entry, &str)>, headline: &str) -> Reading {
        Reading { provider, plan: None, account: Some("one@example.com".into()), account_type: None, workspace: None,
            updated_at: Some(NOW - 30.0), status: "ok".into(), error: None,
            windows: windows.into_iter().map(|(entry, label)| (entry, label.to_string())).collect(),
            headline: Some(headline.into()), details: vec![], promotions: vec![], available_resets: None,
            codex_credits: None, via: None, fix: None, refreshing: false, ..Default::default() }
    }

    fn claude(short: f64, week: f64) -> Reading {
        reading(Provider::Claude, vec![
            (window("claude/five_hour", Some(short), Some(300), Some(4_800.0)), "5 hours"),
            (window("claude/seven_day", Some(week), Some(10_080), Some(4.0 * 86_400.0)), "Week"),
        ], "claude/seven_day")
    }

    fn labels(windows: &[&(Entry, String)]) -> Vec<String> {
        windows.iter().map(|(_, label)| label.clone()).collect()
    }

    #[test]
    fn an_exhausted_five_hours_puts_the_login_at_limit_while_the_week_leads() {
        let blocked = claude(100.0, 50.0);
        let limits = super::limits(&blocked, NOW);
        assert_eq!(labels(&limits.blocking), ["5 hours"]);
        assert_eq!(limits.back_at, Some(NOW + 4_800.0));
        let back = clock_text(NOW + 4_800.0, NOW);
        assert_eq!(limits.blocked_text(Provider::Claude, NOW).unwrap(), format!("5 hours: at limit · back {back}"));
        let chip = runway_chip(&blocked, NOW);
        assert_eq!(chip["state"], "at_limit", "never an OK chip beside a blocked login");
        assert_eq!(chip["text"], format!("at limit · back {back}"));
        let dock = dock_item(&blocked, NOW);
        assert_eq!(dock["used"], 50.0, "the Week stays the number shown");
        assert_eq!(dock["meter"], "ok");
        assert_eq!(dock["at_limit"], true);
        assert_eq!(dock["sub"]["meter"], "exhausted", "the 5 hours draws an empty track with a stop mark");
        assert_eq!(dock["tip"]["lines"][0], format!("5 hours: at limit · back {back}"));
        assert_eq!(dock["tip"]["alerts"][0], 0);
        let notes = limit_notes(&blocked, &limits, false, NOW);
        assert_eq!(notes[0]["tone"], "crit");
        assert_eq!(notes[0]["text"], format!("5 hours: at limit · back {back}"));
        assert_eq!(urgency(&blocked, NOW), 0.0, "a blocked login is the Burn default");
        let (text, meter) = tray_summary_at(&[blocked], NOW);
        assert!(text.contains(&format!("Claude at limit · back {back}")), "{text}");
        assert_eq!(meter, TrayMeter { used: Some(50), stop: true, blocked: true, current: true });

        // Both used up: the login is back only when the later window resets.
        let both = claude(100.0, 100.0);
        let limits = super::limits(&both, NOW);
        assert_eq!(labels(&limits.blocking), ["5 hours", "Week"]);
        assert_eq!(limits.back_at, Some(NOW + 4.0 * 86_400.0));
        assert_eq!(dock_item(&both, NOW)["meter"], "exhausted");
        // A blocker without a reset time leaves the comeback unknown, never another window's reset.
        let mut no_week_reset = claude(100.0, 100.0);
        no_week_reset.windows[1].0.window.resets_at = None;
        assert_eq!(super::limits(&no_week_reset, NOW).blocked_text(Provider::Claude, NOW).unwrap(),
            "5 hours and Week: at limit · back time unknown");

        // "Back" is promised only when every other main window is known and current.
        let mut unknown_week = claude(100.0, 50.0);
        unknown_week.windows[1].0.window.resets_at = Some(NOW - 60.0);
        assert!(limits_back(&unknown_week).is_none());
        assert!(super::limits(&unknown_week, NOW).blocked_text(Provider::Claude, NOW).unwrap().starts_with("5 hours: at limit · resets "));

        // A Week whose reset just passed, or that has no reset time, gives no runway, yet the used-up
        // 5 hours read now still decides the chip, Minimal's order and the tray ring.
        for week_reset in [Some(NOW - 60.0), None] {
            let mut unconfirmed = claude(100.0, 40.0);
            unconfirmed.windows[1].0.window.resets_at = week_reset;
            let chip = runway_chip(&unconfirmed, NOW);
            assert_eq!(chip["state"], "at_limit", "a Week without runway never hides a used-up 5 hours: {chip}");
            // A passed Week reset leaves the Week unconfirmed, so no back time; a Week without a
            // reset time is still a current reading, so the 5 hours' reset is when the login is back.
            let back = if week_reset.is_some() { "at limit".to_string() } else { format!("at limit · back {}", clock_text(NOW + 4_800.0, NOW)) };
            assert_eq!(chip["text"], back);
            assert!(chip["help"].as_str().unwrap().contains("5 hours: at limit"), "{chip}");
            let dock = dock_item(&unconfirmed, NOW);
            assert_eq!(dock["at_limit"], true);
            assert!(dock["via"].is_null(), "Minimal ranks a login blocked here first (dock.js tightest)");
            let codex = reading(Provider::Codex, vec![(window("codex/secondary", Some(10.0), Some(10_080), Some(86_400.0)), "Week")], "codex/secondary");
            let (text, meter) = tray_summary_at(&[codex, unconfirmed], NOW);
            assert!(text.contains("Claude at limit"), "{text}");
            assert_eq!(meter, TrayMeter { used: Some(40), stop: true, blocked: true, current: week_reset.is_none() },
                "the stop mark shows; a Week whose reset passed draws its arc gray");
        }
    }

    fn limits_back(reading: &Reading) -> Option<f64> {
        super::limits(reading, NOW).back_at
    }

    #[test]
    fn the_five_hour_pace_shows_without_expanding() {
        // 220 of 300 minutes elapsed: an even burn would have used 73%.
        let ahead = claude(90.0, 20.0);
        let dock = dock_item(&ahead, NOW);
        assert_eq!(dock["pace"]["glance"], "+17");
        assert_eq!(dock["pace"]["tone"], "ahead");
        let lines = dock["tip"]["lines"].as_array().unwrap();
        let index = lines.iter().position(|line| line == "5-hour pace · 17 pts ahead").expect("tip names the pace");
        assert!(dock["tip"]["alerts"].as_array().unwrap().iter().any(|i| i == index), "ahead of pace is a warning line");
        let (text, _) = tray_summary_at(&[ahead.clone()], NOW);
        assert_eq!(text, "AI Meter\nClaude 80% left · 5h +17");
        let under = claude(40.0, 20.0);
        assert_eq!(dock_item(&under, NOW)["pace"]["text"], "33 pts under");
        // Not current, or the 5 hours already at its limit: no pace.
        let mut stale = ahead.clone();
        stale.status = "stale".into();
        assert!(dock_item(&stale, NOW)["pace"].is_null());
        assert!(dock_item(&claude(100.0, 20.0), NOW)["pace"].is_null());
        assert_eq!(tray_summary_at(&[claude(100.0, 20.0)], NOW).0.contains("5h"), false);
    }

    #[test]
    fn the_week_decides_while_a_nearly_empty_short_window_still_has_room() {
        for short in [99.0, 99.5] {
            let reading = claude(short, 20.0);
            assert!(!super::limits(&reading, NOW).at_limit(), "{short}% used still reads 1% left");
            let dock = dock_item(&reading, NOW);
            assert_eq!(dock["at_limit"], false);
            assert_eq!(dock["meter"], "ok");
            assert_eq!(dock["sub"]["meter"], "crit");
            assert_ne!(runway_chip(&reading, NOW)["state"], "at_limit");
            let notes = limit_notes(&reading, &super::limits(&reading, NOW), false, NOW);
            assert_eq!(notes.len(), 1);
            assert_eq!(notes[0]["text"], format!("5 hours nearly out · resets {}", clock_text(NOW + 4_800.0, NOW)), "the short window is named");
            assert_eq!(notes[0]["tone"], "warn");
            assert_eq!(runway_chip(&reading, NOW)["state"], "ok", "a healthy Week decides the chip");
        }
        // The Week's level decides the chip, never the pace alone (the iPhone's Nearly out and Low).
        let mut nearly = claude(10.0, 97.0);
        nearly.windows[1].0.window.resets_at = Some(NOW + 7_200.0);
        let chip = runway_chip(&nearly, NOW);
        assert_eq!((chip["text"].as_str().unwrap(), chip["state"].as_str().unwrap()), ("3% · nearly out", "nearly_out"));
        let mut low = claude(10.0, 85.0);
        low.windows[1].0.window.resets_at = Some(NOW + 86_400.0);
        let chip = runway_chip(&low, NOW);
        assert_eq!((chip["text"].as_str().unwrap(), chip["state"].as_str().unwrap()), ("15% · low", "low"));
        // A used-up model cap leaves the login usable; the Week still decides.
        let mut capped = claude(10.0, 20.0);
        capped.windows.push((window("fable/seven_day", Some(100.0), Some(10_080), Some(86_400.0)), "Fable · Week".into()));
        let limits = super::limits(&capped, NOW);
        assert!(!limits.at_limit());
        assert_eq!(labels(&limits.caps), ["Fable · Week"]);
        assert!(limits.cap_notes(Provider::Claude, NOW)[0].ends_with("other limits still apply"));
        let chip = runway_chip(&capped, NOW);
        assert_eq!((chip["text"].as_str().unwrap(), chip["state"].as_str().unwrap()), ("80% · cap at limit", "tight"), "a used-up cap is never ok");
    }

    #[test]
    fn cursor_and_antigravity_limits_never_block_the_login() {
        let cursor = reading(Provider::Cursor, vec![
            (window("cursor/plan", Some(100.0), Some(43_200), Some(10.0 * 86_400.0)), "Billing cycle"),
            (window("auto/plan", Some(100.0), Some(43_200), Some(10.0 * 86_400.0)), "Auto"),
        ], "cursor/plan");
        let limits = super::limits(&cursor, NOW);
        assert!(limits.blocking.is_empty());
        assert_eq!(limits.back_at, None);
        let notes = limits.cap_notes(Provider::Cursor, NOW);
        assert!(notes[0].starts_with("Billing cycle: included usage used · resets "), "{}", notes[0]);
        assert!(notes[0].ends_with("bonus or on-demand usage may continue"));
        assert!(notes[1].starts_with("Auto: at limit"));
        let chip = runway_chip(&cursor, NOW);
        assert!(chip["text"].as_str().unwrap().starts_with("plan used · "), "{chip}");
        assert_eq!(chip["state"], "tight");
        assert!(chip["help"].as_str().unwrap().contains("Plan used · resets in "), "{chip}");
        assert!(!chip["help"].as_str().unwrap().contains("Used up"));
        let tip: Vec<String> = serde_json::from_value(dock_item(&cursor, NOW)["tip"]["lines"].clone()).unwrap();
        assert!(tip.iter().any(|l| l.starts_with("Plan used · resets in ")), "{tip:?}");
        assert!(tip.iter().all(|l| !l.contains("Used up")), "Cursor's plan never reads as used up: {tip:?}");
        let r = cursor.runway(NOW).unwrap();
        assert_eq!(runway_text(&cursor, &r).0, "Plan used");
        assert_eq!(urgency(&cursor, NOW), 5_000.0);
        assert_eq!(dock_item(&cursor, NOW)["at_limit"], false);
        let (text, meter) = tray_summary_at(&[cursor], NOW);
        assert_eq!(text, "AI Meter\nCursor 0% left", "no at-limit claim for Cursor's plan");
        assert_eq!(meter, TrayMeter { used: Some(100), stop: true, blocked: false, current: true },
            "a used-up plan is an empty ring with a stop mark, not a blocked login");

        // One capped model: the provider leads with the model that has room (engine's display headline).
        let models = |opus: f64, gemini: f64| reading(Provider::Antigravity, vec![
            (window("antigravity/Claude Opus 4.6", Some(opus), None, Some(3_600.0)), "Claude Opus 4.6"),
            (window("antigravity/Gemini 3.1 Pro", Some(gemini), None, Some(7_200.0)), "Gemini 3.1 Pro"),
        ], if opus <= gemini { "antigravity/Claude Opus 4.6" } else { "antigravity/Gemini 3.1 Pro" });
        let one = models(100.0, 20.0);
        let limits = super::limits(&one, NOW);
        assert!(!limits.at_limit());
        assert_eq!(limits.cap_notes(Provider::Antigravity, NOW), ["1 of 2 models at limit · the others are still available"]);
        assert_eq!(runway_chip(&one, NOW)["text"], "80% · 1 of 2 at limit");
        assert_ne!(runway_chip(&one, NOW)["state"], "exhausted");
        let dock = dock_item(&one, NOW);
        assert_eq!(dock["used"], 20.0);
        assert_eq!(dock["at_limit"], false);
        assert!(urgency(&one, NOW) > 1_000.0, "one capped model is not the Burn default");
        let (text, meter) = tray_summary_at(&[one], NOW);
        assert!(text.contains("Antigravity 80% left"), "{text}");
        assert_eq!(meter, TrayMeter { used: Some(20), stop: false, blocked: false, current: true });
        // Every model used up: the login is back when the first model resets.
        let all = models(100.0, 100.0);
        let limits = super::limits(&all, NOW);
        assert!(limits.at_limit());
        assert_eq!(limits.back_at, Some(NOW + 3_600.0));
        assert!(limits.blocked_text(Provider::Antigravity, NOW).unwrap().starts_with("Every model: at limit · back "));

        // A model past its reset (probably refilled) or without a value is not known to be used up.
        let refilled = reading(Provider::Antigravity, vec![
            (window("antigravity/Claude Opus 4.6", Some(100.0), None, Some(3_600.0)), "Claude Opus 4.6"),
            (window("antigravity/Gemini 3.1 Pro", Some(30.0), None, Some(-60.0)), "Gemini 3.1 Pro"),
        ], "antigravity/Gemini 3.1 Pro");
        let limits = super::limits(&refilled, NOW);
        assert!(!limits.at_limit());
        assert_eq!(limits.back_at, None);
        assert_eq!(limits.cap_notes(Provider::Antigravity, NOW), ["1 of 2 models at limit · the others are still available"]);
        assert_ne!(runway_chip(&refilled, NOW)["state"], "at_limit");
        assert_eq!(dock_item(&refilled, NOW)["at_limit"], false);
        assert_ne!(urgency(&refilled, NOW), 0.0);
        assert!(!tray_summary_at(&[refilled], NOW).1.stop);
        let three = reading(Provider::Antigravity, vec![
            (window("antigravity/Claude Opus 4.6", Some(100.0), None, Some(3_600.0)), "Claude Opus 4.6"),
            (window("antigravity/Gemini 3.1 Pro", Some(100.0), None, Some(7_200.0)), "Gemini 3.1 Pro"),
            (window("antigravity/Gemini 3.8 Flash", Some(30.0), None, Some(-120.0)), "Gemini 3.8 Flash"),
        ], "antigravity/Gemini 3.8 Flash");
        let limits = super::limits(&three, NOW);
        assert!(!limits.at_limit());
        assert_eq!(limits.back_at, None);
        assert_eq!(limits.blocked_text(Provider::Antigravity, NOW), None);
        assert_eq!(limits.cap_notes(Provider::Antigravity, NOW), ["2 of 3 models at limit · the others are still available"]);
        let unknown = reading(Provider::Antigravity, vec![
            (window("antigravity/Claude Opus 4.6", Some(100.0), None, Some(3_600.0)), "Claude Opus 4.6"),
            (window("antigravity/Gemini 3.1 Pro", Some(100.0), None, Some(7_200.0)), "Gemini 3.1 Pro"),
            (window("antigravity/Gemini 3.8 Flash", None, None, None), "Gemini 3.8 Flash"),
        ], "antigravity/Gemini 3.8 Flash");
        let limits = super::limits(&unknown, NOW);
        assert!(!limits.at_limit(), "an unknown model keeps the login from reading as used up");
        assert_eq!(limits.back_at, None);
        assert_eq!(limits.blocked_text(Provider::Antigravity, NOW), None);
        assert_eq!(runway_chip(&unknown, NOW)["state"], "unknown");
    }

    #[test]
    fn stale_relayed_and_unknown_readings_never_look_current() {
        let mut relayed = claude(10.0, 50.0);
        relayed.via = Some("Mac".into());
        let dock = dock_item(&relayed, NOW);
        assert_eq!(dock["current"], false);
        assert_eq!(dock["meter"], "stale", "relayed meters are neutral gray");
        assert_eq!(dock["via"], "Mac");
        let chip = runway_chip(&relayed, NOW);
        assert_eq!(chip["state"], "relayed");
        assert_eq!(chip["text"], "50% · via Mac");
        let mut relayed_blocked = claude(100.0, 50.0);
        relayed_blocked.via = Some("Mac".into());
        assert_eq!(runway_chip(&relayed_blocked, NOW)["text"], "at limit · via Mac");
        assert!(limit_notes(&relayed_blocked, &super::limits(&relayed_blocked, NOW), false, NOW)[0]["text"].as_str().unwrap().ends_with(" · via Mac"));

        let mut stale = claude(10.0, 50.0);
        stale.status = "stale".into();
        stale.updated_at = Some(NOW - 1_500.0);
        let dock = dock_item(&stale, NOW);
        assert_eq!(dock["meter"], "stale");
        assert_eq!(dock["sub"]["meter"], "stale");
        assert!(dock["tip"]["lines"].as_array().unwrap().iter().any(|line| line == "Last known · read 25 min ago"), "{dock}");
        let mut stale_full = claude(100.0, 100.0);
        stale_full.status = "stale".into();
        assert!(!super::limits(&stale_full, NOW).at_limit(), "an old reading never claims at limit");
        assert_eq!(dock_item(&stale_full, NOW)["meter"], "stale", "no stop mark without a current reading");

        let mut unknown = claude(10.0, 50.0);
        unknown.windows[1].0.window.used = None;
        assert_eq!(dock_item(&unknown, NOW)["meter"], "unknown", "unknown never draws like 0% used");

        // Only current readings made here drive the tray ring; the others are qualified in its text.
        let codex = reading(Provider::Codex, vec![(window("codex/secondary", Some(10.0), Some(10_080), Some(86_400.0)), "Week")], "codex/secondary");
        let (text, meter) = tray_summary_at(&[codex.clone(), stale.clone(), relayed.clone()], NOW);
        assert_eq!(text, "AI Meter\nCodex 90% left\nClaude 50% last known\nClaude 50% left via Mac");
        assert_eq!(meter, TrayMeter { used: Some(10), stop: false, blocked: false, current: true });
        let mut relayed_stale = stale.clone();
        relayed_stale.via = Some("Mac".into());
        assert_eq!(tray_summary_at(&[relayed_stale.clone()], NOW).0, "AI Meter\nClaude 50% last known via Mac");
        assert_eq!(tray_summary_at(&vec![relayed_stale.clone(); 5], NOW).0,
            format!("AI Meter\n{}+2 more", "Claude 50% last known via Mac\n".repeat(3)), "a long tip drops whole lines, never a qualifier");
        relayed_stale.via = Some("A device name far longer than the tip allows".into());
        assert_eq!(tray_summary_at(&[relayed_stale], NOW).0, "AI Meter\nClaude 50% last known via A device name far l…");
        let (_, meter) = tray_summary_at(&[stale], NOW);
        assert_eq!(meter, TrayMeter { used: Some(50), stop: false, blocked: false, current: false }, "older values draw a gray ring");
        let (_, meter) = tray_summary_at(&[codex, claude(100.0, 5.0)], NOW);
        assert_eq!(meter, TrayMeter { used: Some(5), stop: true, blocked: true, current: true }, "a blocked login outranks a fuller one");
    }

    #[test]
    fn a_saved_login_is_at_limit_by_the_same_rules_while_its_read_is_current() {
        let account = |five: &str, updated_at: f64, source_unavailable: bool| crate::activity::CachedAccount {
            email: "two@example.com".into(), plan: None, account_type: None, workspace: None,
            entries: vec![window(five, Some(100.0), Some(300), Some(4_800.0)),
                window("claude/seven_day", Some(50.0), Some(10_080), Some(4.0 * 86_400.0))],
            available_reset_count: None, codex_credits: None, updated_at, token_usage: None, device: None,
            account_uuid: None, organization_uuid: None, source_unavailable, quota_source: None, quota_unconfirmed: false, quota_unconfirmed_at: None, announced_reset_at: None };
        let row = account_view(&account("claude/five_hour", NOW - 30.0, false), Provider::Claude, NOW, false);
        assert_eq!(row["at_limit"], true);
        assert_eq!(row["blocked"], format!("5 hours: at limit · back {}", clock_text(NOW + 4_800.0, NOW)));
        for older in [account("claude/five_hour", NOW - 700.0, false), account("claude/five_hour", NOW - 30.0, true)] {
            let row = account_view(&older, Provider::Claude, NOW, false);
            assert!(row["blocked"].is_null(), "an older or failed read never claims at limit: {row}");
            assert_eq!(row["at_limit"], false);
        }
        let cap = account_view(&account("claude_opus/seven_day", NOW - 30.0, false), Provider::Claude, NOW, false);
        assert_eq!(cap["at_limit"], false, "a used-up model cap leaves a saved login usable");
    }

    #[test]
    fn tray_ring_fills_by_what_is_left_and_marks_a_blocked_login() {
        let pixel = |rgba: &[u8], x: usize, y: usize| { let i = (y * 32 + x) * 4; [rgba[i], rgba[i + 1], rgba[i + 2], rgba[i + 3]] };
        let healthy = tray_rgba(&TrayMeter { used: Some(40), stop: false, blocked: false, current: true }, false);
        assert_eq!(pixel(&healthy, 28, 16)[..3], [0x3b, 0x8e, 0xea], "60% left reaches past 3 o'clock");
        assert_ne!(pixel(&healthy, 3, 16)[..3], [0x3b, 0x8e, 0xea], "and not 9 o'clock");
        let blocked = tray_rgba(&TrayMeter { used: Some(100), stop: true, blocked: true, current: true }, false);
        assert_eq!(pixel(&blocked, 16, 2), [0xe8, 0x3b, 0x3b, 0xff], "red stop mark at the top");
        assert_eq!(pixel(&blocked, 28, 16)[..3], [0xe8, 0x3b, 0x3b], "a blocked login tints its track red");
        for (x, y) in [(28, 16), (16, 29), (3, 16)] {
            assert!(pixel(&blocked, x, y)[3] < 0x80, "used up is an empty track, never a full red ring");
        }
        // A used-up plan that does not block the login (Cursor) keeps the stop mark on a plain track.
        let used_up = tray_rgba(&TrayMeter { used: Some(100), stop: true, blocked: false, current: true }, false);
        assert_eq!(pixel(&used_up, 16, 2), [0xe8, 0x3b, 0x3b, 0xff], "stop mark on a used-up window");
        assert_ne!(pixel(&used_up, 28, 16)[..3], [0xe8, 0x3b, 0x3b], "no red-tinted track unless the login is blocked");
        assert_ne!(pixel(&used_up, 3, 16)[..3], [0xe8, 0x3b, 0x3b]);
        let older = tray_rgba(&TrayMeter { used: Some(40), stop: false, blocked: false, current: false }, false);
        let gray = pixel(&older, 28, 16);
        assert!(gray[0] == gray[1] && gray[1] == gray[2], "older values are neutral gray: {gray:?}");
    }

    #[test]
    fn card_and_dock_display_assumed_reset_cleanly_without_unconfirmed_warning() {
        let now = 1_800_000_000.0;
        let week = window("codex/week", Some(80.0), Some(10_080), Some(-60.0));
        let report = crate::model::UsageReport {
            entries: vec![week],
            ..Default::default()
        };
        let mut meter = crate::engine::Meter::default();
        meter.report = Some(report);
        meter.updated_at = Some(now - 120.0);
        meter.error = Some("Could not reach Codex. Check your connection.".into());

        let reading = Reading::from_meter(Provider::Codex, &meter, now);
        assert_eq!(reading.windows[0].0.window.used, Some(0.0));
        assert_eq!(reading.windows[0].0.window.resets_at, None);
        assert!(!reading.uncertain(now));
        assert!(reading.headline_assumed_reset().is_some());

        let mut state = crate::engine::test_state();
        state.settings.enabled = Some(vec![Provider::Codex]);
        state.meters.insert(Provider::Codex, meter);

        let c = card(&state, &reading, &[], &[], now);
        assert_eq!(c["uncertain"], false);
        assert_eq!(c["stale_note"], Value::Null, "No stale_note or Reset unconfirmed warning when locally reset");
        assert_eq!(c["headline"]["used_text"], "0%");
        assert_eq!(c["headline"]["left_text"], "100%");
        assert!(c["headline"]["reset_text"].as_str().unwrap().starts_with("Reset "));
        assert!(c["headline"]["reset_text"].as_str().unwrap().ends_with("not read since"));
        assert_eq!(c["headline"]["reset_date"], Value::Null);

        let d = dock_item(&reading, now);
        // Not current: nothing has been read since the reset, so the dock face is gray and marked,
        // as on the Mac (StripState). It used to draw a live, full ring.
        assert_eq!(d["faded"], true);
        assert_eq!(d["current"], false);
        assert_eq!(d["meter"], "stale");
        assert!(d["assumed_reset"].as_str().unwrap().ends_with("not read since"));
        let (text, ring) = tray_summary_at(&[reading], now);
        assert_eq!(text, "AI Meter\nCodex reset · not read since", "the tray never claims a live 100%");
        assert_eq!(ring, TrayMeter { used: Some(0), stop: false, blocked: false, current: false });
        assert!(d["tip"]["lines"].as_array().unwrap().iter().any(|line| line.as_str().unwrap().ends_with("not read since")));
        assert!(!d["tip"]["lines"].as_array().unwrap().iter().any(|line| line.as_str().unwrap() == "Reset unconfirmed"));
    }

    #[test]
    fn an_assumed_reset_says_nothing_about_the_other_limits() {
        let read = |error: Option<&str>, updated_at: f64, session: f64| {
            let mut meter = crate::engine::Meter::default();
            meter.report = Some(crate::model::UsageReport { entries: vec![
                window("codex/session", Some(session), Some(300), Some(1_800.0)),
                window("codex/week", Some(95.0), Some(10_080), Some(-60.0))], ..Default::default() });
            meter.updated_at = Some(updated_at);
            meter.error = error.map(str::to_string);
            Reading::from_meter(Provider::Codex, &meter, NOW)
        };
        // Failing for three hours: the five-hour value is last known, not made current by the week's reset.
        let old = read(Some("Could not reach Codex."), NOW - 10_800.0, 30.0);
        let dock = dock_item(&old, NOW);
        assert_eq!((dock["meter"].as_str(), dock["sub"]["meter"].as_str()), (Some("stale"), Some("stale")));
        assert!(dock["tip"]["lines"].as_array().unwrap().iter().any(|l| l.as_str().unwrap().starts_with("5 hours: 30% used") && l.as_str().unwrap().ends_with("last known")), "{dock}");
        let row = |reading: &Reading, index: usize| { let (entry, label) = &reading.windows[index]; window_view(entry, label, reading, NOW) };
        assert_eq!((row(&old, 0)["last_known"].clone(), row(&old, 0)["meter"].clone()), (json!(true), json!("stale")));
        assert_eq!((row(&old, 1)["last_known"].clone(), row(&old, 1)["meter"].clone()), (json!(false), json!("stale")));
        // Read two minutes ago, before the week reset: only the week waits for confirmation.
        let recent = read(None, NOW - 120.0, 100.0);
        assert_eq!(dock_item(&recent, NOW)["sub"]["meter"], "exhausted", "the five hours is still a current reading");
        assert_eq!(row(&recent, 0)["last_known"], false);
        let limits = super::limits(&recent, NOW);
        assert!(limits.at_limit());
        assert_eq!(limits.back_at, None, "no promise while the week is unconfirmed");
        // A relayed assumed reset, and a current login beside it, keep their own wording and ring.
        let mut relayed = read(None, NOW - 120.0, 10.0);
        relayed.via = Some("Mac".into());
        let (text, ring) = tray_summary_at(&[relayed, claude(10.0, 50.0)], NOW);
        assert!(text.starts_with("AI Meter\nCodex reset · not read since via Mac\nClaude 50% left"), "{text}");
        assert_eq!(ring, TrayMeter { used: Some(50), stop: false, blocked: false, current: true });
    }

    #[test]
    fn a_reading_taken_after_its_reset_time_is_last_known_in_the_tray_and_dock() {
        let mut meter = crate::engine::Meter::default();
        meter.report = Some(crate::model::UsageReport { entries: vec![window("codex/week", Some(95.0), Some(10_080), Some(-60.0))], ..Default::default() });
        meter.updated_at = Some(NOW - 1.0);
        let reading = Reading::from_meter(Provider::Codex, &meter, NOW);
        assert_eq!(tray_summary_at(&[reading.clone()], NOW).0, "AI Meter\nCodex 5% last known");
        let dock = dock_item(&reading, NOW);
        assert_eq!((dock["used"].as_f64(), dock["faded"].as_bool(), dock["assumed_reset"].is_null()), (Some(95.0), Some(true), true));
    }

    #[test]
    fn a_stale_pick_says_so_in_the_view() {
        let now = now_secs();
        let mut state = crate::engine::test_state();
        state.settings.enabled = Some(vec![Provider::Codex]);
        state.capabilities = Some(std::sync::Arc::new(serde_json::from_str(crate::routing::BUNDLED).unwrap()));
        let mut meter = crate::engine::Meter::default();
        meter.report = Some(crate::model::UsageReport { account: Some("one@example.com".into()), entries: vec![Entry {
            window: Window::new(Some(8.0), Some(10_080), Some(now + 86_400.0), None), ..window("codex/week", None, None, None) }], ..Default::default() });
        meter.updated_at = Some(now - 5.0 * 86_400.0);
        meter.error = Some("Sign in again.".into());
        state.meters.insert(Provider::Codex, meter);
        let pick = view(&state, &Value::Null)["overview"]["picks"][0].clone();
        assert_eq!((pick["left_text"].as_str(), pick["stale"].as_bool()), (Some("92%"), Some(true)), "{pick}");
    }

    #[test]
    fn codex_tooltip_leads_with_quota_and_uncalibrated_dock_stays_compact() {
        let mut codex = reading(Provider::Codex, vec![
            (window("codex/week", Some(25.0), Some(10_080), Some(86_400.0)), "Week"),
        ], "codex/week");
        codex.codex_credits = None;
        let tip = dock_item(&codex, NOW)["tip"]["lines"].clone();
        let lines: Vec<String> = serde_json::from_value(tip).unwrap();
        assert_eq!(lines[0], "25% used · 75% left");
        assert!(lines.iter().all(|line| !line.contains("Codex credits: Unavailable")));

        codex.codex_credits = Some(crate::model::CodexCredits {
            has_credits: true, unlimited: false, balance: Some("42.0".into()), stale: false,
        });
        let lines_with_credits: Vec<String> = serde_json::from_value(dock_item(&codex, NOW)["tip"]["lines"].clone()).unwrap();
        assert_eq!(lines_with_credits[0], "25% used · 75% left");
        assert!(lines_with_credits.iter().any(|line| line == "Codex credits: 42 credits"));

        let mut state = crate::engine::test_state();
        state.settings.enabled = Some(vec![Provider::Antigravity]);
        state.settings.antigravity_combined = true;
        let mut report = crate::antigravity::report(br#"{"userStatus":{"email":"fixture@example.test",
            "models":[{"label":"Fixture model","quotaInfo":{"remainingFraction":0.6}}]}}"#).unwrap();
        report.observed_at = Some(now_secs());
        let mut meter = crate::engine::Meter::default();
        meter.report = Some(report);
        meter.updated_at = Some(now_secs());
        state.meters.insert(Provider::Antigravity, meter);
        let v = view(&state, &Value::Null);
        assert_eq!(v["dock"][0]["left_text"], "\u{2014}");
        assert_eq!(v["dock"][0]["meter"], "unknown");
        assert_eq!(v["cards"][0]["headline"]["left_text"], "Not calibrated");
    }
}

#[cfg(test)]
mod reset_provenance_tests {
    use super::*;

    #[test]
    fn all_plans_excludes_desktop_and_announced_values_from_new_history_points() {
        let mut state = crate::engine::test_state();
        let report = crate::model::UsageReport { account: Some("sample@example.com".into()),
            observed_at: Some(1_000.0), quota_source: Some("claude_desktop".into()),
            entries: vec![Entry { id: "claude/weekly_all".into(), bucket_id: "claude".into(), bucket_name: "Claude".into(),
                window: crate::model::Window::new(Some(70.0), Some(10_080), Some(20_000.0), None) }], ..Default::default() };
        std::sync::Arc::make_mut(&mut state.claude_accounts).record(&report, 1_100.0, None);
        let rows = all_plan_rows(&state, &[], 1_100.0);
        assert_eq!(rows[0]["healthy"], false, "Desktop samples are not new API history points");
        assert_eq!(rows[0]["observed"], 1_000.0);
        std::sync::Arc::make_mut(&mut state.claude_accounts).accounts[0].quota_source = None;
        std::sync::Arc::make_mut(&mut state.claude_accounts).accounts[0].announced_reset_at = Some(1_050.0);
        let rows = all_plan_rows(&state, &[], 1_100.0);
        assert_eq!(rows[0]["healthy"], false, "the announced reset invalidates current capacity");
        assert_eq!(rows[0]["windows"][0]["used"], 70.0, "observed percentage remains evidence");
        assert_eq!(rows[0]["windows"][0]["reset"], 20_000.0, "the reported deadline remains evidence");
        let view = account_view(&state.claude_accounts.accounts[0], Provider::Claude, 1_100.0, false);
        assert!(view["windows"][0]["used"].is_null());
        assert_eq!(view["windows"][0]["left_text"], "Unknown");
        assert_eq!(view["at_limit"], false);
    }
}
