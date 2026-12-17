//! Display-only historical quota equivalents from one weekly reference and one device.

use crate::activity::Ledger;
use crate::burn::Sample;
use crate::util::{iso, parse_timestamp, utc_hour_key, DayKeyer};
use serde::Serialize;
use serde_json::Value;
use std::collections::BTreeMap;

const HOUR: f64 = 3_600.0;
const WEEK: f64 = 168.0 * HOUR;
const MAX_AGE: f64 = 400.0 * 24.0 * HOUR;

#[derive(Clone, Copy, Debug, PartialEq, Serialize)]
struct Points {
    points: f64,
    low: f64,
    high: f64,
}

impl Points {
    fn equivalent(self, tokens: i64) -> Self {
        let n = tokens as f64;
        Self {
            points: self.points * n,
            low: self.low * n,
            high: self.high * n,
        }
    }
}

#[derive(Debug, PartialEq, Serialize)]
struct Day {
    date: String,
    label: String,
    tokens: i64,
    daily: Points,
    rolling: Option<Points>,
}

#[derive(Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
struct Calibration {
    intervals: usize,
    quota_points: f64,
    from: String,
    through: String,
    rate: Points,
}

#[derive(Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Estimate {
    time_zone: String,
    calibration: Calibration,
    days: Vec<Day>,
}

/// The caller verifies account, plan, scope and provenance and supplies a single
/// device's compatible token ledger and its own hourly coverage proof.
pub(crate) fn estimate(
    samples: &[Sample],
    ledger: &Ledger,
    coverage: &Value,
    now: f64,
) -> Option<Estimate> {
    let context = DayKeyer::default().context()?;
    estimate_in_zone(samples, ledger, coverage, now, &context.time_zone)
}

fn estimate_in_zone(
    samples: &[Sample],
    ledger: &Ledger,
    coverage: &Value,
    now: f64,
    time_zone: &str,
) -> Option<Estimate> {
    if !now.is_finite()
        || ledger.hours.is_empty()
        || ledger.day_buckets.is_empty()
        || ledger.accounting_detail_unavailable == Some(true)
    {
        return None;
    }
    let known = hourly_coverage(coverage, now)?;
    let intervals = calibration_intervals(samples, &ledger.hours, &known, now);
    let quota_points = intervals.iter().map(|i| i.change).sum();
    if intervals.len() < 3 || quota_points < 10.0 {
        return None;
    }
    let mut ratios: Vec<_> = intervals.iter().map(|i| i.change / i.tokens).collect();
    ratios.sort_unstable_by(f64::total_cmp);
    let rate = Points {
        points: quantile(0.5, &ratios),
        low: quantile(0.25, &ratios),
        high: quantile(0.75, &ratios),
    };
    let days = estimate_days(ledger, time_zone, now, rate);
    if days.is_empty() {
        return None;
    }
    Some(Estimate {
        time_zone: time_zone.into(),
        calibration: Calibration {
            intervals: intervals.len(),
            quota_points,
            from: iso(intervals.first()?.start),
            through: iso(intervals.last()?.end),
            rate,
        },
        days,
    })
}

fn quantile(p: f64, sorted: &[f64]) -> f64 {
    let index = p * (sorted.len() - 1) as f64;
    let lower = index.floor() as usize;
    let upper = index.ceil() as usize;
    sorted[lower] + (sorted[upper] - sorted[lower]) * (index - lower as f64)
}

#[derive(Clone, Copy)]
struct CoverageInterval {
    since: f64,
    through: f64,
}

impl CoverageInterval {
    fn from_wire(value: &Value) -> Option<Self> {
        let since = parse_timestamp(value.get("since")?)?;
        let through = parse_timestamp(value.get("through")?)?;
        (since.is_finite() && through.is_finite() && since <= through)
            .then_some(Self { since, through })
    }
}

fn hourly_coverage(coverage: &Value, now: f64) -> Option<Vec<CoverageInterval>> {
    // Explicit runs are authoritative, even when another time or resolution is
    // partial. An empty or malformed array cannot fall back to legacy bounds.
    let mut intervals = if let Some(explicit) = coverage.get("hourly_intervals") {
        explicit
            .as_array()?
            .iter()
            .map(CoverageInterval::from_wire)
            .collect::<Option<Vec<_>>>()?
    } else if coverage.get("status").and_then(Value::as_str) == Some("complete") {
        vec![CoverageInterval::from_wire(coverage.get("hourly")?)?]
    } else {
        return None;
    };
    intervals.sort_unstable_by(|a, b| a.since.total_cmp(&b.since));
    let mut merged: Vec<CoverageInterval> = Vec::new();
    for next in intervals {
        if let Some(last) = merged.last_mut().filter(|last| next.since <= last.through) {
            last.through = last.through.max(next.through);
        } else {
            merged.push(next);
        }
    }
    merged.retain(|interval| interval.through <= now);
    (!merged.is_empty()).then_some(merged)
}

struct Interval {
    start: f64,
    end: f64,
    change: f64,
    tokens: f64,
}

fn calibration_intervals(
    samples: &[Sample],
    hours: &BTreeMap<String, i64>,
    known: &[CoverageInterval],
    now: f64,
) -> Vec<Interval> {
    if samples.iter().any(|sample| !sample.time.is_finite()) {
        return Vec::new();
    }
    let mut ordered: Vec<_> = samples.iter().collect();
    ordered.sort_unstable_by(|a, b| a.time.total_cmp(&b.time));
    let mut result = Vec::new();
    let mut run: Vec<&Sample> = Vec::new();
    let mut coverage = known.iter().peekable();
    let mut pending = ordered.into_iter().peekable();
    while let Some(sample) = pending.next() {
        let mut conflict = false;
        while pending.peek().is_some_and(|same| same.time == sample.time) {
            conflict |= pending.next().is_some_and(|same| same != sample);
        }
        while coverage
            .peek()
            .is_some_and(|interval| interval.through < sample.time)
        {
            coverage.next();
        }
        let bound = coverage.peek().copied();
        let usable =
            !conflict && valid_sample(sample, now) && bound.is_some_and(|i| i.since <= sample.time);
        if let (Some(first), Some(last)) = (run.first(), run.last()) {
            if !usable
                || !bound.is_some_and(|i| i.since <= first.time)
                || !continues(first, last, sample)
            {
                fit(&run, hours, &mut result);
                run.clear();
            }
        }
        if bound.is_none() {
            break;
        }
        if usable {
            run.push(sample);
        }
    }
    fit(&run, hours, &mut result);
    result
}

fn valid_sample(sample: &Sample, now: f64) -> bool {
    sample.time <= now
        && now - sample.time < MAX_AGE
        && (0.0..100.0).contains(&sample.used)
        && sample.resets_at.is_some_and(|reset| {
            reset.is_finite() && sample.time <= reset && sample.time >= reset - WEEK - 1.0
        })
}

fn continues(first: &Sample, last: &Sample, next: &Sample) -> bool {
    let (Some(anchor), Some(previous), Some(reset)) =
        (first.resets_at, last.resets_at, next.resets_at)
    else {
        return false;
    };
    next.used >= last.used
        && (anchor - reset).abs() <= 1.0
        && (previous - reset).abs() <= 1.0
        && next.time <= anchor.min(previous).min(reset)
}

/// Find disjoint intervals in chronological order; a boundary reading may be
/// the end of one interval and the start of the next without sharing activity.
fn fit(run: &[&Sample], hours: &BTreeMap<String, i64>, result: &mut Vec<Interval>) {
    let (mut first, mut last) = (0, 1);
    while first + 1 < run.len() {
        last = last.max(first + 1);
        let start = run[first];
        while last < run.len()
            && (run[last].time - start.time < 2.0 * HOUR || run[last].used - start.used < 2.0)
        {
            last += 1;
        }
        let Some(end) = run.get(last) else { break };
        if end.time - start.time <= 12.0 * HOUR {
            if let Some(tokens) = hourly_tokens(hours, start.time, end.time).filter(|n| *n > 0.0) {
                result.push(Interval {
                    start: start.time,
                    end: end.time,
                    change: end.used - start.used,
                    tokens,
                });
                first = last;
                continue;
            }
        }
        first += 1;
    }
}

/// Assume a uniform rate within each edge hour. Missing hours inside a proven
/// coverage run represent no recorded tokens, not missing coverage.
fn hourly_tokens(hours: &BTreeMap<String, i64>, start: f64, end: f64) -> Option<f64> {
    let mut hour = (start / HOUR).floor() * HOUR;
    let mut tokens = 0.0;
    while hour < end {
        let key = utc_hour_key(hour);
        let next = hour + HOUR;
        if key.is_empty() || next <= hour {
            return None;
        }
        let count = hours.get(&key).copied().unwrap_or(0);
        if count < 0 {
            return None;
        }
        tokens += count as f64 * (end.min(next) - start.max(hour)) / HOUR;
        hour = next;
    }
    Some(tokens)
}

struct DatedTokens<'a> {
    start: f64,
    end: f64,
    label: &'a str,
    tokens: i64,
}

fn estimate_days(ledger: &Ledger, time_zone: &str, now: f64, rate: Points) -> Vec<Day> {
    if !ledger.valid_day_evidence() {
        return Vec::new();
    }
    let mut dated = BTreeMap::new();
    for bucket in ledger
        .day_buckets
        .values()
        .filter(|b| b.context.time_zone == time_zone && b.end <= now)
    {
        // The validated day evidence bounds total tokens across all owned buckets.
        let day = dated.entry(bucket.start as i64).or_insert(DatedTokens {
            start: bucket.start,
            end: bucket.end,
            label: &bucket.label,
            tokens: 0,
        });
        day.tokens += bucket
            .models
            .values()
            .map(|counts| counts.total())
            .sum::<i64>();
    }
    let ordered: Vec<_> = dated.into_values().collect();
    ordered
        .iter()
        .enumerate()
        .map(|(i, day)| {
            // Actual civil bounds, rather than 24-hour offsets, also handle DST.
            let rolling = i.checked_sub(6).and_then(|first| {
                let week = &ordered[first..=i];
                week.windows(2)
                    .all(|pair| pair[0].end == pair[1].start)
                    .then(|| rate.equivalent(week.iter().map(|d| d.tokens).sum()))
            });
            Day {
                date: iso(day.start),
                label: day.label.into(),
                tokens: day.tokens,
                daily: rate.equivalent(day.tokens),
                rolling,
            }
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::activity::Counts;
    use crate::util::parse_timestamp_str;
    use serde_json::json;

    const ZONE: &str = "America/New_York";
    const START: &str = "2026-11-07T12:00:00Z";

    fn time(iso: &str) -> f64 {
        parse_timestamp_str(iso).unwrap()
    }

    fn reading(hour: f64, used: f64) -> Sample {
        Sample {
            time: time(START) + hour * HOUR,
            used,
            reported_used: None,
            resets_at: Some(time(START) + 48.0 * HOUR),
            account: None,
            available_resets: None,
            plan: None,
            duration_min: Some(10_080),
        }
    }

    fn observations() -> Vec<Sample> {
        vec![
            reading(0.0, 10.0),
            reading(2.0, 12.0),
            reading(4.0, 15.0),
            reading(6.0, 20.0),
        ]
    }

    fn bounds(since: f64, through: f64) -> Value {
        json!({"since": iso(time(START) + since * HOUR), "through": iso(time(START) + through * HOUR)})
    }

    fn covered() -> Value {
        json!({"status": "complete", "hourly": bounds(0.0, 6.0)})
    }

    fn calculate(samples: &[Sample], ledger: &Ledger, coverage: &Value) -> Option<Estimate> {
        estimate_in_zone(
            samples,
            ledger,
            coverage,
            time("2026-11-08T12:00:00Z"),
            ZONE,
        )
    }

    fn add_day(ledger: &mut Ledger, date: &str, zone: &str, tokens: i64, reconstruction: bool) {
        let mut keyer = DayKeyer::with_zone(Some(jiff::tz::TimeZone::get(zone).unwrap()));
        let mut bucket = keyer.bucket(time(date)).unwrap();
        bucket.context.reconstruction = reconstruction;
        let counts = Counts {
            input: tokens,
            ..Counts::default()
        };
        ledger.add(&bucket.label, "fixture", &counts);
        ledger.add_owned(bucket, "fixture", &counts, None);
    }

    fn activity() -> Ledger {
        let mut ledger = Ledger::default();
        for hour in 0..6 {
            ledger
                .hours
                .insert(utc_hour_key(reading(hour as f64, 0.0).time), 100);
        }
        let oct_27 = time("2026-10-27T16:00:00Z");
        for offset in 0..7 {
            add_day(
                &mut ledger,
                &iso(oct_27 + offset as f64 * 24.0 * HOUR),
                ZONE,
                if offset == 2 { 0 } else { 10_000 },
                offset < 5,
            );
        }
        ledger.add(
            "2026-10-27",
            "raw",
            &Counts {
                input: 30_000,
                ..Counts::default()
            },
        );
        ledger.add(
            "2026-11-03",
            "raw",
            &Counts {
                input: 30_000,
                ..Counts::default()
            },
        );
        add_day(&mut ledger, "2026-11-04T16:00:00Z", ZONE, 1, false);
        add_day(
            &mut ledger,
            "2026-11-05T16:00:00Z",
            "Europe/London",
            1,
            false,
        );
        add_day(&mut ledger, "2026-11-08T11:00:00Z", ZONE, 1, false);
        add_day(&mut ledger, "2026-11-09T16:00:00Z", ZONE, 1, false);
        let overlap = ledger
            .day_buckets
            .values()
            .find(|day| day.label == "2026-11-04")
            .unwrap()
            .clone();
        ledger.overlapping_day_buckets.insert(overlap.id(), overlap);
        ledger
    }

    fn near(value: f64, expected: f64) {
        assert!(
            (value - expected).abs() < 1e-9,
            "Expected {expected}, got {value}"
        );
    }

    #[test]
    fn fits_rates_and_projects_owned_days_across_dst_without_filling_missing_days() {
        let result = calculate(&observations(), &activity(), &covered()).unwrap();
        let fit = &result.calibration;
        assert_eq!((fit.intervals, fit.quota_points), (3, 10.0));
        assert_eq!(fit.from, START);
        assert_eq!(fit.through, "2026-11-07T18:00:00Z");
        near(fit.rate.points, 0.015);
        near(fit.rate.low, 0.0125);
        near(fit.rate.high, 0.020);
        let days = &result.days;
        assert_eq!(
            days.iter().map(|d| d.label.as_str()).collect::<Vec<_>>(),
            [
                "2026-10-27",
                "2026-10-28",
                "2026-10-29",
                "2026-10-30",
                "2026-10-31",
                "2026-11-01",
                "2026-11-02",
                "2026-11-04",
            ]
        );
        assert_eq!(days[0].tokens, 10_000);
        assert_eq!(days[2].tokens, 0);
        near(days[2].daily.points, 0.0);
        near(days[0].daily.points, 150.0);
        assert_eq!(days[5].date, "2026-11-01T04:00:00Z");
        assert_eq!(days[6].date, "2026-11-02T05:00:00Z");
        assert!(days[..6].iter().all(|d| d.rolling.is_none()));
        let rolling = days[6].rolling.unwrap();
        near(rolling.points, 900.0);
        near(rolling.low, 750.0);
        near(rolling.high, 1200.0);
        assert!(days[7].rolling.is_none());

        let wire = serde_json::to_value(result).unwrap();
        assert_eq!(wire["timeZone"], ZONE);
        assert_eq!(wire["calibration"]["quotaPoints"], 10.0);
        assert!(wire["days"][0]["rolling"].is_null());
    }

    #[test]
    fn explicit_coverage_overrides_legacy_bounds_and_never_bridges_holes() {
        let samples = observations();
        let ledger = activity();
        let hourly = bounds(0.0, 6.0);
        let partial =
            json!({"status":"partial","hourly_intervals":[bounds(2.0,6.0), bounds(0.0,2.0)]});
        assert_eq!(
            calculate(&samples, &ledger, &partial),
            calculate(&samples, &ledger, &covered())
        );
        for unavailable in [
            json!({"status":"complete","hourly":hourly,"hourly_intervals":[bounds(0.0,3.0), bounds(3.25,6.0)]}),
            json!({"status":"complete","hourly":hourly,"hourly_intervals":[]}),
            json!({"status":"complete","hourly":hourly,"hourly_intervals":[hourly, null]}),
            json!({"status":"complete","hourly":hourly,"hourly_intervals":null}),
            json!({"status":"partial","hourly":hourly}),
            json!({"status":"complete","daily":hourly}),
            json!({"status":"complete","hourly":bounds(0.0,25.0)}),
        ] {
            assert!(
                calculate(&samples, &ledger, &unavailable).is_none(),
                "{unavailable}"
            );
        }

        // All three fit intervals can be trusted even when they occur in
        // different complete runs separated by an offline gap.
        let samples = [
            reading(0.0, 10.0),
            reading(2.0, 12.0),
            reading(3.0, 19.0),
            reading(5.0, 22.0),
            reading(6.0, 40.0),
            reading(8.0, 45.0),
        ];
        let proof = json!({"status":"partial","hourly_intervals":[bounds(0.0,2.0), bounds(3.0,5.0), bounds(6.0,8.0)]});
        let mut ledger = ledger;
        ledger
            .hours
            .insert(utc_hour_key(reading(6.0, 0.0).time), 100);
        let fit = calculate(&samples, &ledger, &proof).unwrap().calibration;
        assert_eq!((fit.intervals, fit.quota_points), (3, 10.0));
    }

    #[test]
    fn fits_only_disjoint_monotone_intervals_with_stable_resets() {
        let ledger = activity();
        let coverage = covered();
        let samples = observations();
        let expected = calculate(&samples, &ledger, &coverage).unwrap();
        let mut reversed = samples.iter().rev().cloned().collect::<Vec<_>>();
        reversed.push(samples[1].clone());
        assert_eq!(calculate(&reversed, &ledger, &coverage), Some(expected));

        let drift = Sample {
            resets_at: reading(1.0, 0.0).resets_at.map(|r| r + 10.0),
            ..reading(1.0, 11.0)
        };
        let no_reset = Sample {
            resets_at: None,
            ..reading(1.0, 11.0)
        };
        for unusable in [
            drift,
            no_reset,
            reading(1.0, 9.0),
            reading(1.0, 100.0),
            reading(1.0, f64::NAN),
            reading(2.0, 30.0),
        ] {
            let with_invalid = samples
                .iter()
                .cloned()
                .chain([unusable])
                .collect::<Vec<_>>();
            assert!(calculate(&with_invalid, &ledger, &coverage).is_none());
        }
        let tiny = [
            reading(0.0, 10.0),
            reading(2.0, 12.0),
            reading(4.0, 14.0),
            reading(6.0, 16.0),
        ];
        assert!(calculate(&tiny, &ledger, &coverage).is_none());
        let overlapping = [
            reading(0.0, 10.0),
            reading(1.0, 15.0),
            reading(2.0, 20.0),
            reading(3.0, 25.0),
        ];
        assert!(calculate(&overlapping, &ledger, &coverage).is_none());
    }

    #[test]
    fn weights_fractional_edge_hours_and_rejects_unavailable_accounting() {
        let mut ledger = activity();
        let samples = [
            reading(0.5, 10.0),
            reading(2.5, 12.0),
            reading(4.5, 15.0),
            reading(6.5, 20.0),
        ];
        let coverage = json!({"status": "complete", "hourly": bounds(0.0, 7.0)});
        ledger
            .hours
            .insert(utc_hour_key(reading(0.0, 0.0).time), 300);
        ledger
            .hours
            .insert(utc_hour_key(reading(6.0, 0.0).time), 300);
        let fit = calculate(&samples, &ledger, &coverage).unwrap().calibration;
        near(fit.rate.points, 3.0 / 200.0);
        near(fit.rate.high, (3.0 / 200.0 + 5.0 / 300.0) / 2.0);
        ledger.accounting_detail_unavailable = Some(true);
        assert!(calculate(&samples, &ledger, &coverage).is_none());
        ledger.accounting_detail_unavailable = None;
        ledger
            .hours
            .insert(utc_hour_key(reading(0.0, 0.0).time), -1);
        assert!(calculate(&samples, &ledger, &coverage).is_none());
        ledger.hours.clear();
        assert!(calculate(&samples, &ledger, &coverage).is_none());
    }
}
