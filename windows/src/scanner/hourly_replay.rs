//! One-time extension of retained UTC-hour evidence from eight to ninety days.
use super::recovery::{prefix_fingerprint, replay_metadata, source_stamp};
use super::*;

/// Bound the whole-prefix reads and checkpoint samples. Large prefixes stay unresolved instead of replaying a
/// suffix with unknown parser state. The recovery parser also caps individual line memory.
const READ_BUDGET: u64 = 128 << 20;

#[derive(Default)]
pub(super) struct ReplayResult {
    pub changed: bool,
    pub unavailable: bool,
    pub bytes: u64,
}

fn first_day(now: f64) -> String {
    // Allow for a different recording timezone near the UTC boundary.
    let key = crate::util::utc_hour_key(now - (crate::activity::HOUR_DAYS + 2) as f64 * 86_400.0);
    key.split('T').next().unwrap_or_default().to_owned()
}

fn eligible(state: &FileState, first_day: &str) -> bool {
    state.offset > 0 && [&state.ledger, &state.fallback].into_iter().any(|ledger| {
        ledger.days.last_key_value().is_some_and(|(day, _)| day.as_str() >= first_day)
    })
}

pub(super) fn pending(cache: &Cache, now: f64) -> BTreeSet<u64> {
    let first_day = first_day(now);
    cache.files.iter().chain(cache.tombstones.iter())
        .filter(|(_, state)| eligible(state, &first_day))
        .map(|(key, _)| stable_hash(key))
        .collect()
}

impl Scanner {
    pub(super) fn replay_hours(&self, cache: &mut Cache, pending: &mut BTreeSet<u64>,
        files: &[(PathBuf, u64, SystemTime)], quarantined: &HashSet<String>,
        now: f64, context: &DayKeyer) -> ReplayResult {
        let mut result = ReplayResult::default();
        if pending.is_empty() { return result; }

        let eligible = self::pending(cache, now);
        let previous = pending.len();
        pending.retain(|id| eligible.contains(id));
        result.changed = pending.len() != previous;
        result.unavailable = result.changed;
        let retained = OnceLock::new();
        let mut remaining = READ_BUDGET;
        for (path, _, _) in files {
            let key = self.cache_key(path);
            let id = stable_hash(&key);
            if !pending.contains(&id) || quarantined.contains(&key) { continue; }
            let Some(state) = cache.files.get_mut(&key) else { continue; };
            let cost = state.offset.saturating_mul(2).saturating_add(state.offset.min(4_096) * 6);
            if cost > READ_BUDGET {
                result.unavailable = true;
            } else {
                if cost > remaining { break; }
                remaining -= cost;
                let retained = retained.get_or_init(|| cache.seen.iter().copied().collect());
                let attempt = replay_prefix(self.source, path, state, cache.checkpoints.get(&key).copied(),
                    now, context, retained);
                match attempt {
                    Ok(replayed) => {
                        result.bytes += state.offset * 2;
                        for (stored, fresh) in [(&mut state.ledger, replayed.ledger), (&mut state.fallback, replayed.fallback)] {
                            for (hour, tokens) in fresh.hours {
                                if tokens > 0 {
                                    let known = stored.hours.entry(hour).or_default();
                                    *known = (*known).max(tokens);
                                }
                            }
                        }
                    }
                    Err(ReplayFailure::Retry) => continue,
                    Err(ReplayFailure::Unavailable) => result.unavailable = true,
                }
            }
            pending.remove(&id);
            result.changed = true;
        }
        result
    }
}

enum ReplayFailure { Retry, Unavailable }

fn replay_prefix(source: Source, path: &Path, old: &FileState, checkpoint: Option<u64>, now: f64,
    context: &DayKeyer, retained: &SeenSet) -> Result<FileState, ReplayFailure> {
    let stamp = source_stamp(path).map_err(|_| ReplayFailure::Retry)?;
    if checkpoint.is_none() { return Err(ReplayFailure::Unavailable); }
    if stamp.0 < old.offset || prefix_checkpoint(path, old.offset) != checkpoint {
        return Err(ReplayFailure::Retry);
    }
    let fingerprint = prefix_fingerprint(path, old.offset).map_err(|_| ReplayFailure::Retry)?;
    let candidate = replay_metadata(source, path, old.offset, context.clone(), retained, Some(now));
    if source_stamp(path) != Ok(stamp) || prefix_checkpoint(path, old.offset) != checkpoint {
        return Err(ReplayFailure::Retry);
    }
    let (replayed, _, replay_hash) = candidate.map_err(|reason| {
        if reason == "future_usage_record" { ReplayFailure::Retry } else { ReplayFailure::Unavailable }
    })?;
    if replay_hash != fingerprint { return Err(ReplayFailure::Retry); }

    // A Claude prefix can contain IDs attributed to another file. Exact per-file conservation
    // (including request counts) rules out adding hours for any such skipped observations.
    let cutoff = now - crate::activity::HOUR_DAYS as f64 * 86_400.0;
    let first_complete_hour = crate::util::utc_hour_key((cutoff / 3_600.0).ceil() * 3_600.0);
    let conserved = |saved: &Ledger, fresh: &Ledger| {
        saved.days == fresh.days && saved.projects == fresh.projects
            && saved.hours.range(first_complete_hour.clone()..).all(|(hour, value)| {
                fresh.hours.get(hour).is_some_and(|fresh| fresh >= value)
            })
    };
    if old.uses_records != replayed.uses_records || old.last_total != replayed.last_total
        || old.model != replayed.model || old.project != replayed.project
        || !conserved(&old.ledger, &replayed.ledger) || !conserved(&old.fallback, &replayed.fallback) {
        return Err(ReplayFailure::Unavailable);
    }
    Ok(replayed)
}
