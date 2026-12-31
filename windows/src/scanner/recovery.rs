//! Explicit, offline, candidate-only civil-day reconstruction. Never called by scan/startup.
//! All transcript bytes stay in bounded memory. The canonical cache and every sidecar are read-only.
use super::*;
use std::collections::BTreeMap;
use std::io::{BufRead, BufReader};

const LINE_LIMIT: usize = 8 << 20;
type Result<T> = std::result::Result<T, &'static str>;

pub struct Options {
    pub source: Source,
    /// Existing parser-v10 day-v1 JSON; older formats are deliberately not migrated here.
    pub cache: PathBuf,
    /// Must not exist. Candidate and the original metadata cache are saved here for byte guards.
    pub output: PathBuf,
    pub time_zone: String,
    pub maximum_bytes: u64,
    /// Explicit Codex session/archive roots; Claude uses its retained absolute file identities.
    pub roots: Vec<PathBuf>,
}

#[derive(Default, Debug, Serialize)]
pub struct Summary {
    pub files_considered: usize,
    pub files_recovered: usize,
    pub prefix_bytes_budgeted: u64,
    pub qualified_tokens_added: i64,
    pub qualified_requests_added: i64,
    pub rejected: BTreeMap<String, usize>,
}
impl Summary {
    fn reject(&mut self, reason: &'static str) { *self.rejected.entry(reason.into()).or_default() += 1; }
}

struct Candidate {
    key: String,
    tombstone: bool,
    state: FileState,
    ids: SeenSet,
    path: PathBuf,
    stamp: (u64, SystemTime),
    checkpoint: u64,
    fingerprint: u64,
}

struct UniqueJson(serde_json::Value);
impl<'de> Deserialize<'de> for UniqueJson {
    fn deserialize<D: serde::Deserializer<'de>>(decoder: D) -> std::result::Result<Self,D::Error> {
        struct Visitor;
        impl<'de> serde::de::Visitor<'de> for Visitor {
            type Value = UniqueJson;
            fn expecting(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result { f.write_str("JSON with unique object keys") }
            fn visit_bool<E: serde::de::Error>(self,v: bool) -> std::result::Result<UniqueJson,E> { Ok(UniqueJson(v.into())) }
            fn visit_i64<E: serde::de::Error>(self,v: i64) -> std::result::Result<UniqueJson,E> { Ok(UniqueJson(v.into())) }
            fn visit_u64<E: serde::de::Error>(self,v: u64) -> std::result::Result<UniqueJson,E> { Ok(UniqueJson(v.into())) }
            fn visit_f64<E: serde::de::Error>(self,v: f64) -> std::result::Result<UniqueJson,E> {
                serde_json::Number::from_f64(v).map(|n| UniqueJson(n.into())).ok_or_else(|| E::custom("invalid number"))
            }
            fn visit_str<E: serde::de::Error>(self,v: &str) -> std::result::Result<UniqueJson,E> { Ok(UniqueJson(v.into())) }
            fn visit_string<E: serde::de::Error>(self,v: String) -> std::result::Result<UniqueJson,E> { Ok(UniqueJson(v.into())) }
            fn visit_unit<E: serde::de::Error>(self) -> std::result::Result<UniqueJson,E> { Ok(UniqueJson(serde_json::Value::Null)) }
            fn visit_seq<A: serde::de::SeqAccess<'de>>(self,mut seq: A) -> std::result::Result<UniqueJson,A::Error> {
                let mut values = Vec::new(); while let Some(UniqueJson(v)) = seq.next_element()? { values.push(v); }
                Ok(UniqueJson(values.into()))
            }
            fn visit_map<A: serde::de::MapAccess<'de>>(self,mut map: A) -> std::result::Result<UniqueJson,A::Error> {
                let mut values = serde_json::Map::new();
                while let Some((key,UniqueJson(value))) = map.next_entry::<String,UniqueJson>()? {
                    if values.insert(key,value).is_some() { return Err(serde::de::Error::custom("duplicate object key")); }
                }
                Ok(UniqueJson(values.into()))
            }
        }
        decoder.deserialize_any(Visitor)
    }
}

/// This one field is an unordered HashSet on disk. Preserve membership, reject duplicate
/// entries, and ignore only its serializer's randomized iteration order in equality guards.
fn normalize_restored_set(value: &mut serde_json::Value) -> Result<()> {
    let ids = value["cache"]["restored_codex"].as_array_mut().ok_or("invalid_restored_codex_set")?;
    let mut seen = HashSet::new();
    for id in ids.iter() {
        let id = id.as_str().ok_or("invalid_restored_codex_set")?;
        if !seen.insert(id) { return Err("duplicate_restored_codex_identity"); }
    }
    ids.sort_by(|a,b| a.as_str().cmp(&b.as_str()));
    Ok(())
}

fn decode(bytes: &[u8]) -> Result<DayCache> {
    let mut strict: UniqueJson = serde_json::from_slice(bytes).map_err(|_| "invalid_or_duplicate_cache_key")?;
    let saved: DayCache = serde_json::from_slice(bytes).map_err(|_| "invalid_cache")?;
    let mut normalized = serde_json::to_value(&saved).map_err(|_| "invalid_cache")?;
    normalize_restored_set(&mut strict.0)?;
    normalize_restored_set(&mut normalized)?;
    if normalized != strict.0 {
        return Err("unknown_or_noncanonical_cache_fields");
    }
    if saved.cache.contains_public_accounting() { return Err("unsupported_accounting_basis"); }
    if saved.day_version != 1 || saved.cache.version != CACHE_VERSION
        || saved.source_generations.len() > crate::util::DAY_SOURCE_GENERATIONS {
        return Err("unsupported_cache");
    }
    Ok(saved)
}

fn read_cache(path: &Path) -> Result<Vec<u8>> {
    crate::util::bounded_day_read(path).map_err(|_| "cache_read_failed")
}

/// Produces a separate candidate, never replaces an authoritative cache. The original is saved
/// as metadata-only `original.json`; publication must compare its exact bytes after stopping writers.
pub fn prepare(options: &Options) -> Result<Summary> {
    let zone = jiff::tz::TimeZone::get(&options.time_zone).map_err(|_| "invalid_time_zone")?;
    if !DayKeyer::with_zone(Some(zone.clone())).qualified() { return Err("invalid_time_zone"); }
    if options.maximum_bytes == 0 { return Err("invalid_byte_budget"); }
    if options.output.exists() { return Err("output_must_not_exist"); }
    let original = read_cache(&options.cache)?;
    let mut saved = decode(&original)?;
    let binary = binary_source(&options.cache)?;
    let binary_original = read_source_generation(&binary, &saved)?;
    let index = if options.source == Source::Codex { index_codex(&options.roots)? } else { HashMap::new() };
    let (mut summary, candidates) = reconstruct(&saved.cache, options, zone, &index);
    // Verify all consumed bytes again after the entire transaction. A changed source remains
    // unresolved without discarding independently stable candidates from a long recovery run.
    let candidates: Vec<_> = candidates.into_iter().filter(|candidate| {
        let stable = source_stamp(&candidate.path) == Ok(candidate.stamp)
            && prefix_checkpoint(&candidate.path,candidate.state.offset) == Some(candidate.checkpoint)
            && prefix_fingerprint(&candidate.path,candidate.state.offset) == Ok(candidate.fingerprint)
            && source_stamp(&candidate.path) == Ok(candidate.stamp);
        if !stable { summary.reject("source_changed_before_output"); }
        stable
    }).collect();
    let mut owners: HashMap<u64, usize> = HashMap::new();
    for c in &candidates { for id in &c.ids { *owners.entry(*id).or_default() += 1; } }
    for candidate in candidates {
        if candidate.ids.iter().any(|id| owners[id] != 1) {
            summary.reject("ambiguous_claude_ownership"); continue;
        }
        let states = if candidate.tombstone { &mut saved.cache.tombstones } else { &mut saved.cache.files };
        let old = states.get(&candidate.key).ok_or("missing_cached_state")?;
        let before = totals(&old.contribution().qualified())?;
        let after = totals(&candidate.state.contribution().qualified())?;
        summary.qualified_tokens_added = summary.qualified_tokens_added.checked_add(after.total() - before.total()).ok_or("summary_overflow")?;
        summary.qualified_requests_added = summary.qualified_requests_added.checked_add(after.requests - before.requests).ok_or("summary_overflow")?;
        states.insert(candidate.key, candidate.state);
        summary.files_recovered += 1;
    }
    let bytes = serde_json::to_vec(&saved).map_err(|_| "candidate_encoding_failed")?;
    if bytes.len() > crate::util::DAY_CACHE_LIMIT { return Err("candidate_exceeds_64_mib"); }
    let check = decode(&bytes)?;
    // All fields except additive per-file day provenance must remain byte-value equivalent.
    let prior = decode(&original)?;
    verify_cache_change(&prior, &check)?;
    if read_cache(&options.cache)? != original || read_source_generation(&binary, &saved)? != binary_original {
        return Err("cache_changed_during_recovery");
    }
    std::fs::create_dir(&options.output).map_err(|_| "output_creation_failed")?;
    write_new(&options.output.join("original.json"), &original)?;
    write_new(&options.output.join("candidate.json"), &bytes)?;
    write_new(&options.output.join("summary.json"), &serde_json::to_vec_pretty(&summary).map_err(|_| "summary_encoding_failed")?)?;
    Ok(summary)
}

fn write_new(path: &Path, data: &[u8]) -> Result<()> {
    use std::io::Write;
    let mut file = std::fs::OpenOptions::new().write(true).create_new(true).open(path).map_err(|_| "output_write_failed")?;
    file.write_all(data).and_then(|_| file.sync_all()).map_err(|_| "output_write_failed")
}

fn binary_source(cache: &Path) -> Result<PathBuf> {
    let name = cache.file_name().and_then(|n| n.to_str()).ok_or("invalid_cache_filename")?;
    let stem = name.strip_suffix(".day-v1.json").ok_or("expected_day_v1_cache")?;
    Ok(cache.with_file_name(format!("{stem}.bin")))
}

fn read_source_generation(binary: &Path, saved: &DayCache) -> Result<Option<Vec<u8>>> {
    match crate::util::bounded_day_read(binary) {
        Ok(bytes) if saved.source_generations.last() == Some(&crate::util::day_source_generation(&bytes)) => Ok(Some(bytes)),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound && saved.source_generations.is_empty() => Ok(None),
        _ => Err("binary_source_generation_mismatch"),
    }
}

fn reconstruct(cache: &Cache, options: &Options, zone: jiff::tz::TimeZone,
    index: &HashMap<String, Vec<PathBuf>>) -> (Summary, Vec<Candidate>) {
    let mut summary = Summary::default();
    let mut candidates = Vec::new();
    let retained: SeenSet = cache.seen.iter().copied().collect();
    let mut entries: Vec<_> = cache.files.iter().map(|(k,s)| (k,s,false))
        .chain(cache.tombstones.iter().map(|(k,s)| (k,s,true))).collect();
    entries.sort_by(|a,b| a.0.cmp(b.0).then(a.2.cmp(&b.2)));
    for (key, state, tombstone) in entries {
        if !has_unresolved(&state.ledger) && !has_unresolved(&state.fallback) { continue; }
        summary.files_considered += 1;
        let attempt = (|| {
            if state.offset == 0 { return Err("empty_consumed_prefix"); }
            let cost = state.offset.checked_mul(3).ok_or("byte_budget")?;
            if cost > options.maximum_bytes.saturating_sub(summary.prefix_bytes_budgeted) { return Err("byte_budget"); }
            let path = resolve(options.source, key, index)?;
            let checkpoint = *cache.checkpoints.get(key).ok_or("missing_checkpoint")?;
            let stamp = source_stamp(&path)?;
            if stamp.0 < state.offset || prefix_checkpoint(&path,state.offset) != Some(checkpoint) {
                return Err("prefix_checkpoint_mismatch");
            }
            // Charge the whole attempted prefix, including rejected candidates; no budget bypass.
            summary.prefix_bytes_budgeted += cost;
            let fingerprint = prefix_fingerprint(&path,state.offset)?;
            let (replayed, ids, replay_fingerprint) = replay_hashed(options.source,&path,state.offset,zone.clone(),&retained)?;
            if replay_fingerprint != fingerprint { return Err("source_changed_during_replay"); }
            if source_stamp(&path)? != stamp || prefix_checkpoint(&path,state.offset) != Some(checkpoint) {
                return Err("source_changed_during_replay");
            }
            if state.uses_records != replayed.uses_records || state.model != replayed.model
                || state.project != replayed.project || state.last_total != replayed.last_total {
                return Err("parser_state_mismatch");
            }
            let mut recovered = state.clone();
            recovered.ledger = qualify(&state.ledger,&replayed.ledger)?;
            recovered.fallback = qualify(&state.fallback,&replayed.fallback)?;
            Ok(Candidate { key:key.clone(),tombstone,state:recovered,ids,path,stamp,checkpoint,fingerprint })
        })();
        match attempt { Ok(c) => candidates.push(c), Err(reason) => summary.reject(reason) }
    }
    (summary,candidates)
}

fn has_unresolved(ledger: &Ledger) -> bool {
    let remainder = ledger.unresolved();
    remainder.days.values().flat_map(|r|r.values()).any(|c| !c.is_zero())
        || remainder.projects.values().flat_map(|r|r.values()).any(|n| *n != 0)
}

pub(super) fn source_stamp(path: &Path) -> Result<(u64,SystemTime)> {
    let meta = std::fs::symlink_metadata(path).map_err(|_| "source_missing")?;
    if !meta.is_file() || meta.file_type().is_symlink() { return Err("unsupported_source_type"); }
    Ok((meta.len(),meta.modified().map_err(|_| "source_metadata_unavailable")?))
}

fn resolve(source: Source, key: &str, index: &HashMap<String,Vec<PathBuf>>) -> Result<PathBuf> {
    if source == Source::Claude {
        let path = PathBuf::from(key);
        return if path.is_absolute() { Ok(path) } else { Err("claude_identity_not_absolute") };
    }
    match index.get(key).map(Vec::as_slice) {
        Some([path]) => Ok(path.clone()), Some(_) => Err("ambiguous_codex_basename"), None => Err("source_missing"),
    }
}

/// No age filter: consumed old prefixes are useful. Refuse incomplete traversal and directory links.
fn index_codex(roots: &[PathBuf]) -> Result<HashMap<String,Vec<PathBuf>>> {
    if roots.is_empty() { return Err("codex_roots_required"); }
    let mut result: HashMap<String,Vec<PathBuf>> = HashMap::new();
    let mut visited = HashSet::new();
    let mut pending = roots.to_vec();
    while let Some(dir) = pending.pop() {
        let meta = match std::fs::symlink_metadata(&dir) {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound && roots.contains(&dir) => continue,
            other => other.map_err(|_| "root_enumeration_failed")?,
        };
        if meta.file_type().is_symlink() { return Err("linked_root_unsupported"); }
        if !visited.insert(std::fs::canonicalize(&dir).map_err(|_| "root_enumeration_failed")?) { continue; }
        for entry in std::fs::read_dir(dir).map_err(|_| "root_enumeration_failed")? {
            let entry = entry.map_err(|_| "root_enumeration_failed")?;
            let kind = entry.file_type().map_err(|_| "root_enumeration_failed")?;
            if kind.is_symlink() { continue; }
            if kind.is_dir() { pending.push(entry.path()); }
            else if kind.is_file() && entry.path().extension().is_some_and(|e| e == "jsonl") {
                let key = entry.file_name().to_str().ok_or("invalid_source_name")?.to_owned();
                result.entry(key).or_default().push(entry.path());
            }
        }
    }
    Ok(result)
}

fn fingerprint_bytes(hash: u64, bytes: &[u8]) -> u64 {
    bytes.iter().fold(hash,|h,b| (h ^ u64::from(*b)).wrapping_mul(0x100000001b3))
}

/// Whole-prefix identity in bounded memory, independent of the scanner's sparse checkpoint.
pub(super) fn prefix_fingerprint(path: &Path, offset: u64) -> Result<u64> {
    let mut reader = std::fs::File::open(path).map_err(|_| "source_read_failed")?.take(offset);
    let mut hash = 0xcbf29ce484222325u64; let mut count = 0u64; let mut buffer = [0u8;64 << 10];
    loop {
        let n = reader.read(&mut buffer).map_err(|_| "source_read_failed")?;
        if n == 0 { break; } count += n as u64; hash = fingerprint_bytes(hash,&buffer[..n]);
    }
    if count != offset { return Err("incomplete_consumed_prefix"); } Ok(hash)
}

#[cfg(test)]
fn replay(source: Source, path: &Path, offset: u64, zone: jiff::tz::TimeZone, retained: &SeenSet) -> Result<(FileState,SeenSet)> {
    replay_hashed(source,path,offset,zone,retained).map(|(state,ids,_)| (state,ids))
}

/// A hard `Take` limit prevents even buffered reads from seeing appended unconsumed text.
/// Only complete newline-terminated prefixes are eligible; a long line rejects the whole file.
fn bounded_lines(path: &Path, offset: u64, mut visit: impl FnMut(&[u8]) -> Result<()>) -> Result<u64> {
    let file = std::fs::File::open(path).map_err(|_| "source_read_failed")?;
    let mut reader = BufReader::with_capacity(64 << 10,file.take(offset));
    let mut line = Vec::new();
    let mut consumed = 0u64;
    let mut hash = 0xcbf29ce484222325u64;
    loop {
        let chunk = reader.fill_buf().map_err(|_| "source_read_failed")?;
        if chunk.is_empty() { break; }
        let count = memchr::memchr(b'\n',chunk).map(|n| n+1).unwrap_or(chunk.len());
        if line.len().saturating_add(count) > LINE_LIMIT { return Err("line_exceeds_8_mib"); }
        hash = fingerprint_bytes(hash,&chunk[..count]);
        line.extend_from_slice(&chunk[..count]);
        reader.consume(count); consumed += count as u64;
        if line.last() == Some(&b'\n') { visit(&line[..line.len()-1])?; line.clear(); }
    }
    if consumed != offset || !line.is_empty() { return Err("incomplete_consumed_prefix"); }
    Ok(hash)
}

fn replay_hashed(source: Source, path: &Path, offset: u64, zone: jiff::tz::TimeZone, retained: &SeenSet) -> Result<(FileState,SeenSet,u64)> {
    replay_metadata(source, path, offset, DayKeyer::with_zone(Some(zone)), retained, None)
}

/// Use the same bounded, checked parser for explicit civil-day recovery and automatic hour replay.
pub(super) fn replay_metadata(source: Source, path: &Path, offset: u64, mut keyer: DayKeyer,
    retained: &SeenSet, now: Option<f64>) -> Result<(FileState, SeenSet, u64)> {
    let mut state = FileState::default();
    let mut ids = SeenSet::default();
    let hours_since = now.map_or(f64::INFINITY, |now| now - crate::activity::HOUR_DAYS as f64 * 86_400.0);
    let fine_since = now.map_or(f64::INFINITY, |now| now - crate::activity::FINE_HOURS * 3_600.0);
    let fingerprint = bounded_lines(path,offset,|line| {
        let outcome = if source == Source::Codex {
            let mut ledger = std::mem::take(&mut state.ledger);
            let mut fallback = std::mem::take(&mut state.fallback);
            let had_records = state.uses_records;
            let outcome = codex_line(line, &mut state, &mut keyer, hours_since, fine_since);
            // The first record adopts the token counts before it, held here rather than in `state`.
            if state.uses_records && !had_records { checked_replay_merge(&mut ledger,&std::mem::take(&mut fallback))?; }
            checked_replay_merge(&mut ledger,&state.ledger)?;
            checked_replay_merge(&mut fallback,&state.fallback)?;
            state.ledger = ledger; state.fallback = fallback; outcome
        } else {
            let mut records = ClaudeRecords::default();
            let outcome = claude_line(line, &mut records, &mut keyer, hours_since, fine_since);
            for record in records.items {
                if record.hash == 0 {
                    if now.is_none() { return Err("claude_unidentified_record"); }
                } else {
                    if !retained.contains(&record.hash) { return Err("claude_hash_not_retained"); }
                    if !ids.insert(record.hash) { continue; }
                }
                let day = &records.days[record.day as usize]; let model = &records.models[record.model as usize];
                let project = (record.project != u32::MAX).then(|| records.projects[record.project as usize].as_str());
                let mut delta = Ledger::default();
                delta.add(day,model,&record.counts);
                if let Some(project) = project { delta.add_project(day,project,record.counts.total()); }
                if record.bucket != u32::MAX {
                    let (ref id, ref bucket) = records.buckets[record.bucket as usize];
                    delta.add_owned_ref(id, bucket, model, &record.counts, project);
                } else if now.is_none() {
                    return Err("unqualified_timestamp");
                }
                if record.hour != u32::MAX {
                    delta.add_hour(&records.hours[record.hour as usize], record.counts.total());
                }
                checked_replay_merge(&mut state.ledger,&delta)?;
            }
            outcome
        };
        match outcome {
            LineOutcome::Rejected => Err("rejected_usage_record"),
            LineOutcome::Deferred => Err("future_usage_record"),
            _ => Ok(()),
        }
    })?;
    state.offset = offset;
    Ok((state,ids,fingerprint))
}


fn checked_replay_merge(target: &mut Ledger, delta: &Ledger) -> Result<()> {
    checked_merge(target, delta)?;
    for (hour, tokens) in &delta.hours {
        let row = target.hours.entry(hour.clone()).or_default();
        *row = row.checked_add(*tokens).ok_or("count_overflow")?;
    }
    Ok(())
}

/// Merge parser-produced single-line metadata with checked arithmetic before accepting the prefix.
fn checked_merge(target: &mut Ledger, delta: &Ledger) -> Result<()> {
    if !delta.valid_day_evidence() { return Err("invalid_replayed_counts"); }
    for (day,models) in &delta.days { for (model,c) in models {
        if !target.days.entry(day.clone()).or_default().entry(model.clone()).or_default().checked_add(c) { return Err("count_overflow"); }
    } }
    for (day,projects) in &delta.projects { for (project,n) in projects {
        let value = target.projects.entry(day.clone()).or_default().entry(project.clone()).or_default();
        *value = value.checked_add(*n).ok_or("count_overflow")?;
    } }
    for (id,bucket) in &delta.day_buckets {
        let row = target.day_buckets.entry(id.clone()).or_insert_with(|| crate::activity::DayBucket {
            models:Default::default(),projects:Default::default(),..bucket.clone()
        });
        for (model,c) in &bucket.models { if !row.models.entry(model.clone()).or_default().checked_add(c) { return Err("count_overflow"); } }
        for (project,n) in &bucket.projects { let value = row.projects.entry(project.clone()).or_default(); *value = value.checked_add(*n).ok_or("count_overflow")?; }
    }
    Ok(())
}

/// Preserve every existing bucket exactly. Full raw replay must match all count and project fields;
/// subtract only existing evidence with the identical label/zone/absolute bounds, then add remainder.
fn qualify(old: &Ledger, replayed: &Ledger) -> Result<Ledger> {
    if old.days != replayed.days || old.projects != replayed.projects { return Err("count_or_project_conservation"); }
    let mut remaining = replayed.day_buckets.clone();
    for owned in old.day_buckets.values() {
        let matching = remaining.values_mut().find(|b| b.context.time_zone == owned.context.time_zone
            && b.label == owned.label && b.start == owned.start && b.end == owned.end)
            .ok_or("existing_context_mismatch")?;
        for (model,c) in &owned.models {
            let row = matching.models.get_mut(model).ok_or("existing_counts_mismatch")?;
            if !row.covers(c) || row.cents < c.cents { return Err("existing_counts_mismatch"); }
            row.subtract(c);
        }
        for (project,n) in &owned.projects {
            let row = matching.projects.get_mut(project).ok_or("existing_projects_mismatch")?;
            if *row < *n { return Err("existing_projects_mismatch"); } *row -= n;
        }
    }
    let mut result = old.clone();
    for (_,mut bucket) in remaining {
        bucket.models.retain(|_,c| !c.is_zero()); bucket.projects.retain(|_,n| *n != 0);
        if bucket.models.is_empty() && bucket.projects.is_empty() { continue; }
        bucket.context.reconstruction = true;
        if result.day_buckets.contains_key(&bucket.id()) { return Err("existing_reconstruction_collision"); }
        result.day_buckets.insert(bucket.id(),bucket);
    }
    validate_ledger_change(old,&result)?;
    Ok(result)
}

fn totals(ledger: &Ledger) -> Result<Counts> {
    let mut total = Counts::default();
    for c in ledger.days.values().flat_map(|r|r.values()) { if !total.checked_add(c) { return Err("count_overflow"); } }
    Ok(total)
}

fn validate_ledger_change(old: &Ledger, new: &Ledger) -> Result<()> {
    if !new.valid_day_evidence() { return Err("invalid_candidate_evidence"); }
    let mut without_additions = new.clone(); without_additions.day_buckets = old.day_buckets.clone();
    if &without_additions != old || old.day_buckets.iter().any(|(id,b)| new.day_buckets.get(id) != Some(b)) {
        return Err("non_provenance_change");
    }
    let mut increased = totals(&new.qualified())?; increased.subtract(&totals(&old.qualified())?);
    let mut decreased = totals(&old.unresolved())?; decreased.subtract(&totals(&new.unresolved())?);
    if increased != decreased { return Err("qualification_conservation"); }
    Ok(())
}

fn aggregate_raw(cache: &Cache) -> Result<Ledger> {
    let mut ledger = Ledger::default();
    for source in std::iter::once(&cache.archive).chain(cache.files.values().chain(cache.tombstones.values()).map(FileState::contribution)) {
        checked_merge(&mut ledger,source)?;
    }
    if let Some(legacy) = &cache.legacy { apply_history_floor(&mut ledger,&legacy.floor); }
    totals(&ledger)?;
    Ok(ledger)
}

fn verify_cache_change(old: &DayCache, new: &DayCache) -> Result<()> {
    let before = aggregate_raw(&old.cache)?; let after = aggregate_raw(&new.cache)?;
    if before.days != after.days || before.projects != after.projects { return Err("aggregate_history_floor_change"); }

    for (before,after) in [(&old.cache.files,&new.cache.files),(&old.cache.tombstones,&new.cache.tombstones)] {
        if before.len() != after.len() { return Err("file_identity_change"); }
        for (key,state) in before {
            let replacement = after.get(key).ok_or("file_identity_change")?;
            validate_ledger_change(&state.ledger,&replacement.ledger)?;
            validate_ledger_change(&state.fallback,&replacement.fallback)?;
        }
    }
    let mut a = serde_json::to_value(old).map_err(|_| "cache_comparison_failed")?;
    let mut b = serde_json::to_value(new).map_err(|_| "cache_comparison_failed")?;
    for value in [&mut a,&mut b] {
        normalize_restored_set(value)?;
        for name in ["files","tombstones"] {
            for state in value["cache"][name].as_object_mut().ok_or("cache_comparison_failed")?.values_mut() {
                for ledger in ["ledger","fallback"] { state[ledger].as_object_mut().ok_or("cache_comparison_failed")?.remove("dayBuckets"); }
            }
        }
    }
    if a != b { return Err("non_provenance_change"); } Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    fn base() -> PathBuf {
        let dir = std::env::temp_dir().join(format!("aimeter-recovery-{}",uuid::Uuid::new_v4()));
        std::fs::create_dir(&dir).unwrap(); dir
    }
    fn codex(input: i64, timestamp: &str) -> String {
        format!("{{\"timestamp\":\"{timestamp}\",\"type\":\"token_usage_record\",\"payload\":{{\"usage\":{{\"input_tokens\":{input},\"cached_input_tokens\":2,\"output_tokens\":3,\"cache_write_input_tokens\":1}}}}}}\n")
    }
    fn claude(id: Option<&str>, input: i64) -> String {
        let id = id.map(|id| format!("\"id\":\"{id}\", ")).unwrap_or_default();
        format!("{{\"timestamp\":\"2026-06-01T12:00:00Z\",\"type\":\"assistant\",\"cwd\":\"/synthetic/project\",\"message\":{{{id}\"model\":\"synthetic\",\"usage\":{{\"input_tokens\":{input},\"output_tokens\":3}}}}}}\n")
    }
    fn legacy(state: &mut FileState) {
        for ledger in [&mut state.ledger,&mut state.fallback] {
            ledger.legacy_day_labels.extend(ledger.days.keys().cloned()); ledger.day_buckets.clear();
        }
    }
    fn fixture(source: Source, text: &str) -> (PathBuf,Options,DayCache,String) {
        let dir = base(); let path = dir.join("synthetic.jsonl"); std::fs::write(&path,text).unwrap();
        let key = if source == Source::Claude { path.to_string_lossy().into_owned() } else { "synthetic.jsonl".into() };
        let retained: SeenSet = [stable_hash("one|"),stable_hash("two|")].into_iter().collect();
        let (mut state,_) = replay(source,&path,text.len() as u64,jiff::tz::TimeZone::UTC,&retained).unwrap();
        legacy(&mut state);
        let saved = DayCache { day_version:1,source_generations:vec![],pending_hour_replay:None,cache:Cache { version:CACHE_VERSION,
            files: [(key.clone(),state)].into_iter().collect(), seen:retained.into_iter().collect(),
            checkpoints:[(key.clone(),prefix_checkpoint(&path,text.len() as u64).unwrap())].into_iter().collect(),..Default::default() } };
        let options = Options { source,cache:dir.join("activity-test.day-v1.json"),output:dir.join("output"),time_zone:"UTC".into(),maximum_bytes:1 << 20,roots:vec![dir.clone()] };
        std::fs::write(&options.cache,serde_json::to_vec(&saved).unwrap()).unwrap();
        (dir,options,saved,key)
    }
    fn save(options: &Options, saved: &DayCache) { std::fs::write(&options.cache,serde_json::to_vec(saved).unwrap()).unwrap(); }
    fn candidate(options: &Options) -> DayCache { decode(&std::fs::read(options.output.join("candidate.json")).unwrap()).unwrap() }

    #[test]
    fn v10_candidate_preserves_every_non_day_field_and_is_idempotent() {
        let (dir,mut options,mut saved,key) = fixture(Source::Codex,&codex(10,"2026-06-01T12:00:00Z"));
        saved.cache.files.get_mut(&key).unwrap().ledger.hours.insert("2026-06-01T12Z".into(),14);
        saved.cache.coverage_floor = 42.0; saved.cache.skipped_usage_lines = 3; save(&options,&saved);
        let original = std::fs::read(&options.cache).unwrap();
        let summary = prepare(&options).unwrap(); assert_eq!(summary.files_recovered,1); assert_eq!(summary.qualified_tokens_added,14);
        assert_eq!(std::fs::read(&options.cache).unwrap(),original);
        let recovered = candidate(&options); verify_cache_change(&saved,&recovered).unwrap();
        assert!(recovered.cache.files[&key].ledger.day_buckets.values().all(|b| b.context.reconstruction));
        save(&options,&recovered); options.output = dir.join("again");
        assert_eq!(prepare(&options).unwrap().files_recovered,0); verify_cache_change(&recovered,&candidate(&options)).unwrap();
        std::fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn mixed_recorded_suffix_is_preserved_exactly() {
        let first = codex(10,"2026-06-01T12:00:00Z"); let second = codex(20,"2026-06-01T13:00:00Z");
        let (dir,options,mut saved,key) = fixture(Source::Codex,&(first+&second));
        let mut suffix = FileState::default(); let mut keyer = DayKeyer::with_zone(Some(jiff::tz::TimeZone::UTC));
        codex_line(second.as_bytes(),&mut suffix,&mut keyer,f64::INFINITY,f64::INFINITY);
        saved.cache.files.get_mut(&key).unwrap().ledger.day_buckets = suffix.ledger.day_buckets.clone(); save(&options,&saved);
        let summary = prepare(&options).unwrap(); assert_eq!(summary.qualified_tokens_added,14);
        let after = candidate(&options); let ledger = &after.cache.files[&key].ledger;
        for (id,b) in &suffix.ledger.day_buckets { assert_eq!(ledger.day_buckets.get(id),Some(b)); }
        assert!(!has_unresolved(ledger)); std::fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn appended_unconsumed_bytes_are_never_replayed() {
        let text = codex(10,"2026-06-01T12:00:00Z"); let (dir,options,_,_) = fixture(Source::Codex,&text);
        std::fs::OpenOptions::new().append(true).open(dir.join("synthetic.jsonl")).unwrap().write_all(b"not even JSON\n").unwrap();
        let summary = prepare(&options).unwrap(); assert_eq!(summary.files_recovered,1); assert_eq!(summary.prefix_bytes_budgeted,3*text.len() as u64);
        std::fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn replacement_and_budget_fail_closed() {
        let (dir,mut options,_,_) = fixture(Source::Codex,&codex(10,"2026-06-01T12:00:00Z"));
        options.maximum_bytes = 1;
        assert_eq!(prepare(&options).unwrap().rejected.get("byte_budget"),Some(&1));
        options.maximum_bytes = 1<<20; options.output = dir.join("replacement");
        std::fs::write(dir.join("synthetic.jsonl"),codex(11,"2026-06-01T12:00:00Z")).unwrap();
        assert_eq!(prepare(&options).unwrap().rejected.get("prefix_checkpoint_mismatch"),Some(&1));
        std::fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn timezone_mismatch_rejects_even_equal_total() {
        let (dir,mut options,_,_) = fixture(Source::Codex,&codex(10,"2026-06-01T01:00:00Z"));
        options.time_zone = "America/Los_Angeles".into();
        assert_eq!(prepare(&options).unwrap().rejected.get("count_or_project_conservation"),Some(&1));
        std::fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn moved_codex_is_resolved_and_duplicate_basename_is_rejected() {
        let (dir,mut options,_,_) = fixture(Source::Codex,&codex(10,"2026-06-01T12:00:00Z"));
        std::fs::create_dir(dir.join("archive")).unwrap(); std::fs::rename(dir.join("synthetic.jsonl"),dir.join("archive/synthetic.jsonl")).unwrap();
        assert_eq!(prepare(&options).unwrap().files_recovered,1);
        std::fs::copy(dir.join("archive/synthetic.jsonl"),dir.join("synthetic.jsonl")).unwrap(); options.output = dir.join("ambiguous");
        assert_eq!(prepare(&options).unwrap().rejected.get("ambiguous_codex_basename"),Some(&1));
        std::fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn missing_tombstone_keeps_all_evidence() {
        let (dir,options,mut saved,key) = fixture(Source::Codex,&codex(10,"2026-06-01T12:00:00Z"));
        let state = saved.cache.files.remove(&key).unwrap(); saved.cache.tombstones.insert(key.clone(),state);
        save(&options,&saved); std::fs::remove_file(dir.join("synthetic.jsonl")).unwrap();
        assert_eq!(prepare(&options).unwrap().rejected.get("source_missing"),Some(&1));
        verify_cache_change(&saved,&candidate(&options)).unwrap();
        assert!(has_unresolved(&candidate(&options).cache.tombstones[&key].ledger)); std::fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn claude_local_duplicates_and_retained_ids_recover() {
        let one = claude(Some("one"),10);
        let (dir,options,_,_) = fixture(Source::Claude,&(one.clone()+&one));
        let summary = prepare(&options).unwrap(); assert_eq!(summary.files_recovered,1); assert_eq!(summary.qualified_requests_added,1);
        std::fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn claude_copied_prefix_cannot_borrow_another_files_credit() {
        let (dir,options,mut saved,key) = fixture(Source::Claude,&(claude(Some("one"),10)+&claude(Some("two"),20)));
        let text = claude(Some("two"),20); let p = dir.join("only-two.jsonl"); std::fs::write(&p,&text).unwrap();
        let seen = saved.cache.seen.iter().copied().collect();
        let (state,_) = replay(Source::Claude,&p,text.len() as u64,jiff::tz::TimeZone::UTC,&seen).unwrap();
        let original = saved.cache.files.get_mut(&key).unwrap(); original.ledger = state.ledger; original.ledger.day_buckets.clear();
        save(&options,&saved);
        assert_eq!(prepare(&options).unwrap().rejected.get("count_or_project_conservation"),Some(&1));
        std::fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn claude_hash_zero_or_missing_seen_is_rejected() {
        let dir = base(); let path = dir.join("synthetic.jsonl"); let zone = jiff::tz::TimeZone::UTC;
        for (text,reason) in [(claude(None,10),"claude_unidentified_record"),(claude(Some("one"),10),"claude_hash_not_retained")] {
            std::fs::write(&path,&text).unwrap();
            assert!(matches!(replay(Source::Claude,&path,text.len() as u64,zone.clone(),&SeenSet::default()),Err(e) if e == reason));
        }
        std::fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn two_claimants_to_same_claude_hash_both_remain_unresolved() {
        let (dir,options,mut saved,key) = fixture(Source::Claude,&claude(Some("one"),10));
        let second = dir.join("copy.jsonl"); std::fs::copy(&key,&second).unwrap(); let second = second.to_string_lossy().into_owned();
        saved.cache.files.insert(second.clone(),saved.cache.files[&key].clone());
        saved.cache.checkpoints.insert(second,saved.cache.checkpoints[&key]); save(&options,&saved);
        let summary = prepare(&options).unwrap(); assert_eq!(summary.files_recovered,0); assert_eq!(summary.rejected.get("ambiguous_claude_ownership"),Some(&2));
        std::fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn bounded_reader_rejects_partial_lines_and_detects_source_race() {
        let dir = base(); let path = dir.join("synthetic.jsonl"); std::fs::write(&path,b"one\ntwo\n").unwrap();
        assert_eq!(bounded_lines(&path,6,|_|Ok(())),Err("incomplete_consumed_prefix"));
        let before = source_stamp(&path).unwrap();
        bounded_lines(&path,8,|_| { std::fs::OpenOptions::new().append(true).open(&path).unwrap().write_all(b"x").unwrap(); Ok(()) }).unwrap();
        assert_ne!(source_stamp(&path).unwrap(),before);
        std::fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn codex_fallback_and_final_state_are_independently_conserved() {
        let fallback = "{\"timestamp\":\"2026-06-01T12:00:00Z\",\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"info\":{\"total_token_usage\":{\"total_tokens\":20},\"last_token_usage\":{\"input_tokens\":10,\"output_tokens\":3}}}}\n";
        let (dir,mut options,mut saved,key) = fixture(Source::Codex,&(codex(10,"2026-06-01T12:00:00Z")+fallback));
        assert_eq!(prepare(&options).unwrap().files_recovered,1);
        let current = candidate(&options); assert!(!has_unresolved(&current.cache.files[&key].fallback));
        saved.cache.files.get_mut(&key).unwrap().last_total = Some(999); save(&options,&saved); options.output = dir.join("state-mismatch");
        assert_eq!(prepare(&options).unwrap().rejected.get("parser_state_mismatch"),Some(&1));
        std::fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn existing_other_timezone_and_unsafe_addition_are_rejected() {
        let text = codex(10,"2026-06-01T12:00:00Z");
        let (dir,options,mut saved,key) = fixture(Source::Codex,&text);
        let (other,_) = replay(Source::Codex,&dir.join("synthetic.jsonl"),text.len() as u64,
            jiff::tz::TimeZone::get("America/New_York").unwrap(),&SeenSet::default()).unwrap();
        saved.cache.files.get_mut(&key).unwrap().ledger.day_buckets = other.ledger.day_buckets;
        // Same-day partial existing ownership still cannot be reassigned to UTC.
        for b in saved.cache.files.get_mut(&key).unwrap().ledger.day_buckets.values_mut() {
            for c in b.models.values_mut() { c.input -= 1; }
        }
        save(&options,&saved);
        assert_eq!(prepare(&options).unwrap().rejected.get("existing_context_mismatch"),Some(&1));
        let mut large = Ledger::default(); large.add("synthetic","model",&Counts { input:i64::MAX,..Default::default() });
        let mut small = Ledger::default(); small.add("synthetic","model",&Counts { input:1,..Default::default() });
        assert_eq!(checked_merge(&mut large,&small),Err("count_overflow"));
        std::fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn incomplete_and_oversize_consumed_lines_cannot_qualify() {
        let dir = base(); let path = dir.join("synthetic.jsonl");
        std::fs::write(&path,vec![b' ';LINE_LIMIT+1]).unwrap();
        assert_eq!(bounded_lines(&path,(LINE_LIMIT+1) as u64,|_|Ok(())),Err("line_exceeds_8_mib"));
        std::fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn pre_accounting_day_cache_recovers_without_new_null_fields() {
        let (dir,options,saved,_) = fixture(Source::Codex,&codex(10,"2026-06-01T12:00:00Z"));
        fn old_schema(value: &mut serde_json::Value) {
            match value {
                serde_json::Value::Object(map) => {
                    for key in ["tokenAccountingBasis","accountingDetailUnavailable","accountingRawEvidence"] { map.remove(key); }
                    for nested in map.values_mut() { old_schema(nested); }
                }
                serde_json::Value::Array(rows) => for row in rows { old_schema(row); }, _ => {}
            }
        }
        let mut original = serde_json::to_value(&saved).unwrap(); old_schema(&mut original);
        let bytes = serde_json::to_vec(&original).unwrap(); std::fs::write(&options.cache,&bytes).unwrap();
        let decoded = decode(&bytes).expect("pre-accounting raw cache keeps its exact typed JSON schema");
        assert_eq!(serde_json::to_value(&decoded).unwrap(),original);
        assert_eq!(prepare(&options).unwrap().files_recovered,1);
        assert_eq!(std::fs::read(&options.cache).unwrap(),bytes);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn unknown_fields_and_duplicate_keys_are_rejected_without_erasure() {
        let (dir,options,saved,_) = fixture(Source::Codex,&codex(10,"2026-06-01T12:00:00Z"));
        let mut value = serde_json::to_value(&saved).unwrap(); value["unknownFutureEvidence"] = true.into();
        assert!(matches!(decode(&serde_json::to_vec(&value).unwrap()),Err("unknown_or_noncanonical_cache_fields")));
        let original = String::from_utf8(std::fs::read(&options.cache).unwrap()).unwrap();
        let duplicate = original.replacen("\"day_version\":1", "\"day_version\":1,\"day_version\":1",1);
        assert!(matches!(decode(duplicate.as_bytes()),Err("invalid_or_duplicate_cache_key")));
        let duplicate_map = original.replacen("\"input\":8", "\"input\":8,\"input\":8",1);
        assert!(matches!(decode(duplicate_map.as_bytes()),Err("invalid_or_duplicate_cache_key")));
        std::fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn whole_prefix_fingerprint_detects_unsampled_same_size_replacement() {
        let dir = base(); let path = dir.join("synthetic.jsonl"); let mut bytes = vec![b' ';100_000];
        std::fs::write(&path,&bytes).unwrap(); let checkpoint = prefix_checkpoint(&path,bytes.len() as u64).unwrap();
        let original = prefix_fingerprint(&path,bytes.len() as u64).unwrap(); bytes[20_000] = b'x';
        std::fs::write(&path,&bytes).unwrap();
        assert_eq!(prefix_checkpoint(&path,bytes.len() as u64),Some(checkpoint));
        assert_ne!(prefix_fingerprint(&path,bytes.len() as u64).unwrap(),original);
        std::fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn legacy_floor_cannot_silently_change_aggregate_raw_history() {
        let (dir,options,mut saved,_) = fixture(Source::Codex,&codex(10,"2026-06-01T12:00:00Z"));
        let mut floor = Ledger::default(); floor.add("2026-06-01","unknown",&Counts { input:500,..Default::default() });
        saved.cache.legacy = Some(LegacyHistory { floor,original_cache:vec![1,2,3] }); save(&options,&saved);
        assert!(matches!(prepare(&options),Err("aggregate_history_floor_change")));
        assert!(!options.output.exists()); std::fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn restored_identity_set_order_is_ignored_but_duplicates_are_rejected() {
        let (dir,mut options,mut saved,_) = fixture(Source::Codex,&codex(10,"2026-06-01T12:00:00Z"));
        saved.cache.restored_codex = (0..32).map(|n| format!("synthetic-{n}.jsonl")).collect();
        save(&options,&saved);
        for n in 0..20 {
            options.output = dir.join(format!("candidate-{n}"));
            assert_eq!(prepare(&options).unwrap().files_recovered,if n == 0 { 1 } else { 0 });
            let current = candidate(&options); verify_cache_change(&saved,&current).unwrap();
            assert_eq!(current.cache.restored_codex,saved.cache.restored_codex);
            save(&options,&current);
        }
        let mut value = serde_json::to_value(&saved).unwrap();
        value["cache"]["restored_codex"] = serde_json::json!(["synthetic-a","synthetic-a"]);
        assert!(matches!(decode(&serde_json::to_vec(&value).unwrap()),Err("duplicate_restored_codex_identity")));
        std::fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn invalid_generation_or_output_reuse_does_not_write() {
        let (dir,options,_,_) = fixture(Source::Codex,&codex(10,"2026-06-01T12:00:00Z"));
        std::fs::write(dir.join("activity-test.bin"),b"different generation").unwrap();
        assert!(matches!(prepare(&options),Err("binary_source_generation_mismatch"))); assert!(!options.output.exists());
        std::fs::remove_file(dir.join("activity-test.bin")).unwrap(); prepare(&options).unwrap();
        assert!(matches!(prepare(&options),Err("output_must_not_exist"))); std::fs::remove_dir_all(dir).unwrap();
    }
}
