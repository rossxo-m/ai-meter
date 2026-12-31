//! A forked or subagent Codex log can begin with a copy of its parent's usage. That usage is
//! already counted from the parent, so only a copy that can be matched to it is left out.
use super::*;

/// Codex writes the whole copy at once when it creates the fork's log.
const COPY_SECS: f64 = 10.0;
/// Used when the parent's log is gone and the copy cannot be compared with it.
const UNCOMPARED_COPY_SECS: f64 = 2.0;

struct Fork { id: String, parent: String, created: f64, written: f64 }

pub(super) struct Usage {
    pub record: bool,
    pub total: Option<i64>,
    time: f64,
    counts: [i64; 4],
    thread: Option<String>,
}

impl Usage {
    fn same(&self, other: &Usage) -> bool {
        (self.record, self.total, self.counts) == (other.record, other.total, other.counts)
    }
}

/// The usage event on a line, whichever of the two formats it has.
pub(super) fn usage(line: &[u8]) -> Option<Usage> {
    if !codex_candidate(line) { return None; }
    let parsed: CodexLine = serde_json::from_slice(line).ok()?;
    let time = parsed.timestamp.as_deref().and_then(timestamp_secs)?;
    let payload = parsed.payload?;
    let record = parsed.kind.as_deref() == Some("token_usage_record");
    let (counted, total) = if record {
        (payload.usage?, None)
    } else if parsed.kind.as_deref() == Some("event_msg") && payload.kind.as_deref() == Some("token_count") {
        let CodexInfoValue::Usage(info) = payload.info else { return None };
        let total = info.total_token_usage?.total_tokens;
        if !valid_token_fields(&[total]) { return None; }
        (info.last_token_usage?, Some(tokens(total)))
    } else { return None };
    if !counted.valid() { return None; }
    let counts = codex_stored_counts(&counted);
    Some(Usage { record, total, time, counts: [counts.input, counts.cache_read, counts.output, counts.cache_write],
        thread: payload.thread_id.map(Cow::into_owned) })
}

/// Visits usage in order with the offset after its line, repeated totals included: a copy can start
/// at one. The visitor returns false to stop. `None` means the file could not be read.
fn each_usage(path: &Path, mut visit: impl FnMut(Usage, u64) -> bool) -> Option<()> {
    let mut position = 0u64;
    read_lines(path, 0, |line| {
        position += line.len() as u64 + 1;
        let Some(usage) = usage(line) else { return LineOutcome::Ignored };
        // `Deferred` only ends this read early; nothing is stored.
        if visit(usage, position) { LineOutcome::Accepted } else { LineOutcome::Deferred }
    }).map(|_| ())
}

/// The first line describes the log itself. Later `session_meta` lines can be copied ones.
fn declared(path: &Path) -> Option<Option<Fork>> {
    let mut first = None;
    read_lines(path, 0, |line| { first = serde_json::from_slice::<serde_json::Value>(line).ok(); LineOutcome::Deferred })?;
    Some(first.filter(|line| line["type"] == "session_meta").and_then(|line| {
        let meta = &line["payload"];
        let parent = [&meta["forked_from_id"], &meta["parent_thread_id"], &meta["source"]["subagent"]["thread_spawn"]["parent_thread_id"]]
            .into_iter().find_map(|id| id.as_str()).filter(|id| !id.is_empty())?;
        let id = meta["id"].as_str().filter(|id| *id != parent)?;
        let stamp = |value: &serde_json::Value| value.as_str().and_then(timestamp_secs);
        let written = stamp(&line["timestamp"]).or_else(|| stamp(&meta["timestamp"]))?;
        Some(Fork { id: id.into(), parent: parent.into(), created: stamp(&meta["timestamp"]).unwrap_or(written), written })
    }))
}

/// Codex log names end in the thread ID.
fn named(key: &str, thread: &str) -> bool { !thread.is_empty() && key.contains(thread) }

/// How far into the log its usage is a copy that is already counted; 0 for any other log. `None`
/// when a log needed for the comparison could not be read, so the scan retries instead of guessing.
/// A copy stays counted when neither the parent's log nor its saved totals exist: it is then the
/// only evidence of that usage.
pub(super) fn copied_prefix(path: &Path, files: &[(PathBuf, u64, SystemTime)], cache: &Cache) -> Option<u64> {
    let Some(fork) = declared(path)? else { return Some(0) };
    // Nothing to compare until the log has usage, or when its first usage is its own.
    let mut first = None;
    each_usage(path, |usage, _| { first = Some(usage); false })?;
    if first.map_or(true, |usage| usage.record && usage.thread.as_deref() == Some(fork.id.as_str())) { return Some(0); }
    let name = |path: &Path| path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    let known = |thread: &str| files.iter().any(|(path, _, _)| named(&name(path), thread))
        || cache.files.keys().chain(cache.tombstones.keys()).any(|key| named(key, thread));
    // What each parent log held when the fork was created.
    let mut parents: Vec<Vec<Usage>> = Vec::new();
    for (parent, _, _) in files.iter().filter(|(other, _, _)| other != path && named(&name(other), &fork.parent)) {
        let mut held = Vec::new();
        each_usage(parent, |usage, _| {
            let before = usage.time <= fork.created.max(fork.written);
            if before { held.push(usage); }
            before
        })?;
        parents.push(held);
    }
    let gone = parents.is_empty().then(|| cache.files.iter().chain(&cache.tombstones).filter(|(key, _)| named(key, &fork.parent))
        .map(|(_, state)| state.last_total.unwrap_or(0)).max()).flatten();
    // Every place in a parent's log where the copy could continue. It can start in the middle.
    let mut next: Vec<(usize, usize)> = parents.iter().enumerate()
        .flat_map(|(log, held)| (0..held.len()).map(move |index| (log, index))).collect();
    let mut threads: HashMap<String, bool> = HashMap::new();
    let (mut copied, mut compared, mut late) = (0u64, 0usize, false);
    each_usage(path, |usage, end| {
        if usage.record && usage.thread.as_deref() == Some(fork.id.as_str()) { return false; }
        next.retain(|&(log, index)| parents[log].get(index).is_some_and(|held| held.same(&usage)));
        for place in &mut next { place.1 += 1; }
        let foreign = usage.record && usage.thread.as_ref()
            .is_some_and(|thread| *threads.entry(thread.clone()).or_insert_with(|| known(thread)));
        let uncompared = gone.is_some_and(|total| usage.time <= fork.written + UNCOMPARED_COPY_SECS
            && usage.total.map_or(usage.record && usage.thread.is_none(), |own| own <= total));
        if next.is_empty() && !foreign && !uncompared { return false; }
        if !next.is_empty() && !foreign {
            compared += 1;
            // One equal response long after the fork was created can be a coincidence.
            if compared == 1 && usage.time > fork.written + COPY_SECS { late = true; }
        }
        if !(late && compared == 1) { copied = end; }
        true
    })?;
    Some(copied)
}

/// The last token count before `offset`, for a log whose earlier part was read in another run.
pub(super) fn last_token_count(path: &Path, offset: u64) -> Option<(f64, Counts)> {
    let start = offset.saturating_sub(256 << 10);
    let mut file = std::fs::File::open(path).ok()?;
    file.seek(SeekFrom::Start(start)).ok()?;
    let mut tail = Vec::new();
    file.take(offset - start).read_to_end(&mut tail).ok()?;
    let last = tail.rsplit(|byte| *byte == b'\n').find_map(usage).filter(|usage| !usage.record)?;
    let [input, cache_read, output, cache_write] = last.counts;
    Some((last.time, Counts { input, cache_read, output, cache_write, ..Default::default() }))
}

#[cfg(test)]
mod tests {
    use super::*;

    const PARENT: &str = "00000000-0000-7000-8000-00000000000a";
    const CHILD: &str = "00000000-0000-7000-8000-00000000000b";
    const GRANDCHILD: &str = "00000000-0000-7000-8000-00000000000c";
    const START: f64 = 1_790_000_000.0;

    /// A synthetic Codex log: usage of `input` tokens each, with a running total like Codex writes.
    #[derive(Clone)]
    struct Log { id: &'static str, lines: Vec<String>, total: i64 }

    fn line(at: f64, kind: &str, payload: serde_json::Value) -> String {
        format!("{}\n", serde_json::json!({"timestamp": crate::util::iso(at), "type": kind, "payload": payload}))
    }

    impl Log {
        fn new(id: &'static str, at: f64) -> Log {
            Log { id, total: 0, lines: vec![line(at, "session_meta", serde_json::json!({"id": id, "timestamp": crate::util::iso(at), "cwd": "/synthetic/project"})),
                line(at, "turn_context", serde_json::json!({"model": "fixture"}))] }
        }
        /// Codex rewrites the copied lines with the time of the copy.
        fn fork(&self, id: &'static str, at: f64) -> Log {
            let mut lines = vec![line(at, "session_meta", serde_json::json!({"id": id, "forked_from_id": self.id, "timestamp": crate::util::iso(at), "cwd": "/synthetic/project"}))];
            lines.extend(self.lines.iter().map(|text| {
                let mut value: serde_json::Value = serde_json::from_str(text).unwrap();
                value["timestamp"] = crate::util::iso(at + 0.2).into();
                format!("{value}\n")
            }));
            Log { id, lines, total: self.total }
        }
        fn count(mut self, at: f64, input: i64) -> Log {
            self.total += input;
            self.lines.push(line(at, "event_msg", serde_json::json!({"type": "token_count", "info": {
                "last_token_usage": {"input_tokens": input}, "total_token_usage": {"total_tokens": self.total}}})));
            self
        }
        fn record(mut self, at: f64, input: i64) -> Log {
            self.lines.push(line(at, "token_usage_record", serde_json::json!({"thread_id": self.id, "usage": {"input_tokens": input}})));
            self
        }
        /// A current response: its record, then its token count.
        fn both(self, at: f64, input: i64) -> Log { self.record(at, input).count(at, input) }
        fn path(&self, root: &Path) -> PathBuf { root.join(format!("rollout-2026-09-21T00-00-00-{}.jsonl", self.id)) }
        fn save(&self, root: &Path) { std::fs::write(self.path(root), self.lines.concat()).unwrap(); }
    }

    fn setup() -> (PathBuf, Scanner) {
        let root = std::env::temp_dir().join(format!("aimeter-fork-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&root).unwrap();
        let scan = Scanner { source: Source::Codex, roots: vec![root.clone()], cache_path: Some(root.join("cache.bin")), horizon_days: 0, background: false };
        (root, scan)
    }

    fn total(scan: &Scanner) -> i64 {
        let (ledger, stats) = scan.scan();
        assert_eq!(stats.error, None);
        let total = ledger.daily_totals().values().sum();
        assert_eq!(ledger.day_buckets.values().flat_map(|day| day.models.values()).map(Counts::total).sum::<i64>(), total);
        assert_eq!(ledger.projects.values().flat_map(|day| day.values()).sum::<i64>(), total);
        assert_eq!(scan.scan().0, ledger, "scanning again changes nothing");
        total
    }

    #[test]
    fn copied_usage_in_forks_and_nested_forks_counts_once() {
        for current in [false, true] {
            let (root, scan) = setup();
            let add = |log: Log, at: f64, input: i64| if current { log.both(at, input) } else { log.count(at, input) };
            let parent = add(add(Log::new(PARENT, START), START + 60.0, 1_000), START + 120.0, 5_000);
            let child = add(parent.fork(CHILD, START + 200.0), START + 260.0, 500);
            let grandchild = add(child.fork(GRANDCHILD, START + 300.0), START + 360.0, 70);
            // The parent goes on after the fork, once with exactly the usage the child also had.
            let parent = add(add(parent, START + 400.0, 500), START + 460.0, 9);
            for log in [&parent, &child, &grandchild] { log.save(&root); }
            assert_eq!(total(&scan), 6_000 + 509 + 500 + 70);
            add(child, START + 500.0, 30).save(&root);
            assert_eq!(total(&scan), 7_109, "a fork that grows adds only its new usage");
            std::fs::remove_dir_all(root).unwrap();
        }
    }

    #[test]
    fn a_copy_is_recognized_when_the_parent_wrote_until_it_or_it_starts_at_a_repeated_total() {
        // The parent answered between the fork's creation time and the time its first line was written.
        let (root, scan) = setup();
        let parent = Log::new(PARENT, START).count(START + 60.0, 1_000).count(START + 201.0, 5_000);
        let mut child = parent.fork(CHILD, START + 200.0);
        let (created, written) = (crate::util::iso(START + 200.0), crate::util::iso(START + 202.0));
        let mut first: serde_json::Value = serde_json::from_str(&child.lines[0]).unwrap();
        first["timestamp"] = written.into();
        first["payload"]["timestamp"] = created.into();
        child.lines[0] = format!("{first}\n");
        parent.save(&root); child.save(&root);
        assert_eq!(total(&scan), 6_000);
        std::fs::remove_dir_all(root).unwrap();
        // The copy starts at a count that only repeats the total before it.
        let (root, scan) = setup();
        let mut parent = Log::new(PARENT, START).count(START + 60.0, 1_000);
        parent.lines.push(line(START + 70.0, "event_msg", serde_json::json!({"type": "token_count", "info": {
            "last_token_usage": {"input_tokens": 1}, "total_token_usage": {"total_tokens": 1_000}}})));
        let parent = parent.count(START + 120.0, 5_000);
        let mut child = parent.fork(CHILD, START + 200.0);
        child.lines.drain(1..4);
        parent.save(&root); child.save(&root);
        assert_eq!(total(&scan), 6_000);
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn lines_written_after_the_listing_wait_for_the_next_scan() {
        let (root, scan) = setup();
        let parent = Log::new(PARENT, START).count(START + 60.0, 1_000).count(START + 120.0, 5_000);
        let child = parent.fork(CHILD, START + 200.0);
        parent.save(&root); child.save(&root);
        // The listing saw only the first copied count; the rest of the copy arrived before the read.
        let listed = child.lines[..4].concat().len() as u64;
        let files = vec![(parent.path(&root), parent.lines.concat().len() as u64, SystemTime::now()), (child.path(&root), listed, SystemTime::now())];
        let mut cache = Cache::default();
        let work = [Work { path: child.path(&root), key: "child".into(), size: listed }];
        scan.scan_codex(&work, &files, &mut cache, &mut ScanStats::default(), START + 1_000.0, &DayKeyer::default());
        assert!(cache.files["child"].offset <= listed);
        assert!(cache.files["child"].ledger.is_empty() && cache.files["child"].fallback.is_empty());
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn a_fork_read_while_its_copy_is_being_written_never_counts_the_rest_of_the_copy() {
        let (root, scan) = setup();
        let parent = Log::new(PARENT, START).count(START + 60.0, 1_000).count(START + 120.0, 5_000);
        let child = parent.fork(CHILD, START + 200.0).count(START + 260.0, 500);
        parent.save(&root);
        for kept in 1..=child.lines.len() {
            std::fs::write(child.path(&root), child.lines[..kept].concat()).unwrap();
            assert_eq!(total(&scan), if kept == child.lines.len() { 6_500 } else { 6_000 });
        }
        // A heartbeat repeats the inherited total before the fork has any usage.
        let (other, scan) = setup();
        parent.save(&other);
        let mut child = parent.fork(CHILD, START + 200.0);
        child.lines.push(parent.lines.last().unwrap().replace(&crate::util::iso(START + 120.0), &crate::util::iso(START + 230.0)));
        child.count(START + 260.0, 500).save(&other);
        assert_eq!(total(&scan), 6_500);
        for root in [root, other] { std::fs::remove_dir_all(root).unwrap(); }
    }

    #[test]
    fn a_copy_that_starts_in_the_middle_of_the_parent_is_recognized() {
        let (root, scan) = setup();
        let parent = Log::new(PARENT, START).count(START + 60.0, 1_000).count(START + 120.0, 5_000).count(START + 150.0, 40);
        let mut child = parent.fork(CHILD, START + 200.0);
        child.lines.remove(3);
        for log in [&parent, &child.count(START + 260.0, 500)] { log.save(&root); }
        assert_eq!(total(&scan), 6_540);
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn a_fork_whose_parent_log_is_gone_is_compared_with_the_saved_totals() {
        for current in [false, true] {
            let (root, scan) = setup();
            let add = |log: Log, at: f64, input: i64| if current { log.both(at, input) } else { log.count(at, input) };
            let parent = add(add(Log::new(PARENT, START), START + 60.0, 1_000), START + 120.0, 5_000);
            parent.save(&root);
            assert_eq!(total(&scan), 6_000);
            std::fs::remove_file(parent.path(&root)).unwrap();
            // Without a scan in between, the saved totals are not marked as a missing log's yet.
            if current { assert_eq!(total(&scan), 6_000); }
            add(parent.fork(CHILD, START + 200.0), START + 260.0, 500).save(&root);
            assert_eq!(total(&scan), 6_500);
            std::fs::remove_dir_all(root).unwrap();

            // Never counted anywhere: the copy is the only evidence of that usage and stays.
            let (root, scan) = setup();
            add(parent.fork(CHILD, START + 200.0), START + 260.0, 500).save(&root);
            assert_eq!(total(&scan), 6_500);
            std::fs::remove_dir_all(root).unwrap();
        }
    }

    #[test]
    fn sessions_that_only_look_like_forks_keep_all_their_usage() {
        let (root, scan) = setup();
        Log::new(PARENT, START).count(START + 60.0, 1_000).count(START + 120.0, 5_000).save(&root);
        // Declares a parent but starts from nothing, as current Codex does. Its first response has
        // the same size as the parent's first one.
        let mut child = Log::new(PARENT, START).fork(CHILD, START + 200.0);
        child.total = 0;
        child.count(START + 230.0, 1_000).count(START + 260.0, 500).save(&root);
        // Same usage, no declared parent.
        Log::new(GRANDCHILD, START + 200.0).count(START + 200.5, 1_000).count(START + 201.0, 5_000).save(&root);
        assert_eq!(total(&scan), 6_000 + 1_500 + 6_000);
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn usage_from_before_the_first_record_is_kept_and_the_boundary_response_counts_once() {
        let older = || Log::new(PARENT, START).count(START + 60.0, 3_000).count(START + 120.0, 300);
        let cases = [
            (older().both(START + 9_000.0, 40), 3_340),
            // The boundary response's token count can also come first.
            (older().count(START + 9_000.0, 40).record(START + 9_000.5, 40).both(START + 9_100.0, 7), 3_347),
            // An equal response much later is another response.
            (older().record(START + 9_000.0, 300).count(START + 9_000.0, 300), 3_600),
        ];
        for (log, expected) in cases {
            let (root, scan) = setup();
            log.save(&root);
            assert_eq!(total(&scan), expected);
            // The same log read one line at a time, as by separate runs.
            let (split, scan) = setup();
            for kept in 1..=log.lines.len() {
                std::fs::write(log.path(&split), log.lines[..kept].concat()).unwrap();
                total(&scan);
            }
            assert_eq!(total(&scan), expected);
            // Truncated and rewritten: counted from the start again.
            std::fs::write(log.path(&split), log.lines[..3].concat()).unwrap();
            assert_eq!(total(&scan), 3_000);
            log.save(&split);
            assert_eq!(total(&scan), expected);
            for root in [root, split] { std::fs::remove_dir_all(root).unwrap(); }
        }
    }

    #[test]
    fn totals_saved_by_the_previous_version_are_left_as_they_are() {
        let (root, scan) = setup();
        let log = Log::new(PARENT, START).count(START + 60.0, 3_000).both(START + 120.0, 40);
        log.save(&root);
        total(&scan);
        // That version saved the token counts beside the records and used only the records.
        let mut cache = scan.load_cache().unwrap();
        let state = cache.files.values_mut().next().unwrap();
        let whole = std::mem::take(&mut state.ledger);
        for (kind, ledger) in [("token_usage_record", &mut state.ledger), ("event_msg", &mut state.fallback)] {
            let mut alone = FileState::default();
            let mut keyer = DayKeyer::default();
            for text in log.lines.iter().filter(|text| text.contains(kind) || text.contains("session_meta") || text.contains("turn_context")) {
                codex_line(text.trim_end().as_bytes(), &mut alone, &mut keyer, f64::INFINITY, f64::INFINITY);
            }
            *ledger = alone.contribution().clone();
        }
        assert_eq!(whole.daily_totals().values().sum::<i64>(), 3_040);
        scan.save_cache(&cache, None).unwrap();
        assert_eq!(total(&scan), 40);
        log.both(START + 180.0, 5).save(&root);
        assert_eq!(total(&scan), 45, "only new usage is added");
        std::fs::remove_dir_all(root).unwrap();
    }
}
