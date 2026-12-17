//! Prospective, same-session included-plan metadata. Only covered numeric deltas survive a read.

use super::{
    age, count, hash, hash_like, local, text, window, Basis, Counter, Reading, Scope, MAX_COUNT,
    MAX_GAP,
};
use crate::model::{Provider, QuotaIdentity, UsageReport};
use crate::util::parse_timestamp;
use serde_json::{json, Value};
use std::collections::BTreeSet;
use uuid::Uuid;

const PLAN: &str = "cursor/plan";
const UNAVAILABLE: &str =
    "Included-plan token coverage could not be verified; learning needs a new baseline";
pub const MAX_BYTES: usize = 4 * 1024 * 1024;
const PAGE_SIZE: usize = 100;
const MAX_PAGES: usize = 10;

pub fn session_fingerprint(access_token: &[u8]) -> Option<String> {
    hash(&["cursor/session", std::str::from_utf8(access_token).ok()?])
}

#[derive(Clone)]
struct Baseline {
    key: String,
    reset: f64,
    cutoff: f64,
    total: u64,
    generation: Uuid,
}

#[derive(Clone, Default)]
pub struct CursorCollector {
    baseline: Option<Baseline>,
}

impl CursorCollector {
    pub fn invalidate(&mut self) {
        self.baseline = None;
    }

    /// The caller owns the credential. It must verify the same captured session after the
    /// second quota request and again at publication. Use a tentative clone until published.
    pub fn sample(
        &mut self,
        before: &UsageReport,
        session_fingerprint: &str,
        cutoff: f64,
        fetch_events: impl FnMut(&Value) -> Result<Vec<u8>, ()>,
        verify: impl FnOnce() -> Result<UsageReport, ()>,
    ) -> Reading {
        let cutoff = (cutoff * 1000.0).floor() / 1000.0;
        let mut reading = scoped(before);
        let Some(mut next) = baseline(before, session_fingerprint, cutoff) else {
            self.invalidate();
            return reading;
        };
        let previous = self.baseline.take().filter(|old| {
            old.key == next.key
                && old.reset == next.reset
                && cutoff > old.cutoff
                && age(old.cutoff, cutoff, MAX_GAP)
        });
        if let Some(old) = previous {
            let amount = tokens(old.cutoff, cutoff, fetch_events);
            // Confirm even on a metadata failure. The caller can propagate a sign-in failure.
            let after = verify();
            let complete = after.as_ref().is_ok_and(|after| {
                local(after)
                    && before.quota_identity == after.quota_identity
                    && before.plan == after.plan
                    && before.entries == after.entries
            });
            let Some(total) = amount
                .ok()
                .and_then(|n| old.total.checked_add(n))
                .filter(|n| *n <= MAX_COUNT)
                .filter(|_| complete)
            else {
                return reading;
            };
            next.generation = old.generation;
            next.total = total;
        }
        reading.unavailable.remove(PLAN);
        reading.counters.insert(
            PLAN.into(),
            Counter {
                total: next.total,
                observed_at: cutoff,
                generation: next.generation,
                basis: Basis::InputOutputTokens,
            },
        );
        self.baseline = Some(next);
        reading
    }
}

pub fn scoped(report: &UsageReport) -> Reading {
    let mut reading = Reading::default();
    for entry in &report.entries {
        if entry.id == PLAN {
            reading.scopes.insert(entry.id.clone(), Scope::All);
            reading.unavailable.insert(entry.id.clone(), UNAVAILABLE);
        } else {
            reading.scopes.insert(
                entry.id.clone(),
                Scope::Unsupported(
                    "Cursor does not provide verified token membership for this allowance",
                ),
            );
        }
    }
    reading
}

fn baseline(report: &UsageReport, fingerprint: &str, cutoff: f64) -> Option<Baseline> {
    if !local(report) || !hash_like(fingerprint) || !cutoff.is_finite() || cutoff <= 0.0 {
        return None;
    }
    let id @ QuotaIdentity::Cursor(_) = report.quota_identity.as_ref()? else {
        return None;
    };
    if !id.valid() {
        return None;
    }
    let mut plan = report
        .entries
        .iter()
        .filter(|entry| entry.id == PLAN && entry.bucket_id == Provider::Cursor.id());
    let (_, reset) = window(plan.next()?, cutoff)?;
    if plan.next().is_some() {
        return None;
    }
    let key = hash(&[
        "cursor/plan",
        &id.key(),
        text(report.plan.as_deref()?, 512)?,
        fingerprint,
    ])?;
    Some(Baseline {
        key,
        reset,
        cutoff,
        total: 0,
        generation: Uuid::new_v4(),
    })
}

fn tokens(
    start: f64,
    end: f64,
    mut fetch: impl FnMut(&Value) -> Result<Vec<u8>, ()>,
) -> Result<u64, ()> {
    let mut expected = None;
    let mut seen = 0;
    let mut fingerprints = BTreeSet::new();
    let mut total = 0u64;
    let mut bytes = 0;
    for page in 1..=MAX_PAGES {
        let body = json!({"teamId": 0, "startDate": format!("{:.0}", start * 1000.0),
            "endDate": format!("{:.0}", end * 1000.0), "page": page, "pageSize": PAGE_SIZE});
        let data = fetch(&body)?;
        bytes += data.len();
        if bytes > MAX_BYTES {
            return Err(());
        }
        let root: Value = serde_json::from_slice(&data).map_err(|_| ())?;
        let n = count(root.get("totalUsageEventsCount").ok_or(())?).ok_or(())? as usize;
        let rows = root
            .get("usageEventsDisplay")
            .and_then(Value::as_array)
            .ok_or(())?;
        if n > MAX_PAGES * PAGE_SIZE
            || n != *expected.get_or_insert(n)
            || rows.len() > PAGE_SIZE
            || seen + rows.len() > n
        {
            return Err(());
        }
        for row in rows {
            let (at, amount, fingerprint) = event(row).ok_or(())?;
            if at < start || at > end || !fingerprints.insert(fingerprint) {
                return Err(());
            }
            // Some dashboard reads include boundary rows; they were already in the previous slice.
            if at > start {
                total = total
                    .checked_add(amount)
                    .filter(|n| *n <= MAX_COUNT)
                    .ok_or(())?;
            }
        }
        seen += rows.len();
        if seen == n {
            return Ok(total);
        }
        if rows.len() != PAGE_SIZE {
            return Err(());
        }
    }
    Err(())
}

fn event(row: &Value) -> Option<(f64, u64, String)> {
    let at = parse_timestamp(row.get("timestamp")?)?;
    let kind = row.get("kind")?.as_str()?;
    if kind != "USAGE_EVENT_KIND_INCLUDED_IN_PRO" {
        return None;
    }
    let model = text(row.get("model")?.as_str()?, 256)?;
    let usage = row.get("tokenUsage")?;
    let input = count(usage.get("inputTokens")?)?;
    let output = count(usage.get("outputTokens")?)?;
    let amount = input.checked_add(output).filter(|n| *n <= MAX_COUNT)?;
    let fingerprint = hash(&[
        "cursor/event",
        &at.to_bits().to_string(),
        model,
        kind,
        &input.to_string(),
        &output.to_string(),
    ])?;
    Some((at, amount, fingerprint))
}
