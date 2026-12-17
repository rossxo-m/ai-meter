//! Budget and runway estimates for a quota window (ComputeBudget.swift, Runway in PromoFeed.swift).
//! Percentages are points of the whole window quota, not tokens.

use crate::model::Window;
use serde::Serialize;

#[derive(Clone, Debug, PartialEq)]
pub struct Budget {
    pub remaining_percent: f64,
    pub remaining_seconds: f64,
    pub elapsed_fraction: Option<f64>,
    pub average_per_day: Option<f64>,
    /// Epoch seconds when the quota runs out at the average pace so far.
    pub projected_exhaustion: Option<f64>,
    pub projected_remaining_at_reset: Option<f64>,
    pub pacing_difference: Option<f64>,
}

impl Budget {
    pub fn new(window: &Window, now: f64) -> Option<Budget> {
        let used = window.used?;
        let reset = window.resets_at?;
        let seconds_left = reset - now;
        if !seconds_left.is_finite() || seconds_left <= 0.0 {
            return None;
        }
        let remaining_percent = 100.0 - used;
        let duration = window.duration_min.map(|m| m as f64 * 60.0).filter(|d| *d > 0.0 && seconds_left <= *d);
        let Some(duration) = duration else {
            return Some(Budget {
                remaining_percent,
                remaining_seconds: seconds_left,
                elapsed_fraction: None,
                average_per_day: None,
                projected_exhaustion: (used >= 100.0).then_some(now),
                projected_remaining_at_reset: None,
                pacing_difference: None,
            });
        };
        let elapsed = duration - seconds_left;
        let elapsed_fraction = Some(elapsed / duration);
        let pacing_difference = Some(used - elapsed / duration * 100.0);
        // Wait one hour, or 20% of a short window, before projecting: an initial burst divided by a
        // few minutes would mislead.
        if elapsed < (3_600f64).min(duration * 0.2) {
            return Some(Budget {
                remaining_percent,
                remaining_seconds: seconds_left,
                elapsed_fraction,
                average_per_day: None,
                projected_exhaustion: (used >= 100.0).then_some(now),
                projected_remaining_at_reset: None,
                pacing_difference,
            });
        }
        let rate = used / elapsed;
        Some(Budget {
            remaining_percent,
            remaining_seconds: seconds_left,
            elapsed_fraction,
            average_per_day: Some(rate * 86_400.0),
            projected_exhaustion: (rate > 0.0).then(|| now + remaining_percent / rate),
            projected_remaining_at_reset: Some((remaining_percent - rate * seconds_left).clamp(0.0, 100.0)),
            pacing_difference,
        })
    }

    pub fn budget_per_day(&self) -> f64 {
        self.remaining_percent / (self.remaining_seconds / 86_400.0)
    }

    pub fn budget_per_hour(&self) -> f64 {
        self.remaining_percent / (self.remaining_seconds / 3_600.0)
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum RunwayState {
    Ok,
    Tight,
    Exhausted,
}

impl RunwayState {
    pub fn id(self) -> &'static str {
        match self {
            RunwayState::Ok => "ok",
            RunwayState::Tight => "tight",
            RunwayState::Exhausted => "exhausted",
        }
    }
}

/// How long the headline window lasts at the current pace, compared with its reset.
#[derive(Clone, Debug, PartialEq)]
pub struct Runway {
    pub remaining_percent: f64,
    pub hours_to_reset: f64,
    pub hours_to_empty: Option<f64>,
    pub pace_ratio: Option<f64>,
    pub state: RunwayState,
}

impl Runway {
    pub fn new(window: &Window, now: f64) -> Option<Runway> {
        let budget = Budget::new(window, now)?;
        let hours_to_reset = budget.remaining_seconds / 3_600.0;
        let hours_to_empty = budget.projected_exhaustion.map(|e| ((e - now) / 3_600.0).max(0.0));
        let pace_ratio = budget.elapsed_fraction.filter(|f| *f > 0.02).map(|f| (100.0 - budget.remaining_percent) / (f * 100.0));
        let state = if budget.remaining_percent <= 0.0 {
            RunwayState::Exhausted
        } else if hours_to_empty.map(|e| e < hours_to_reset).unwrap_or(false) {
            RunwayState::Tight
        } else {
            RunwayState::Ok
        };
        Some(Runway { remaining_percent: budget.remaining_percent, hours_to_reset, hours_to_empty, pace_ratio, state })
    }

    pub fn summary(&self) -> String {
        match self.state {
            RunwayState::Exhausted => format!("Used up · resets in {}", hours(self.hours_to_reset)),
            RunwayState::Tight => format!("Empties in {} · resets in {}", hours(self.hours_to_empty.unwrap_or(0.0)), hours(self.hours_to_reset)),
            RunwayState::Ok if self.hours_to_empty.is_none() => format!("Resets in {}", hours(self.hours_to_reset)),
            RunwayState::Ok => "Lasts to reset at this pace".into(),
        }
    }

    pub fn short_summary(&self) -> String {
        match self.state {
            RunwayState::Exhausted => "Used up".into(),
            RunwayState::Tight => format!("Empties in {}", hours(self.hours_to_empty.unwrap_or(0.0))),
            RunwayState::Ok if self.hours_to_empty.is_none() => "Too early to pace".into(),
            RunwayState::Ok => "Lasts to reset".into(),
        }
    }
}

/// The five-hour window against an even burn to its reset (SessionPace in ComputeBudget.swift):
/// points of the window used beyond (or short of) a uniform spread so far. Ahead means the average
/// rate so far empties the window before it resets. Descriptive arithmetic, never an alert signal.
#[derive(Clone, Debug, PartialEq)]
pub struct SessionPace {
    /// Points used beyond an even burn so far; negative is under pace.
    pub difference: f64,
    pub hours_to_reset: f64,
}

impl SessionPace {
    pub const MINUTES: i64 = 300;
    /// Within this many points of an even burn the window reads as on pace.
    pub const EVEN_BAND: f64 = 3.0;
    /// A burst in the first minutes of a window would read as far ahead, so pace waits this long.
    pub const MINIMUM_ELAPSED_MINUTES: f64 = 20.0;
    pub const HELP: &'static str = "5-hour pace compares use so far with an even burn to the 5-hour reset. Ahead means the average rate so far would use the window up before it resets; under means it would last.";

    pub fn new(window: &Window, now: f64) -> Option<SessionPace> {
        if window.duration_min != Some(Self::MINUTES) {
            return None;
        }
        let budget = Budget::new(window, now)?;
        // The first 20 minutes of a window say nothing about its pace; a used-up one is at limit instead.
        if budget.remaining_percent < 0.5 {
            return None;
        }
        budget.elapsed_fraction.filter(|f| f * Self::MINUTES as f64 >= Self::MINIMUM_ELAPSED_MINUTES)?;
        Some(SessionPace { difference: budget.pacing_difference?, hours_to_reset: budget.remaining_seconds / 3_600.0 })
    }

    /// "ahead", "even" or "under".
    pub fn tone(&self) -> &'static str {
        if self.difference.abs() < Self::EVEN_BAND {
            "even"
        } else if self.difference > 0.0 {
            "ahead"
        } else {
            "under"
        }
    }

    /// "12 pts ahead", "On pace", "8 pts under".
    pub fn text(&self) -> String {
        let points = self.difference.abs().round() as i64;
        match self.tone() {
            "even" => "On pace".into(),
            "ahead" => format!("{points} pts ahead"),
            _ => format!("{points} pts under"),
        }
    }

    /// The dock's few characters: "+12", "±0", "−8".
    pub fn glance(&self) -> String {
        let points = self.difference.abs().round() as i64;
        match self.tone() {
            "even" => "±0".into(),
            "ahead" => format!("+{points}"),
            _ => format!("−{points}"),
        }
    }
}

/// "3 d", "5 h", "2 h 30 min", "45 min".
pub fn hours(value: f64) -> String {
    if value >= 48.0 {
        return format!("{} d", (value / 24.0) as i64);
    }
    if value >= 1.0 {
        let fraction = value % 1.0;
        let mut text = format!("{} h", value as i64);
        if value < 10.0 && fraction >= 0.25 {
            text += &format!(" {} min", (fraction * 60.0) as i64);
        }
        return text;
    }
    format!("{} min", ((value * 60.0) as i64).max(1))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn window(used: f64, duration_min: i64, resets_in: f64) -> Window {
        Window::new(Some(used), Some(duration_min), Some(1_000_000.0 + resets_in), None)
    }

    #[test]
    fn tight_when_pace_empties_before_reset() {
        // Week window, half elapsed, 80% used → empties before reset.
        let runway = Runway::new(&window(80.0, 10_080, 302_400.0), 1_000_000.0).unwrap();
        assert_eq!(runway.state, RunwayState::Tight);
        assert!((runway.pace_ratio.unwrap() - 1.6).abs() < 1e-9);
        assert!(runway.hours_to_empty.unwrap() < runway.hours_to_reset);
    }

    #[test]
    fn ok_and_exhausted() {
        assert_eq!(Runway::new(&window(20.0, 10_080, 302_400.0), 1_000_000.0).unwrap().state, RunwayState::Ok);
        assert_eq!(Runway::new(&window(100.0, 300, 3_600.0), 1_000_000.0).unwrap().state, RunwayState::Exhausted);
        assert!(Runway::new(&window(10.0, 300, -5.0), 1_000_000.0).is_none());
    }

    #[test]
    fn early_window_has_no_projection() {
        let budget = Budget::new(&window(30.0, 10_080, 604_000.0), 1_000_000.0).unwrap();
        assert!(budget.average_per_day.is_none());
        assert!(budget.projected_exhaustion.is_none());
        let runway = Runway::new(&window(30.0, 10_080, 604_000.0), 1_000_000.0).unwrap();
        assert_eq!(runway.short_summary(), "Too early to pace");
    }

    #[test]
    fn five_hour_pace() {
        // 3 of 5 hours elapsed (60% even), 2 hours to reset.
        let pace = |used: f64| SessionPace::new(&window(used, 300, 7_200.0), 1_000_000.0);
        let ahead = pace(72.0).unwrap();
        assert!((ahead.difference - 12.0).abs() < 1e-9);
        assert_eq!((ahead.tone(), ahead.text().as_str(), ahead.glance().as_str()), ("ahead", "12 pts ahead", "+12"));
        let under = pace(52.0).unwrap();
        assert_eq!((under.tone(), under.text().as_str(), under.glance().as_str()), ("under", "8 pts under", "−8"));
        assert_eq!(pace(61.0).unwrap().text(), "On pace");
        assert!((ahead.hours_to_reset - 2.0).abs() < 1e-9);
        assert!(SessionPace::new(&window(72.0, 10_080, 7_200.0), 1_000_000.0).is_none(), "only the 5-hour window");
        assert!(SessionPace::new(&window(5.0, 300, 17_940.0), 1_000_000.0).is_none(), "first minutes have no pace");
        // A burst 10 minutes in would read +13 ahead; pace waits for 20 minutes, then speaks.
        assert!(SessionPace::new(&window(16.0, 300, 17_400.0), 1_000_000.0).is_none(), "10 minutes in is too early");
        assert!(SessionPace::new(&window(16.0, 300, 16_860.0), 1_000_000.0).is_none(), "19 minutes in is too early");
        let at_twenty = SessionPace::new(&window(16.0, 300, 16_800.0), 1_000_000.0).expect("20 minutes in has a pace");
        assert_eq!(at_twenty.glance(), "+9");
        assert!(SessionPace::new(&window(40.0, 300, -60.0), 1_000_000.0).is_none(), "passed reset");
        assert!(SessionPace::new(&window(100.0, 300, 7_200.0), 1_000_000.0).is_none(), "used up is at limit, not ahead");
    }

    #[test]
    fn hour_labels() {
        assert_eq!(hours(72.0), "3 d");
        assert_eq!(hours(5.1), "5 h");
        assert_eq!(hours(2.5), "2 h 30 min");
        assert_eq!(hours(0.75), "45 min");
        assert_eq!(hours(0.001), "1 min");
    }
}
