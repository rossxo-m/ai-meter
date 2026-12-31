//! Incremental token scan of Claude Code and Codex CLI transcripts (LocalLogScanner.swift).
//! Only usage metadata (timestamp, model, token counts, message ids) is kept; never message text.
//! Each file is read once, then only from where the previous scan stopped. Lines are rejected by a
//! byte prefilter before any JSON parsing, and files are parsed in parallel on low-priority threads.

mod fork;
mod hourly_replay;
pub mod recovery;

use crate::activity::{Counts, Ledger};
use crate::util::{app_data_dir, atomic_write, claude_config_dir, codex_home, home, parse_utc_fast, parse_timestamp_str, roaming_app_data, DayKeyer};
use memchr::memmem;
use serde::{Deserialize, Serialize};
use std::borrow::Cow;
use std::collections::{BTreeSet, HashMap, HashSet};
use std::hash::{BuildHasherDefault, Hasher};
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Mutex, OnceLock};
use std::time::{Instant, SystemTime};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Source {
    Claude,
    Codex,
}

impl Source {
    pub fn id(self) -> &'static str {
        match self {
            Source::Claude => "claude",
            Source::Codex => "codex",
        }
    }

    /// `claude_dirs`: extra Claude Code config folders from settings (`claude_config_dirs`).
    pub fn default_roots(self, claude_dirs: &[String]) -> Vec<PathBuf> {
        match self {
            Source::Claude => {
                let sessions = roaming_app_data().join("Claude").join("local-agent-mode-sessions");
                claude_history_roots(&home(), claude_config_dir(), claude_dirs, Some(&sessions))
            }
            Source::Codex => {
                // The default folder first, then every other Codex sign-in folder (`.codex-*`).
                std::iter::once(codex_home()).chain(crate::codex::extra_homes())
                    .flat_map(|home| [home.join("sessions"), home.join("archived_sessions")]).collect()
            }
        }
    }
}

/// Transcript discovery is independent of sign-in state and current account identity. A signed-out
/// or same-account profile can hold unique old records; message IDs deduplicate copied transcripts.
fn claude_history_roots(home: &Path, default: PathBuf, extra: &[String], agent_sessions: Option<&Path>) -> Vec<PathBuf> {
    let mut folders: Vec<PathBuf> = std::fs::read_dir(home).into_iter().flatten().flatten()
        .filter(|entry| entry.file_name().to_string_lossy().to_lowercase().starts_with(".claude"))
        .map(|entry| entry.path()).collect();
    folders.sort();
    folders.extend(extra.iter().map(|path| path.trim()).filter(|path| !path.is_empty()).map(PathBuf::from));
    if let Some(sessions) = agent_sessions {
        folders.extend(desktop_agent_folders(sessions, 6));
    }
    claude_roots(default, std::iter::once(home.join(".claude")).chain(folders))
}

/// Claude Desktop's local agent mode gives each session its own Claude Code config folder:
/// `local-agent-mode-sessions\<id>\<id>\[agent\]local_<id>\.claude`. Those transcripts are not
/// copied to `~\.claude`. Links and junctions are not followed; the search stops at each `.claude`.
fn desktop_agent_folders(sessions: &Path, max_depth: usize) -> Vec<PathBuf> {
    let real_dir = |path: &Path| std::fs::symlink_metadata(path).map(|m| m.is_dir() && !m.file_type().is_symlink()).unwrap_or(false);
    let mut found = Vec::new();
    let mut pending = vec![(sessions.to_path_buf(), 0usize)];
    while let Some((folder, depth)) = pending.pop() {
        if depth >= max_depth {
            continue;
        }
        for entry in std::fs::read_dir(&folder).into_iter().flatten().flatten() {
            let Ok(kind) = entry.file_type() else { continue };
            if !kind.is_dir() || kind.is_symlink() {
                continue;
            }
            let child = entry.path();
            if entry.file_name() == ".claude" {
                if real_dir(&child.join("projects")) {
                    found.push(child);
                }
            } else {
                pending.push((child, depth + 1));
            }
        }
    }
    found.sort();
    found
}

/// `projects` under the default Claude Code config folder, then under each other folder (`~/.claude`,
/// which Claude Desktop's Code tab writes to whichever account it uses, and every sign-in). The
/// default comes first, spelled as before, so its files keep their cache keys (full paths). Other
/// folders count only while `projects` exists: one that goes away moves its totals to the archive
/// like a deleted transcript, and message ids keep it from counting twice if it returns.
fn claude_roots(default: PathBuf, others: impl IntoIterator<Item = PathBuf>) -> Vec<PathBuf> {
    let mut roots = vec![default.join("projects")];
    let mut dirs = vec![default];
    for dir in others {
        if dirs.iter().any(|known| crate::claude::same_folder(known, &dir)) {
            continue;
        }
        if dir.join("projects").is_dir() {
            roots.push(dir.join("projects"));
        }
        dirs.push(dir);
    }
    roots
}

/// The values are already hashes; re-hashing millions of them would only cost time.
#[derive(Default)]
struct IdentityHasher(u64);

impl Hasher for IdentityHasher {
    fn finish(&self) -> u64 {
        self.0
    }
    fn write(&mut self, bytes: &[u8]) {
        for byte in bytes {
            self.0 = (self.0 << 8) | *byte as u64;
        }
    }
    fn write_u64(&mut self, value: u64) {
        self.0 = value;
    }
}

type SeenSet = HashSet<u64, BuildHasherDefault<IdentityHasher>>;

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
struct FileState {
    offset: u64,
    ledger: Ledger,
    /// Codex `token_count` deltas, used only for older logs without per-response records.
    fallback: Ledger,
    uses_records: bool,
    model: Option<String>,
    project: Option<String>,
    last_total: Option<i64>,
    /// The latest counted `token_count`, so a first record for the same response is not added again.
    /// Never saved: the binary layout is frozen, and `last_token_count` rebuilds it after a restart.
    #[serde(skip)]
    last_count: Option<(f64, Counts)>,
}

impl FileState {
    fn contribution(&self) -> &Ledger {
        if self.uses_records || self.fallback.is_empty() {
            &self.ledger
        } else {
            &self.fallback
        }
    }
}

#[derive(Default, Serialize, Deserialize)]
struct Cache {
    version: u32,
    files: HashMap<String, FileState>,
    /// Hashes of Claude `message.id|requestId`; resumed sessions repeat earlier messages.
    seen: Vec<u64>,
    /// What deleted or replaced transcripts counted; trimmed to the horizon.
    archive: Ledger,
    /// Roots that were readable at least once. An absent, never-created archive folder is normal.
    observed_roots: Vec<String>,
    /// V5/V6 caches do not record which root held each file.
    unknown_file_roots: bool,
    /// Bounded samples of the consumed prefix detect in-place transcript replacement.
    checkpoints: HashMap<String, u64>,
    /// Pre-v10 history may overlap the rescan, so it is a floor, never an additive archive.
    legacy: Option<LegacyHistory>,
    /// Codex files absent from a complete listing retain their identity, cursor and contribution.
    /// These rows are not also merged into `archive`.
    tombstones: HashMap<String, FileState>,
    restored_codex: HashSet<String>,
    skipped_usage_lines: u64,
    /// Coverage before a failed scan or rejected usage record cannot bridge a later clean scan.
    coverage_floor: f64,
}

/// Civil-day storage is independent of the frozen parser-v10 binary family.
#[derive(Serialize, Deserialize)]
struct DayCache {
    day_version: u32,
    cache: Cache,
    source_generations: Vec<String>,
    /// Absent in caches written before 90-day hourly retention. Empty means replay has finished.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pending_hour_replay: Option<BTreeSet<u64>>,
}

/// Release the serialized buffer before callers read or preserve the legacy source.
fn read_day_cache(path: &Path) -> std::io::Result<DayCache> {
    let data = crate::util::bounded_day_read(path)?;
    serde_json::from_slice(&data)
        .map_err(|error| std::io::Error::new(std::io::ErrorKind::InvalidData, error))
}

#[derive(Deserialize)]
struct DayCacheEnvelope {
    day_version: u32,
    cache: CacheEnvelope,
    source_generations: Vec<String>,
    #[serde(default)]
    #[allow(dead_code)]
    pending_hour_replay: Option<serde::de::IgnoredAny>,
}

#[derive(Deserialize)]
#[allow(dead_code)]
struct CacheEnvelope {
    version: u32,
    files: serde::de::IgnoredAny,
    seen: serde::de::IgnoredAny,
    archive: serde::de::IgnoredAny,
    observed_roots: serde::de::IgnoredAny,
    unknown_file_roots: bool,
    checkpoints: serde::de::IgnoredAny,
    legacy: Option<serde::de::IgnoredAny>,
    tombstones: serde::de::IgnoredAny,
    restored_codex: serde::de::IgnoredAny,
    skipped_usage_lines: u64,
    coverage_floor: f64,
}

fn read_day_cache_envelope(path: &Path) -> std::io::Result<(DayCacheEnvelope, usize)> {
    let file = std::fs::File::open(path)?;
    let len = file.metadata()?.len();
    if len > crate::util::DAY_CACHE_LIMIT as u64 {
        return Err(std::io::Error::new(std::io::ErrorKind::InvalidData, "Activity file exceeds 64 MiB"));
    }
    let mut limited = file.take(crate::util::DAY_CACHE_LIMIT as u64 + 1);
    let envelope: DayCacheEnvelope = serde_json::from_reader(std::io::BufReader::with_capacity(64 << 10, &mut limited))
        .map_err(|error| std::io::Error::new(std::io::ErrorKind::InvalidData, error))?;
    if limited.limit() == 0 {
        return Err(std::io::Error::new(std::io::ErrorKind::InvalidData, "Activity file grew beyond 64 MiB"));
    }
    Ok((envelope, len as usize))
}

#[derive(Serialize, Deserialize)]
struct LegacyHistory {
    floor: Ledger,
    /// Preserve the original usage metadata, including old hashes and file contributions.
    original_cache: Vec<u8>,
}

impl Cache {
    fn contains_public_accounting(&self) -> bool {
        let marked = |ledger: &Ledger| ledger.token_accounting_basis.is_some() || ledger.accounting_raw_evidence.is_some();
        marked(&self.archive) || self.legacy.as_ref().is_some_and(|old| marked(&old.floor))
            || self.files.values().chain(self.tombstones.values()).any(|state| marked(&state.ledger) || marked(&state.fallback))
    }

    fn start_backfill(mut self, original_cache: Vec<u8>) -> Cache {
        let floor = self.ledger();
        self.legacy = Some(LegacyHistory { floor, original_cache });
        // Old hashes can outlive trimmed archive rows. Keeping them would suppress recovery;
        // retaining old contributions in the fresh archive would instead count overlap twice.
        self.files.clear();
        self.seen.clear();
        self.archive = Ledger::default();
        self.checkpoints.clear();
        self.tombstones.clear();
        self.restored_codex.clear();
        self
    }

    fn ledger(&self) -> Ledger {
        let mut ledger = self.archive.clone();
        for state in self.files.values().chain(self.tombstones.values()) { ledger.merge(state.contribution()); }
        if let Some(legacy) = &self.legacy { apply_history_floor(&mut ledger, &legacy.floor); }
        ledger
    }
}

/// Unknown overlap prevents an exact union. Keep whole daily count rows (legacy wins ties),
/// not per-field maxima that could invent a larger token total. Select one day's project
/// breakdown as a whole; summing names from overlapping histories would inflate its spread.
fn apply_history_floor(ledger: &mut Ledger, floor: &Ledger) {
    if ledger.day_buckets.is_empty() {
        for (day, projects) in &floor.projects {
            let old_total: i64 = floor.days.get(day).map(|models| models.values().map(Counts::total).sum()).unwrap_or(0);
            let fresh_total: i64 = ledger.days.get(day).map(|models| models.values().map(Counts::total).sum()).unwrap_or(0);
            if old_total > 0 && old_total >= fresh_total { ledger.projects.insert(day.clone(), projects.clone()); }
        }
        for (day, models) in &floor.days {
            let rows = ledger.days.entry(day.clone()).or_default();
            for (model, counts) in models {
                let row = rows.entry(model.clone()).or_default();
                if counts.total() >= row.total() { *row = *counts; }
            }
        }
    } else {
        // The old source may overlap recovered timestamps, but different count fields
        // cannot replace owned observations. Preserve it as separate raw evidence.
        let newer_days: std::collections::BTreeSet<_> = ledger.overlapping_legacy_days.keys()
            .chain(ledger.overlapping_legacy_projects.keys()).cloned().collect();
        for (day, models) in &floor.days {
            if !newer_days.contains(day) {
                ledger.overlapping_legacy_days.insert(day.clone(), models.clone());
            }
        }
        for (day, projects) in &floor.projects {
            if !newer_days.contains(day) {
                ledger.overlapping_legacy_projects.insert(day.clone(), projects.clone());
            }
        }
    }
    for (hour, tokens) in &floor.hours {
        let value = ledger.hours.entry(hour.clone()).or_default();
        *value = (*value).max(*tokens);
    }
    for (target, source) in [(&mut ledger.fine, &floor.fine)] {
        for (key, rows) in source {
            let target_rows = target.entry(key.clone()).or_default();
            for (name, tokens) in rows {
                let value = target_rows.entry(name.clone()).or_default();
                *value = (*value).max(*tokens);
            }
        }
    }
}

/// V9 used the same per-file state but discarded identities on archive. Retain its original
/// bytes and conservative floor while replaying available logs with the new rejection tracking.
#[derive(Serialize, Deserialize)]
struct LegacyV9Cache {
    version: u32,
    files: HashMap<String, FileState>,
    seen: Vec<u64>,
    archive: Ledger,
    observed_roots: Vec<String>,
    unknown_file_roots: bool,
    checkpoints: HashMap<String, u64>,
    legacy: Option<LegacyHistory>,
}

#[derive(Serialize, Deserialize)]
struct LegacyV8Cache {
    version: u32,
    files: HashMap<String, FileState>,
    seen: Vec<u64>,
    archive: Ledger,
    observed_roots: Vec<String>,
    unknown_file_roots: bool,
    checkpoints: HashMap<String, u64>,
}

#[derive(Serialize, Deserialize)]
struct LegacyV6Cache {
    version: u32,
    files: HashMap<String, FileState>,
    seen: Vec<u64>,
    archive: Ledger,
}

#[derive(Serialize, Deserialize)]
struct LegacyV7Cache {
    version: u32,
    files: HashMap<String, FileState>,
    seen: Vec<u64>,
    archive: Ledger,
    observed_roots: Vec<String>,
    unknown_file_roots: bool,
}

// Cache v5 used ambiguous local subday keys and had no project dimension. Keep its day
// totals and deleted-transcript archive on upgrade; recent buckets refill as new lines arrive.
#[derive(Serialize, Deserialize)]
struct LegacyLedger {
    days: std::collections::BTreeMap<String, std::collections::BTreeMap<String, Counts>>,
    hours: std::collections::BTreeMap<String, i64>,
    fine: std::collections::BTreeMap<String, std::collections::BTreeMap<String, i64>>,
}

impl From<LegacyLedger> for Ledger {
    fn from(old: LegacyLedger) -> Ledger {
        let _ = (old.hours, old.fine);
        Ledger { days: old.days, ..Default::default() }
    }
}

#[derive(Serialize, Deserialize)]
struct LegacyFileState {
    offset: u64,
    ledger: LegacyLedger,
    fallback: LegacyLedger,
    uses_records: bool,
    model: Option<String>,
    last_total: Option<i64>,
}

#[derive(Serialize, Deserialize)]
struct LegacyCache {
    version: u32,
    files: HashMap<String, LegacyFileState>,
    seen: Vec<u64>,
    archive: LegacyLedger,
}

const CACHE_VERSION: u32 = 10;

#[derive(Clone, Debug, Default, Serialize)]
pub struct ScanStats {
    pub files: usize,
    pub files_read: usize,
    pub bytes_read: u64,
    pub total_bytes: u64,
    pub seconds: f64,
    pub rebuilt: bool,
    pub error: Option<String>,
    /// Observations are available, but the previous durable cache is still authoritative.
    pub persistence_failed: bool,
    /// The cache is over its size limit, so these totals are complete but held in memory only.
    pub held_in_memory: bool,
    /// A qualification of older history that leaves current coverage complete.
    pub notice: Option<String>,
    pub skipped_usage_lines: u64,
    pub coverage_since: Option<f64>,
    pub coverage_through: Option<f64>,
    pub day_coverage: Option<DayCoverage>,
}

pub struct Scanner {
    pub source: Source,
    pub roots: Vec<PathBuf>,
    pub cache_path: Option<PathBuf>,
    /// Zero retains every available daily reading; fine/hourly buckets remain bounded.
    pub horizon_days: u64,
    /// Lower thread priority and fewer threads (the app); the CLI runs at full speed.
    pub background: bool,
}

/// A sidecar avoids changing the binary usage cache or backdating an observation claim.
#[derive(Serialize, Deserialize)]
struct CoverageCheckpoint { since: f64, through: f64 }

/// Daily proof belongs to a captured recording context, including successful empty scans.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct DayCoverage { pub context: crate::activity::DayContext, pub since: f64, pub through: f64 }
fn day_coverage_continuity() -> &'static Mutex<HashMap<PathBuf, DayCoverage>> {
    static CONTINUITY: OnceLock<Mutex<HashMap<PathBuf, DayCoverage>>> = OnceLock::new();
    CONTINUITY.get_or_init(|| Mutex::new(HashMap::new()))
}

/// Only this process's uninterrupted successful scans can extend an interval. A failed attempt
/// can occur while the filesystem refuses every invalidation write; after a restart there is
/// no durable evidence that the old checkpoint remained uninterrupted, so start a new interval.
fn coverage_continuity() -> &'static Mutex<HashSet<PathBuf>> {
    static CONTINUITY: OnceLock<Mutex<HashSet<PathBuf>>> = OnceLock::new();
    CONTINUITY.get_or_init(|| Mutex::new(HashSet::new()))
}

/// A cache over the size limit, kept by this process so its logs are not read again every scan.
struct Held { cache: Cache, pending_hour_replay: Option<BTreeSet<u64>>, retry_at: f64 }
fn held_caches() -> &'static Mutex<HashMap<PathBuf, Held>> {
    static HELD: OnceLock<Mutex<HashMap<PathBuf, Held>>> = OnceLock::new();
    HELD.get_or_init(|| Mutex::new(HashMap::new()))
}
/// Encoding a cache that was too large is repeated at most this often.
const TOO_LARGE_RETRY_SECS: f64 = 3_600.0;
const TOO_LARGE: &str = "Civil-day cache exceeds the 64 MiB limit; no history was trimmed";

#[cfg(not(test))]
fn day_cache_limit() -> usize { crate::util::DAY_CACHE_LIMIT }
#[cfg(test)]
thread_local! { static TEST_CACHE_LIMIT: std::cell::Cell<usize> = const { std::cell::Cell::new(crate::util::DAY_CACHE_LIMIT) }; }
#[cfg(test)]
fn day_cache_limit() -> usize { TEST_CACHE_LIMIT.with(|limit| limit.get()) }

/// Messages counted per day while the cache could not be saved. After a restart, logs that are
/// gone by then leave fewer messages than this, which would otherwise look like complete history.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
struct UnsavedCounts { zone: Option<String>, requests: std::collections::BTreeMap<String, i64> }

impl UnsavedCounts {
    fn of(ledger: &Ledger, zone: Option<String>) -> Self {
        Self { zone, requests: ledger.days.iter().map(|(day, models)| (day.clone(), models.values().map(|c| c.requests).sum())).collect() }
    }
    /// Another time zone moves messages between days, so then only the sum can be compared.
    fn missing_from(&self, now: &Self) -> i64 {
        if self.zone == now.zone {
            self.requests.iter().map(|(day, count)| (count - now.requests.get(day).copied().unwrap_or(0)).max(0)).sum()
        } else {
            (self.requests.values().sum::<i64>() - now.requests.values().sum::<i64>()).max(0)
        }
    }
    fn raise_to(&mut self, now: &Self) {
        if self.zone != now.zone {
            if now.requests.values().sum::<i64>() >= self.requests.values().sum::<i64>() { *self = now.clone(); }
            return;
        }
        for (day, count) in &now.requests {
            let known = self.requests.entry(day.clone()).or_default();
            *known = (*known).max(*count);
        }
    }
}

/// A transcript's listed size and modification time when its checkpoint was last confirmed.
/// While the listing still shows both, nothing has written to the file, so its prefix is not
/// re-sampled: opening every transcript twice per scan took minutes with ~14k transcripts and
/// a busy antivirus. Kept in a sidecar so the usage cache format and its migrations are
/// unchanged; a missing, stale or unreadable stamp only means the prefix is sampled as before.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
struct Stamp { offset: u64, checkpoint: u64, size: u64, modified: u64 }

#[derive(Default, Serialize, Deserialize)]
struct StampFile { version: u32, stamps: HashMap<u64, Stamp> }

const STAMP_VERSION: u32 = 1;

/// A file modified this close to its listing may be written again within the same timestamp
/// tick, leaving size and time unchanged; such files are re-sampled until they settle.
const STAMP_SETTLE: std::time::Duration = std::time::Duration::from_secs(2);

fn modified_nanos(time: SystemTime) -> u64 {
    time.duration_since(SystemTime::UNIX_EPOCH).map(|d| d.as_nanos() as u64).unwrap_or(0)
}

/// Entries the scan-time trims can remove; a change means the cache must be saved.
fn trimmable_len(ledger: &Ledger) -> usize {
    ledger.days.len() + ledger.projects.len() + ledger.hours.len() + ledger.fine.len()
}

struct Work {
    path: PathBuf,
    key: String,
    size: u64,
}

impl Scanner {
    pub fn new(source: Source, background: bool, claude_dirs: &[String]) -> Scanner {
        Scanner {
            source,
            roots: source.default_roots(claude_dirs),
            cache_path: Some(app_data_dir().join(format!("activity-{}.bin", source.id()))),
            horizon_days: 0,
            background,
        }
    }

    #[cfg(test)]
    fn load_cache(&self) -> Result<Cache, String> {
        self.read_cache().map(|(cache, _, _)| cache)
    }

    /// The cache, and whether it was upgraded and so must be saved even if the scan finds nothing.
    fn read_cache(&self) -> Result<(Cache, bool, Option<BTreeSet<u64>>), String> {
        let Some(path) = &self.cache_path else { return Ok((Cache::default(), false, None)) };
        let qualified_path = path.with_extension("day-v1.json");
        let mut saved = match read_day_cache(&qualified_path) {
            Ok(saved) => saved,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                return self.read_legacy_cache().map(|(cache, dirty)| (cache, dirty, None));
            }
            Err(_) => return Err("Civil-day cache unreadable; previous history was kept".into()),
        };
        if saved.day_version != 1 || saved.cache.version != CACHE_VERSION || saved.source_generations.len() > crate::util::DAY_SOURCE_GENERATIONS {
            return Err("Unsupported civil-day cache; previous history was kept".into());
        }
        let generation = match crate::util::day_source_generation_file(path) {
            Ok((generation, _)) => generation,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound && saved.source_generations.is_empty() => return Ok((saved.cache, false, saved.pending_hour_replay)),
            Err(_) => return Err("Legacy activity source unavailable; previous history was kept".into()),
        };
        if saved.source_generations.last() == Some(&generation) { return Ok((saved.cache, false, saved.pending_hour_replay)); }
        let original = crate::util::bounded_day_read(path)
            .map_err(|_| "Legacy activity source unavailable; previous history was kept".to_string())?;
        let (old,_) = self.read_legacy_cache()?;
        let raw = old.ledger();
        // An older writer can advance independently. Its exact original and whole raw
        // observations are a separate possible-overlap source, never an additive floor.
        saved.cache.archive.replace_overlapping_legacy_days(raw);
        crate::util::retain_day_source(path,&original,&mut saved.source_generations)?;
        Ok((saved.cache, true, saved.pending_hour_replay))
    }

    fn read_legacy_cache(&self) -> Result<(Cache, bool), String> {
        let Some(path) = &self.cache_path else { return Ok((Cache::default(), false)) };
        let data = match crate::util::bounded_day_read(path) {
            Ok(data) => data,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok((Cache::default(), true)),
            Err(_) => return Err("Activity cache unreadable; saved history is unavailable".into()),
        };
        if let Ok(old) = bincode::deserialize::<LegacyCache>(&data) {
            if old.version == 5 {
                let unknown_file_roots = !old.files.is_empty();
                return Ok((Cache {
                    version: CACHE_VERSION,
                    files: old.files.into_iter().map(|(key, state)| (key, FileState {
                        offset: state.offset, ledger: state.ledger.into(), fallback: state.fallback.into(),
                        uses_records: state.uses_records, model: state.model, project: None,
                        last_total: state.last_total, last_count: None,
                    })).collect(),
                    seen: old.seen,
                    archive: old.archive.into(),
                    observed_roots: Vec::new(),
                    unknown_file_roots,
                    checkpoints: HashMap::new(),
                    legacy: None,
                    ..Default::default()
                }.start_backfill(data), true));
            }
        }
        if let Ok(old) = bincode::deserialize::<LegacyV6Cache>(&data) {
            if old.version == 6 {
                return Ok((Cache {
                    version: CACHE_VERSION,
                    unknown_file_roots: !old.files.is_empty(),
                    files: old.files,
                    seen: old.seen,
                    archive: old.archive,
                    observed_roots: Vec::new(),
                    checkpoints: HashMap::new(),
                    legacy: None,
                    ..Default::default()
                }.start_backfill(data), true));
            }
        }
        if let Ok(old) = bincode::deserialize::<LegacyV7Cache>(&data) {
            if old.version == 7 {
                return Ok((Cache {
                    version: CACHE_VERSION,
                    files: old.files,
                    seen: old.seen,
                    archive: old.archive,
                    observed_roots: old.observed_roots,
                    unknown_file_roots: old.unknown_file_roots,
                    checkpoints: HashMap::new(),
                    legacy: None,
                    ..Default::default()
                }.start_backfill(data), true));
            }
        }
        if let Ok(old) = bincode::deserialize::<LegacyV8Cache>(&data) {
            if old.version == 8 {
                return Ok((Cache {
                    version: CACHE_VERSION,
                    files: old.files,
                    seen: old.seen,
                    archive: old.archive,
                    observed_roots: old.observed_roots,
                    unknown_file_roots: old.unknown_file_roots,
                    checkpoints: old.checkpoints,
                    legacy: None,
                    ..Default::default()
                }.start_backfill(data), true));
            }
        }
        if let Ok(old) = bincode::deserialize::<LegacyV9Cache>(&data) {
            if old.version == 9 {
                return Ok((Cache {
                    version: CACHE_VERSION, files: old.files, seen: old.seen, archive: old.archive,
                    observed_roots: old.observed_roots, unknown_file_roots: old.unknown_file_roots,
                    checkpoints: old.checkpoints, legacy: old.legacy, ..Default::default()
                }.start_backfill(data), true));
            }
        }
        if let Ok(cache) = bincode::deserialize::<Cache>(&data) {
            if cache.version == CACHE_VERSION { return Ok((cache, true)); }
        }
        Err("Activity cache invalid or unsupported; saved history is unavailable".into())
    }

    fn save_cache(&self, cache: &Cache, pending_hour_replay: Option<&BTreeSet<u64>>) -> Result<(), String> {
        let Some(path) = &self.cache_path else { return Ok(()) };
        let qualified_path = path.with_extension("day-v1.json");
        let error = || "Could not save civil-day cache; previous history was kept".to_string();
        let (mut generations, existing_len) = match read_day_cache_envelope(&qualified_path) {
            Ok((saved, len)) => (saved.source_generations, len),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => (Vec::new(), 0),
            Err(_) => return Err(error()),
        };
        let receipt = match std::fs::metadata(path) {
            Ok(_) => Some(crate::util::retain_day_source_file(path, &mut generations)?),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound && generations.is_empty() => None,
            Err(_) => return Err(error()),
        };
        // Borrow the parser state; unlike bincode this serializer retains all day metadata.
        #[derive(Serialize)]
        struct Saved<'a> {
            day_version: u32,
            cache: &'a Cache,
            source_generations: Vec<String>,
            #[serde(skip_serializing_if = "Option::is_none")]
            pending_hour_replay: Option<&'a BTreeSet<u64>>,
        }
        let estimated = existing_len.max(
            cache.files.len().saturating_mul(256)
                .saturating_add(cache.seen.len().saturating_mul(16))
                .saturating_add(1_024),
        );
        let mut data = Vec::with_capacity(estimated.saturating_add(estimated >> 3).min(crate::util::DAY_CACHE_LIMIT));
        serde_json::to_writer(&mut data, &Saved {
            day_version: 1, cache, source_generations: generations, pending_hour_replay,
        }).map_err(|_| error())?;
        if data.len() > day_cache_limit() { return Err(TOO_LARGE.into()); }
        let check: DayCacheEnvelope = serde_json::from_slice(&data).map_err(|_| error())?;
        if check.day_version != 1 || check.cache.version != CACHE_VERSION { return Err(error()); }
        drop(check);
        if let Some(backup) = receipt {
            if !crate::util::day_files_match(path, &backup).unwrap_or(false) {
                return Err("Legacy source changed during civil-day save; previous history was kept".into());
            }
        }
        atomic_write(&qualified_path,&data).map_err(|_| error())
    }

    fn stamps_path(&self) -> Option<PathBuf> {
        self.cache_path.as_ref().map(|path| path.with_extension("stamps.bin"))
    }

    fn load_stamps(&self) -> HashMap<u64, Stamp> {
        self.stamps_path().as_ref().and_then(|path| crate::util::bounded_day_read(path).ok())
            .and_then(|data| bincode::deserialize::<StampFile>(&data).ok())
            .filter(|file| file.version == STAMP_VERSION)
            .map(|file| file.stamps).unwrap_or_default()
    }

    fn save_stamps(&self, stamps: HashMap<u64, Stamp>) {
        let Some(path) = self.stamps_path() else { return };
        if let Ok(data) = bincode::serialize(&StampFile { version: STAMP_VERSION, stamps }) {
            let _ = atomic_write(&path, &data);
        }
    }

    fn list_files(&self) -> Result<(Vec<(PathBuf, u64, SystemTime)>, Vec<PathBuf>, Vec<PathBuf>), String> {
        let cutoff = (self.horizon_days > 0).then(|| SystemTime::now() - std::time::Duration::from_secs(self.horizon_days * 86_400));
        let mut files = Vec::new();
        let mut stack = Vec::new();
        let mut present_roots = Vec::new();
        let mut missing_roots = Vec::new();
        for root in &self.roots {
            match std::fs::metadata(root) {
                Ok(_) => {
                    stack.push(root.clone());
                    present_roots.push(root.clone());
                }
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => missing_roots.push(root.clone()),
                Err(_) => return Err("Log folder unreadable".into()),
            }
        }
        if stack.is_empty() { return Err("Log folder unavailable".into()); }
        while let Some(dir) = stack.pop() {
            let entries = std::fs::read_dir(&dir).map_err(|_| "Log folder unreadable".to_string())?;
            for entry in entries {
                let entry = entry.map_err(|_| "Log folder listing incomplete".to_string())?;
                let kind = entry.file_type().map_err(|_| "Log file type unreadable".to_string())?;
                let path = entry.path();
                if kind.is_dir() {
                    stack.push(path);
                } else if kind.is_file() && path.extension().map(|e| e == "jsonl").unwrap_or(false) {
                    let meta = entry.metadata().map_err(|_| "Log file metadata unreadable".to_string())?;
                    let modified = meta.modified().unwrap_or(SystemTime::UNIX_EPOCH);
                    if cutoff.map_or(true, |cutoff| modified >= cutoff) {
                        files.push((path, meta.len(), modified));
                    }
                }
            }
        }
        // Oldest first, so a message repeated by a resumed session counts where it first appeared.
        files.sort_by(|a, b| a.2.cmp(&b.2).then_with(|| a.0.cmp(&b.0)));
        Ok((files, present_roots, missing_roots))
    }

    /// Codex moves finished sessions from `sessions\` to `archived_sessions\` under the same name;
    /// keying by name keeps a move from being read (and counted) twice.
    fn cache_key(&self, path: &Path) -> String {
        match self.source {
            Source::Codex => path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default(),
            Source::Claude => path.to_string_lossy().into_owned(),
        }
    }

    pub fn scan(&self) -> (Ledger, ScanStats) {
        let (raw, mut stats) = self.scan_raw();
        if self.source != Source::Codex { return (raw, stats); }
        let ledger = raw.codex_accounting_projection();
        if ledger.accounting_detail_unavailable == Some(true) {
            let reason = if ledger.token_accounting_basis.as_deref() == Some("codex-accounting-unknown") {
                "Codex accounting is inconsistent; original observations are retained separately"
            } else { "Codex cache-write duplication corrected; project and time detail is unknown because retained write allocation is unavailable" };
            stats.error = Some(match stats.error { Some(error) => format!("{error}; {reason}"), None => reason.into() });
            stats.coverage_since = None; stats.coverage_through = None;
            if ledger.token_accounting_basis.as_deref() == Some("codex-accounting-unknown") { stats.day_coverage = None; }
        }
        (ledger, stats)
    }

    fn scan_raw(&self) -> (Ledger, ScanStats) {
        let started = Instant::now();
        let now = crate::util::now_secs();
        let day_context = DayKeyer::default();
        let held = self.cache_path.as_ref().and_then(|path| held_caches().lock().unwrap().remove(path));
        let held_until = held.as_ref().map(|held| held.retry_at);
        let (mut cache, mut dirty, mut pending_hour_replay) = match held {
            Some(held) => (held.cache, true, held.pending_hour_replay),
            None => match self.read_cache() {
                Ok(loaded) => loaded,
                Err(error) => {
                    self.invalidate_coverage();
                    return (Ledger::default(), ScanStats { error: Some(error), seconds: started.elapsed().as_secs_f64(), ..Default::default() });
                }
            },
        };

        if self.source == Source::Codex && cache.contains_public_accounting() {
            return (cache.ledger().unknown_codex_accounting(), ScanStats {
                error: Some("Codex cache accounting basis is unsupported; original cache is preserved without appending".into()), ..Default::default()
            });
        }
        dirty |= self.preserve_original(&mut cache);
        let listed_at = SystemTime::now();
        let (mut files, present_roots, missing_roots) = match self.list_files() {
            Ok(files) => files,
            Err(error) => {
                self.invalidate_coverage();
                let mut ledger = cache.ledger();
                ledger.trim_recent(&crate::util::utc_hour_key(now - crate::activity::HOUR_DAYS as f64 * 86_400.0),
                    &crate::util::utc_fine_key(now - crate::activity::FINE_HOURS * 3_600.0));
                if let Some(retry_at) = held_until { self.hold(cache, pending_hour_replay, retry_at); }
                return (ledger, ScanStats { error: Some(error), held_in_memory: held_until.is_some(), seconds: started.elapsed().as_secs_f64(), ..Default::default() });
            }
        };
        let missing_root = !missing_roots.is_empty() &&
            (cache.unknown_file_roots || missing_roots.iter().any(|root| cache.observed_roots.contains(&root.to_string_lossy().into_owned())));
        let mut stats = ScanStats { files: files.len(), total_bytes: files.iter().map(|f| f.1).sum(), ..Default::default() };
        if missing_root {
            stats.error = Some("Some log folders are unavailable; activity coverage is partial".into());
        }
        if cache.version != CACHE_VERSION {
            stats.rebuilt = true;
            dirty = true;
            cache = Cache { version: CACHE_VERSION, ..Default::default() };
        }
        if missing_roots.is_empty() && cache.unknown_file_roots {
            cache.unknown_file_roots = false;
            dirty = true;
        }
        for root in present_roots {
            let root = root.to_string_lossy().into_owned();
            if !cache.observed_roots.contains(&root) {
                cache.observed_roots.push(root);
                dirty = true;
            }
        }
        if pending_hour_replay.is_none() {
            pending_hour_replay = Some(hourly_replay::pending(&cache, now));
            dirty = true;
        }
        let mut stamps = self.load_stamps();
        let mut stamps_dirty = false;
        // With name keys, a session present in both folders is read once (the newer copy).
        let raw_keys: Vec<String> = files.iter().map(|(path, _, _)| self.cache_key(path)).collect();
        let mut keep = vec![false; files.len()];
        let mut seen_keys: HashSet<&str> = HashSet::with_capacity(files.len());
        for i in (0..raw_keys.len()).rev() {
            if seen_keys.insert(raw_keys[i].as_str()) {
                keep[i] = true;
            }
        }
        drop(seen_keys);
        let mut keep_iter = keep.iter().copied();
        files.retain(|_| keep_iter.next().unwrap_or(false));
        let keyed_files: Vec<(String, u64)> = raw_keys.into_iter().zip(keep)
            .filter_map(|(key, kept)| kept.then(|| { let id = stable_hash(&key); (key, id) }))
            .collect();
        let mut work: Vec<Work> = Vec::new();
        let mut quarantined = HashSet::new();
        let mut replaced_codex = false;
        for ((path, size, modified), (key_ref, key_id)) in files.iter().zip(&keyed_files) {
            let key = key_ref.as_str();
            if let Some(old) = cache.tombstones.get(key) {
                let proven = old.offset == 0 || (*size >= old.offset && cache.checkpoints.get(key)
                    .is_some_and(|saved| prefix_checkpoint(path, old.offset) == Some(*saved)));
                if !proven {
                    stats.error = Some("A restored Codex log prefix changed or could not be verified; retained history is partial".into());
                    continue;
                }
                let state = cache.tombstones.remove(key).expect("checked tombstone");
                cache.files.insert(key_ref.clone(), state);
                cache.restored_codex.insert(key_ref.clone());
                stamps_dirty |= stamps.remove(key_id).is_some();
                dirty = true;
            }
            if let Some(offset) = cache.files.get(key).map(|state| state.offset) {
                let replaced = if *size < offset {
                    true
                } else if let Some(previous) = cache.checkpoints.get(key) {
                    let unchanged = Stamp { offset, checkpoint: *previous, size: *size, modified: modified_nanos(*modified) };
                    if stamps.get(key_id) == Some(&unchanged) {
                        false
                    } else {
                        match prefix_checkpoint(path, offset) {
                            Some(current) => current != *previous,
                            None => {
                                stats.error = Some("A log checkpoint could not be read; activity coverage is partial".into());
                                quarantined.insert(key_ref.clone());
                                continue;
                            }
                        }
                    }
                } else {
                    false
                };
                if replaced && cache.restored_codex.contains(key) {
                    stats.error = Some("A restored Codex log prefix changed; retained history is partial".into());
                    quarantined.insert(key_ref.clone());
                    continue;
                }
                if replaced {
                    // A replaced or truncated file starts over. Claude retains prior usage as
                    // historical and its global message IDs prevent duplicate resumed sessions.
                    cache.checkpoints.remove(key);
                    stamps_dirty |= stamps.remove(key_id).is_some();
                    let old = cache.files.remove(key).unwrap_or_default();
                    if self.source == Source::Claude { cache.archive.merge(old.contribution()); }
                    if self.source == Source::Codex { replaced_codex = true; }
                    dirty = true;
                }
            }
            let offset = cache.files.get(key).map(|s| s.offset).unwrap_or(0);
            if *size > offset {
                work.push(Work { path: path.clone(), key: key_ref.clone(), size: *size });
            }
        }
        stats.files_read = work.len();
        let present: HashSet<&str> = keyed_files.iter().map(|(k, _)| k.as_str()).collect();
        // A file ending in an unfinished line is read every scan but changes nothing until it ends.
        let offsets_before: Vec<Option<u64>> = work.iter().map(|w| cache.files.get(&w.key).map(|s| s.offset)).collect();
        let skipped_before = cache.skipped_usage_lines;
        let mut replay = hourly_replay::ReplayResult::default();
        if let Some(pending) = &mut pending_hour_replay {
            replay = self.replay_hours(&mut cache, pending, &files, &quarantined, now, &day_context);
            dirty |= replay.changed;
            stats.bytes_read += replay.bytes;
        }
        match self.source {
            Source::Codex => self.scan_codex(&work, &files, &mut cache, &mut stats, now, &day_context),
            Source::Claude => self.scan_claude(&work, &mut cache, &mut stats, now, &day_context),
        }
        dirty |= work.iter().zip(&offsets_before).any(|(w, before)| cache.files.get(&w.key).map(|s| s.offset) != *before);
        for ((path, size, modified), (key_ref, id)) in files.iter().zip(&keyed_files) {
            let key = key_ref.as_str();
            if quarantined.contains(key) { continue; }
            if let Some(offset) = cache.files.get(key).map(|state| state.offset) {
                if offset == 0 { continue; }
                let modified_ns = modified_nanos(*modified);
                let confirmed = stamps.get(id).is_some_and(|stamp| stamp.offset == offset && stamp.size == *size
                    && stamp.modified == modified_ns && cache.checkpoints.get(key) == Some(&stamp.checkpoint));
                if confirmed { continue; }
                if let Some(checkpoint) = prefix_checkpoint(path, offset) {
                    if cache.checkpoints.insert(key_ref.clone(), checkpoint) != Some(checkpoint) { dirty = true; }
                    if modified_ns > 0 && modified.checked_add(STAMP_SETTLE).is_some_and(|settled| settled <= listed_at) {
                        let next_stamp = Stamp { offset, checkpoint, size: *size, modified: modified_ns };
                        if stamps.insert(*id, next_stamp) != Some(next_stamp) { stamps_dirty = true; }
                    } else {
                        stamps_dirty |= stamps.remove(id).is_some();
                    }
                } else {
                    stamps_dirty |= stamps.remove(id).is_some();
                    stats.error = Some("A log checkpoint could not be read; activity coverage is partial".into());
                }
            }
        }
        // Claude Code deletes old transcripts; what they counted moves to the archive.
        // A missing root can contain any cached file. Wait for a complete listing before
        // treating absent files as deleted; otherwise their archived counts double on return.
        let gone: Vec<String> = if missing_root { Vec::new() } else {
            cache.files.keys().filter(|k| !present.contains(k.as_str())).cloned().collect()
        };
        for key in gone {
            if let Some(state) = cache.files.remove(&key) {
                if self.source == Source::Codex {
                    cache.tombstones.insert(key, state);
                } else {
                    cache.checkpoints.remove(&key);
                    cache.archive.merge(state.contribution());
                }
                dirty = true;
            }
        }
        let first_day = if self.horizon_days == 0 { "0000-01-01".to_string() }
            else { crate::util::day_key(crate::util::midnight_days_before(now, self.horizon_days as i64)) };
        let first_hour = crate::util::utc_hour_key(now - crate::activity::HOUR_DAYS as f64 * 86_400.0);
        let first_fine = crate::util::utc_fine_key(now - crate::activity::FINE_HOURS * 3_600.0);
        let trimmable = |cache: &Cache| trimmable_len(&cache.archive)
            + cache.legacy.as_ref().map_or(0, |legacy| trimmable_len(&legacy.floor))
            + cache.files.values().chain(cache.tombstones.values()).map(|state| trimmable_len(&state.ledger) + trimmable_len(&state.fallback)).sum::<usize>();
        let before_trim = trimmable(&cache);
        cache.archive.trim(&first_day, &first_hour);
        cache.archive.trim_recent(&first_hour, &first_fine);
        if let Some(legacy) = &mut cache.legacy {
            legacy.floor.trim_recent(&first_hour, &first_fine);
        }
        // Recent buckets age out of every file's state too, so the cache stays small.
        for state in cache.files.values_mut().chain(cache.tombstones.values_mut()) {
            if !state.ledger.hours.is_empty() || !state.ledger.fine.is_empty() {
                state.ledger.trim_recent(&first_hour, &first_fine);
            }
            if !state.fallback.hours.is_empty() || !state.fallback.fine.is_empty() {
                state.fallback.trim_recent(&first_hour, &first_fine);
            }
        }
        let newly_skipped = cache.skipped_usage_lines > skipped_before;
        if stats.error.is_some() || newly_skipped || (dirty && cache.legacy.is_some() && cache.coverage_floor == 0.0) {
            // Moving the floor rewrites the whole cache. A persistent error would do that every
            // scan, so move it only when this scan ends an interval or no floor exists yet.
            if self.invalidate_coverage() || cache.coverage_floor == 0.0 {
                cache.coverage_floor = now;
                dirty = true;
            }
        }
        // Rewriting a multi-megabyte cache when no transcript changed only costs disk writes.
        let mut hold_until = None;
        if dirty || trimmable(&cache) != before_trim {
            let waiting = held_until.filter(|at| now < *at && at - now <= TOO_LARGE_RETRY_SECS);
            let saved = if waiting.is_some() { Err(TOO_LARGE.to_string()) } else { self.save_cache(&cache, pending_hour_replay.as_ref()) };
            if let Err(error) = saved {
                stats.persistence_failed = true;
                // A held cache is newer than the file, so keep it whatever made this save fail.
                if error == TOO_LARGE || held_until.is_some() {
                    stats.held_in_memory = self.cache_path.is_some();
                    hold_until = Some(waiting.unwrap_or(now + TOO_LARGE_RETRY_SECS));
                }
                stats.error = Some(error);
                // A failed durable checkpoint must never leave an older clean interval joinable.
                self.invalidate_coverage();
            }
        }
        if !stamps.is_empty() {
            let before_retain = stamps.len();
            if missing_root {
                let stamp_ids: HashSet<u64> = cache.files.keys().map(|key| stable_hash(key)).collect();
                stamps.retain(|id, _| stamp_ids.contains(id));
            } else {
                let stamp_ids: SeenSet = keyed_files.iter()
                    .filter(|(k, _)| cache.files.contains_key(k.as_str()))
                    .map(|(_, id)| *id)
                    .collect();
                stamps.retain(|id, _| stamp_ids.contains(id));
            }
            if stamps.len() != before_retain { stamps_dirty = true; }
        }
        if !stats.persistence_failed && stamps_dirty {
            self.save_stamps(stamps);
        }
        let mut ledger = cache.ledger();
        // A replaced Codex log is counted again from its start, so an older note no longer applies.
        if replaced_codex {
            if let Some(path) = &self.cache_path { let _ = std::fs::remove_file(path.with_extension("unsaved.json")); }
        }
        let unsaved_missing = self.check_unsaved(&ledger, day_context.context().map(|context| context.time_zone), &stats);
        ledger.trim(&first_day, &first_hour);
        ledger.trim_recent(&first_hour, &first_fine);
        stats.seconds = started.elapsed().as_secs_f64();
        if stats.error.is_none() && !newly_skipped {
            match self.certify_scan(now, cache.coverage_floor) {
                Ok(since) => {
                    stats.coverage_since = Some(since); stats.coverage_through = Some(now);
                    stats.day_coverage = self.certify_day_scan(now, since, day_context.context());
                }
                Err(error) => stats.error = Some(error),
            }
        }
        stats.skipped_usage_lines = cache.skipped_usage_lines;
        if cache.skipped_usage_lines > 0 && stats.error.is_none() {
            stats.error = Some(format!("{} usage log line(s) skipped; retained history is incomplete", cache.skipped_usage_lines));
        }
        if unsaved_missing > 0 && !stats.persistence_failed {
            let lost = format!("{unsaved_missing} usage message(s) could not be saved before a restart and their logs are gone; retained history is incomplete");
            stats.error = Some(stats.error.map_or_else(|| lost.clone(), |error| format!("{error}; {lost}")));
        }
        if cache.legacy.is_some() {
            stats.notice = Some("History from before the cache upgrade is kept as a conservative floor".into());
        }
        if !day_context.qualified() {
            stats.notice = Some("Recording timezone unavailable; raw usage and UTC detail retained without dated certification".into());
        }
        if replay.unavailable || pending_hour_replay.as_ref().is_some_and(|pending| !pending.is_empty()) {
            let notice = "Older hourly detail is partial where transcript replay is pending or unavailable";
            stats.notice = Some(stats.notice.map_or_else(|| notice.into(), |previous| format!("{previous}; {notice}")));
        }
        if let Some(retry_at) = hold_until { self.hold(cache, pending_hour_replay, retry_at); }
        (ledger, stats)
    }

    fn hold(&self, cache: Cache, pending_hour_replay: Option<BTreeSet<u64>>, retry_at: f64) {
        let Some(path) = &self.cache_path else { return };
        held_caches().lock().unwrap().insert(path.clone(), Held { cache, pending_hour_replay, retry_at });
    }

    /// Notes what only memory holds, and returns how many messages an earlier run held that are
    /// not in this scan. The note is removed once a saved cache contains all of them.
    fn check_unsaved(&self, ledger: &Ledger, zone: Option<String>, stats: &ScanStats) -> i64 {
        let Some(path) = self.cache_path.as_ref().map(|path| path.with_extension("unsaved.json")) else { return 0 };
        let known: Option<UnsavedCounts> = std::fs::read(&path).ok().and_then(|data| serde_json::from_slice(&data).ok());
        if known.is_none() && !stats.held_in_memory { return 0; }
        let current = UnsavedCounts::of(ledger, zone);
        let missing = known.as_ref().map_or(0, |known| known.missing_from(&current));
        if stats.held_in_memory {
            let mut next = known.clone().unwrap_or_else(|| current.clone());
            next.raise_to(&current);
            if known.as_ref() != Some(&next) {
                if let Ok(data) = serde_json::to_vec(&next) { let _ = atomic_write(&path, &data); }
            }
        } else if missing == 0 && !stats.persistence_failed {
            let _ = std::fs::remove_file(&path);
        }
        missing
    }

    /// The pre-upgrade cache is kept once, byte for byte, beside the cache rather than inside every
    /// save. Without a verified copy on disk the bytes stay embedded instead of being lost.
    fn preserve_original(&self, cache: &mut Cache) -> bool {
        let (Some(path), Some(legacy)) = (&self.cache_path, cache.legacy.as_mut()) else { return false };
        if legacy.original_cache.is_empty() { return false; }
        let version = legacy.original_cache.get(..4).map_or(0, |b| u32::from_le_bytes([b[0], b[1], b[2], b[3]]));
        let sidecar = path.with_extension(format!("v{version}.bin"));
        let kept = match std::fs::read(&sidecar) {
            Ok(existing) => existing == legacy.original_cache,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => atomic_write(&sidecar, &legacy.original_cache).is_ok(),
            Err(_) => false,
        };
        if kept { legacy.original_cache = Vec::new(); }
        kept
    }

    /// Returns whether a coverage interval was still open, in this process or on disk.
    fn invalidate_coverage(&self) -> bool {
        let Some(path) = self.cache_path.as_ref().map(|path| path.with_extension("coverage.json")) else { return false };
        day_coverage_continuity().lock().unwrap().remove(&path);
        let open = coverage_continuity().lock().unwrap().remove(&path);
        // Removal is best effort; the in-process guard also rejects an undeletable checkpoint.
        std::fs::remove_file(path).is_ok() || open
    }

    fn certify_day_scan(&self, now: f64, utc_since: f64, context: Option<crate::activity::DayContext>) -> Option<DayCoverage> {
        let path = self.cache_path.as_ref()?.with_extension("coverage.json");
        let mut continuity = day_coverage_continuity().lock().unwrap();
        let Some(context) = context else { continuity.remove(&path); return None; };
        let since = continuity.get(&path).filter(|prior| prior.context == context
            && prior.through <= now && now - prior.through <= 900.0)
            .map(|prior| prior.since.max(utc_since)).unwrap_or(now);
        let proof = DayCoverage { context, since, through: now };
        continuity.insert(path, proof.clone());
        Some(proof)
    }

    fn certify_scan(&self, now: f64, floor: f64) -> Result<f64, String> {
        let Some(path) = self.cache_path.as_ref().map(|path| path.with_extension("coverage.json")) else { return Ok(now) };
        let uninterrupted = coverage_continuity().lock().unwrap().contains(&path);
        let previous: Option<CoverageCheckpoint> = uninterrupted.then(|| std::fs::read(&path).ok())
            .flatten().and_then(|data| serde_json::from_slice(&data).ok());
        // A long offline gap or a known failed interval cannot prove that transcripts were not lost.
        let since = previous.filter(|entry| entry.since >= floor && entry.since <= entry.through && entry.through <= now && now - entry.through <= 900.0)
            .map(|entry| entry.since).unwrap_or(now);
        let error = || "Could not save activity coverage checkpoint; coverage is unavailable".to_string();
        let data = serde_json::to_vec(&CoverageCheckpoint { since, through: now }).map_err(|_| error())?;
        if atomic_write(&path, &data).is_err() {
            self.invalidate_coverage();
            return Err(error());
        }
        coverage_continuity().lock().unwrap().insert(path);
        Ok(since)
    }

    fn threads(&self) -> usize {
        let available = std::thread::available_parallelism().map(|n| n.get()).unwrap_or(4);
        if self.background {
            (available / 4).clamp(1, 4)
        } else {
            available.clamp(1, 12)
        }
    }

    /// Runs `job` over `items` on a small pool; results keep the input order.
    fn parallel<T: Sync, R: Send>(&self, items: &[T], job: impl Fn(&T) -> R + Sync) -> Vec<R> {
        let next = AtomicUsize::new(0);
        let results: Mutex<Vec<Option<R>>> = Mutex::new((0..items.len()).map(|_| None).collect());
        let background = self.background;
        std::thread::scope(|scope| {
            for _ in 0..self.threads().min(items.len().max(1)) {
                scope.spawn(|| {
                    if background {
                        crate::win::lower_thread_priority();
                    }
                    loop {
                        let index = next.fetch_add(1, Ordering::Relaxed);
                        if index >= items.len() {
                            break;
                        }
                        let result = job(&items[index]);
                        results.lock().unwrap()[index] = Some(result);
                    }
                });
            }
        });
        results.into_inner().unwrap().into_iter().map(|r| r.expect("every item processed")).collect()
    }

    fn scan_codex(&self, work: &[Work], files: &[(PathBuf, u64, SystemTime)], cache: &mut Cache, stats: &mut ScanStats, now: f64, context: &DayKeyer) {
        if work.is_empty() { return; }
        let pairs: Vec<(&Work, Option<&FileState>)> = work.iter().map(|w| (w, cache.files.get(&w.key))).collect();
        let hours_since = now - crate::activity::HOUR_DAYS as f64 * 86_400.0;
        let fine_since = now - crate::activity::FINE_HOURS * 3_600.0;
        let known: &Cache = cache;
        let results = self.parallel(&pairs, |(item, existing)| {
            let mut state = existing.cloned().unwrap_or_default();
            let mut keyer = context.clone();
            // Until a log has usage of its own it can still be inside the copy a fork starts with.
            let copied = if state.ledger.is_empty() && state.fallback.is_empty() { fork::copied_prefix(&item.path, files, known) } else { Some(0) };
            let Some(copied) = copied else { return (item.key.clone(), state, None) };
            if !state.uses_records && !state.fallback.is_empty() && state.last_count.is_none() {
                state.last_count = fork::last_token_count(&item.path, state.offset);
            }
            let mut position = state.offset;
            // Codex may still be writing a fork's copy: `copied` covers only what was there before this read.
            let read = read_lines_through(&item.path, state.offset, item.size, |line| {
                let start = position;
                position += line.len() as u64 + 1;
                if start < copied {
                    if let Some(usage) = fork::usage(line) {
                        // The next event can repeat the inherited total without any new usage.
                        if !usage.record { state.last_total = usage.total; }
                        return LineOutcome::Ignored;
                    }
                }
                codex_line(line, &mut state, &mut keyer, hours_since, fine_since)
            });
            if let Some(progress) = &read {
                state.offset = progress.offset;
            }
            (item.key.clone(), state, read)
        });
        for ((key, state, read), item) in results.into_iter().zip(work) {
            let Some(progress) = read else { stats.error = Some("A log file could not be read completely".into()); continue };
            cache.skipped_usage_lines += progress.skipped;
            if progress.deferred { stats.error = Some("Future usage records are deferred; activity coverage is partial".into()); }
            stats.bytes_read += state.offset.saturating_sub(cache.files.get(&key).map(|s| s.offset).unwrap_or(0)).min(item.size);
            cache.files.insert(key, state);
        }
    }

    fn scan_claude(&self, work: &[Work], cache: &mut Cache, stats: &mut ScanStats, now: f64, context: &DayKeyer) {
        if work.is_empty() { return; }
        let hours_since = now - crate::activity::HOUR_DAYS as f64 * 86_400.0;
        let fine_since = now - crate::activity::FINE_HOURS * 3_600.0;
        let mut seen: SeenSet = cache.seen.drain(..).collect();
        // Parse in parallel batches, then apply records in file order so deduplication matches a
        // sequential scan exactly.
        for batch in work.chunks(96) {
            let offsets: Vec<u64> = batch.iter().map(|w| cache.files.get(&w.key).map(|s| s.offset).unwrap_or(0)).collect();
            let pairs: Vec<(&Work, u64)> = batch.iter().zip(offsets).collect();
            let parsed = self.parallel(&pairs, |(item, offset)| {
                let mut records = ClaudeRecords::default();
                let mut keyer = context.clone();
                let end = read_lines(&item.path, *offset, |line| claude_line(line, &mut records, &mut keyer, hours_since, fine_since));
                (end, records)
            });
            for ((item, offset), (end, records)) in pairs.iter().zip(parsed) {
                let Some(progress) = end else { stats.error = Some("A log file could not be read completely".into()); continue };
                let end = progress.offset;
                cache.skipped_usage_lines += progress.skipped;
                if progress.deferred { stats.error = Some("Future usage records are deferred; activity coverage is partial".into()); }
                let state = cache.files.entry(item.key.clone()).or_default();
                for record in records.items {
                    if record.hash != 0 && !seen.insert(record.hash) {
                        continue;
                    }
                    if record.bucket != u32::MAX {
                        let (ref id, ref bucket) = records.buckets[record.bucket as usize];
                        state.ledger.add_owned_ref(id, bucket, &records.models[record.model as usize], &record.counts,
                            (record.project != u32::MAX).then(|| records.projects[record.project as usize].as_str()));
                    } else {
                        let day = &records.days[record.day as usize];
                        if !state.ledger.legacy_day_labels.contains(day.as_str()) {
                            state.ledger.legacy_day_labels.insert(day.clone());
                        }
                    }
                    state.ledger.add(&records.days[record.day as usize], &records.models[record.model as usize], &record.counts);
                    if record.project != u32::MAX {
                        state.ledger.add_project(&records.days[record.day as usize], &records.projects[record.project as usize], record.counts.total());
                    }
                    if record.hour != u32::MAX {
                        state.ledger.add_hour(&records.hours[record.hour as usize], record.counts.total());
                    }
                    if record.fine != u32::MAX {
                        state.ledger.add_fine(&records.fines[record.fine as usize], &records.models[record.model as usize], record.counts.total());
                    }
                }
                state.offset = end;
                stats.bytes_read += end.saturating_sub(*offset);
            }
        }
        cache.seen = seen.into_iter().collect();
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum LineOutcome { Ignored, Accepted, Rejected, Deferred }

struct ReadProgress { offset: u64, skipped: u64, deferred: bool }

/// Malformed recognizable usage advances once and persists a rejection count. Unfinished or
/// future records stay before the cursor for a later retry. Failed I/O commits neither records
/// nor rejected-line counts from this file.
fn read_lines(path: &Path, offset: u64, each: impl FnMut(&[u8]) -> LineOutcome) -> Option<ReadProgress> {
    read_lines_through(path, offset, u64::MAX, each)
}

/// Lines appended after `limit` was measured wait for the next scan.
fn read_lines_through(path: &Path, offset: u64, limit: u64, mut each: impl FnMut(&[u8]) -> LineOutcome) -> Option<ReadProgress> {
    let mut file = std::fs::File::open(path).ok()?;
    let remaining = file.metadata().ok().map_or(64 << 10, |m| m.len().saturating_sub(offset));
    file.seek(SeekFrom::Start(offset)).ok()?;
    let mut file = file.take(limit.saturating_sub(offset));
    let mut progress = ReadProgress { offset, skipped: 0, deferred: false };
    let chunk_len = (remaining as usize).clamp(4 << 10, 64 << 10);
    let mut buffer: Vec<u8> = Vec::new();
    let mut chunk = vec![0u8; chunk_len];
    loop {
        let count = match file.read(&mut chunk) {
            Ok(0) => break,
            Ok(n) => n,
            Err(ref e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(_) => return None,
        };
        if buffer.is_empty() {
            let data = &chunk[..count];
            let mut start = 0;
            for newline in memchr::memchr_iter(b'\n', data) {
                match each(&data[start..newline]) {
                    LineOutcome::Rejected => progress.skipped += 1,
                    LineOutcome::Deferred => {
                        progress.offset += start as u64;
                        progress.deferred = true;
                        return Some(progress);
                    }
                    _ => {},
                }
                start = newline + 1;
            }
            progress.offset += start as u64;
            if start < count {
                buffer.extend_from_slice(&data[start..]);
            }
        } else {
            buffer.extend_from_slice(&chunk[..count]);
            let mut start = 0;
            for newline in memchr::memchr_iter(b'\n', &buffer) {
                match each(&buffer[start..newline]) {
                    LineOutcome::Rejected => progress.skipped += 1,
                    LineOutcome::Deferred => {
                        progress.offset += start as u64;
                        progress.deferred = true;
                        return Some(progress);
                    }
                    _ => {},
                }
                start = newline + 1;
            }
            progress.offset += start as u64;
            buffer.drain(..start);
        }
    }
    Some(progress)
}

/// Samples at most 12 KiB of bytes already counted. Appends leave the checkpoint unchanged;
/// an in-place rewrite usually changes it even when the file length stays the same.
fn prefix_checkpoint(path: &Path, offset: u64) -> Option<u64> {
    if offset == 0 { return None; }
    let mut file = std::fs::File::open(path).ok()?;
    let mut hash = 0xcbf2_9ce4_8422_2325u64;
    let mut sample = [0u8; 4_096];
    for start in [0, (offset / 2).saturating_sub(2_048), offset.saturating_sub(4_096)] {
        let size = (offset - start).min(4_096) as usize;
        file.seek(SeekFrom::Start(start)).ok()?;
        file.read_exact(&mut sample[..size]).ok()?;
        for &byte in &sample[..size] {
            hash = (hash ^ u64::from(byte)).wrapping_mul(0x0000_0100_0000_01b3);
        }
    }
    Some(hash)
}

// MARK: Claude

#[derive(Default)]
struct ClaudeRecords {
    items: Vec<ClaudeRecord>,
    days: Vec<String>,
    models: Vec<String>,
    hours: Vec<String>,
    fines: Vec<String>,
    projects: Vec<String>,
    buckets: Vec<(String, crate::activity::DayBucket)>,
}

struct ClaudeRecord {
    /// FNV-1a of `message.id|requestId`, or 0 without a message id (never deduplicated).
    hash: u64,
    day: u32,
    model: u32,
    /// Index into `hours`, or u32::MAX when older than the hour horizon.
    hour: u32,
    /// Index into `fines` (5-minute buckets), or u32::MAX when older than 48 hours.
    fine: u32,
    project: u32,
    counts: Counts,
    /// Index into `buckets`, or u32::MAX when recording timezone is unqualified.
    bucket: u32,
}

impl ClaudeRecords {
    fn intern(list: &mut Vec<String>, value: &str) -> u32 {
        if let Some(index) = list.iter().rposition(|v| v == value) {
            return index as u32;
        }
        list.push(value.to_string());
        (list.len() - 1) as u32
    }

    fn intern_bucket(list: &mut Vec<(String, crate::activity::DayBucket)>, id: &str, bucket: &crate::activity::DayBucket) -> u32 {
        if let Some(index) = list.iter().rposition(|(existing, _)| existing == id) {
            return index as u32;
        }
        list.push((id.to_string(), bucket.clone()));
        (list.len() - 1) as u32
    }
}

#[derive(Deserialize)]
struct ClaudeLine<'a> {
    #[serde(rename = "type", borrow)]
    kind: Option<Cow<'a, str>>,
    #[serde(borrow)]
    timestamp: Option<Cow<'a, str>>,
    #[serde(borrow)]
    cwd: Option<Cow<'a, str>>,
    #[serde(rename = "requestId", borrow)]
    request_id: Option<Cow<'a, str>>,
    #[serde(borrow)]
    message: Option<ClaudeMessage<'a>>,
}

#[derive(Deserialize)]
struct ClaudeMessage<'a> {
    #[serde(borrow)]
    id: Option<Cow<'a, str>>,
    #[serde(borrow)]
    model: Option<Cow<'a, str>>,
    usage: Option<ClaudeTokens>,
}

#[derive(Deserialize)]
struct ClaudeTokens {
    #[serde(default, deserialize_with = "usage_token")]
    input_tokens: Option<f64>,
    #[serde(default, deserialize_with = "usage_token")]
    output_tokens: Option<f64>,
    #[serde(default, deserialize_with = "usage_token")]
    cache_read_input_tokens: Option<f64>,
    #[serde(default, deserialize_with = "usage_token")]
    cache_creation_input_tokens: Option<f64>,
}

fn usage_token<'de, D: serde::Deserializer<'de>>(decoder: D) -> Result<Option<f64>, D::Error> {
    // Omission is supported, but an explicit null/string/object is not a measured zero.
    f64::deserialize(decoder).map(Some)
}

fn valid_token_fields(fields: &[Option<f64>]) -> bool {
    fields.iter().any(Option::is_some) && fields.iter().flatten()
        .all(|value| value.is_finite() && *value >= 0.0 && value.fract() == 0.0 && *value < i64::MAX as f64)
        && fields.iter().flatten().try_fold(0i64, |sum, value| sum.checked_add(*value as i64)).is_some()
}

fn tokens(value: Option<f64>) -> i64 {
    value.filter(|v| v.is_finite()).map(|v| v.max(0.0) as i64).unwrap_or(0)
}

fn timestamp_secs(text: &str) -> Option<f64> {
    parse_utc_fast(text.as_bytes()).or_else(|| parse_timestamp_str(text))
}

/// Transcripts are stamped as each line is written, so lines appended while a scan runs postdate
/// its start. Only records beyond the phone relay's five-minute clock skew count as future-dated.
const FUTURE_SKEW_SECS: f64 = 300.0;

fn future_dated(time: f64, fine_since: f64) -> bool {
    time > fine_since + crate::activity::FINE_HOURS * 3_600.0 + FUTURE_SKEW_SECS
}

fn claude_line(line: &[u8], records: &mut ClaudeRecords, keyer: &mut DayKeyer, hours_since: f64, fine_since: f64) -> LineOutcome {
    // Both markers sit near the end of an assistant line, so search backwards.
    if memmem::rfind(line, b"\"usage\"").is_none() || memmem::rfind(line, b"\"assistant\"").is_none() {
        return LineOutcome::Ignored;
    }
    let Ok(parsed) = serde_json::from_slice::<ClaudeLine>(line) else { return LineOutcome::Rejected };
    if parsed.kind.as_deref() != Some("assistant") {
        return LineOutcome::Ignored;
    }
    let Some(message) = parsed.message else { return LineOutcome::Rejected };
    let (Some(usage), Some(model)) = (message.usage, message.model) else { return LineOutcome::Rejected };
    if model.starts_with('<') { return LineOutcome::Ignored; }
    if model.is_empty() || !valid_token_fields(&[usage.input_tokens, usage.output_tokens,
        usage.cache_read_input_tokens, usage.cache_creation_input_tokens]) {
        return LineOutcome::Rejected;
    }
    let Some(time) = parsed.timestamp.as_deref().and_then(timestamp_secs) else { return LineOutcome::Rejected };
    if future_dated(time, fine_since) { return LineOutcome::Deferred; }
    let hash = match &message.id {
        Some(id) => stable_hash_pair(id, parsed.request_id.as_deref().unwrap_or("")).max(1),
        None => 0,
    };
    let counts = Counts {
        input: tokens(usage.input_tokens),
        output: tokens(usage.output_tokens),
        cache_read: tokens(usage.cache_read_input_tokens),
        cache_write: tokens(usage.cache_creation_input_tokens),
        requests: 1,
        cents: 0.0,
    };
    let (day, bucket) = if let Some((id, b)) = keyer.bucket_id_and_ref(time) {
        let day = ClaudeRecords::intern(&mut records.days, &b.label);
        let bucket = ClaudeRecords::intern_bucket(&mut records.buckets, id, b);
        (day, bucket)
    } else {
        let day_key_str = keyer.key(time);
        (ClaudeRecords::intern(&mut records.days, &day_key_str), u32::MAX)
    };
    let model = ClaudeRecords::intern(&mut records.models, &model);
    let hour = if time >= hours_since { ClaudeRecords::intern(&mut records.hours, &keyer.hour(time)) } else { u32::MAX };
    let fine = if time >= fine_since { ClaudeRecords::intern(&mut records.fines, &keyer.fine(time)) } else { u32::MAX };
    let project = crate::util::project_name(parsed.cwd.as_deref())
        .map(|name| ClaudeRecords::intern(&mut records.projects, &name)).unwrap_or(u32::MAX);
    records.items.push(ClaudeRecord { hash, day, model, hour, fine, project, counts, bucket });
    LineOutcome::Accepted
}

// MARK: Codex

#[derive(Deserialize)]
struct CodexLine<'a> {
    #[serde(borrow)]
    timestamp: Option<Cow<'a, str>>,
    #[serde(rename = "type", borrow)]
    kind: Option<Cow<'a, str>>,
    #[serde(borrow)]
    payload: Option<CodexPayload<'a>>,
}

#[derive(Deserialize)]
struct CodexPayload<'a> {
    #[serde(rename = "type", borrow, default)]
    kind: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    model: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    cwd: Option<Cow<'a, str>>,
    /// The thread that made a recorded response; a fork's copied records keep its parent's.
    #[serde(borrow, default)]
    thread_id: Option<Cow<'a, str>>,
    #[serde(default)]
    usage: Option<CodexTokens>,
    #[serde(default)]
    info: CodexInfoValue,
}

#[derive(Default, Deserialize)]
#[serde(untagged)]
enum CodexInfoValue {
    #[default]
    #[serde(skip)]
    Missing,
    Empty(()),
    Usage(CodexInfo),
}

#[derive(Deserialize)]
struct CodexInfo {
    total_token_usage: Option<CodexTokens>,
    last_token_usage: Option<CodexTokens>,
}

#[derive(Deserialize, Clone, Copy)]
struct CodexTokens {
    #[serde(default, deserialize_with = "usage_token")]
    input_tokens: Option<f64>,
    #[serde(default, deserialize_with = "usage_token")]
    cached_input_tokens: Option<f64>,
    #[serde(default, deserialize_with = "usage_token")]
    output_tokens: Option<f64>,
    #[serde(default, deserialize_with = "usage_token")]
    cache_write_input_tokens: Option<f64>,
    #[serde(default, deserialize_with = "usage_token")]
    total_tokens: Option<f64>,
}

/// Frozen raw-cache basis: input excludes reads but includes writes. The output projection
/// subtracts writes exactly once; raw semantics preserve old readers and exact day recovery.
fn codex_stored_counts(usage: &CodexTokens) -> Counts {
    let cached = tokens(usage.cached_input_tokens);
    Counts {
        input: tokens(usage.input_tokens) - cached,
        output: tokens(usage.output_tokens),
        cache_read: cached,
        cache_write: tokens(usage.cache_write_input_tokens),
        requests: 1,
        cents: 0.0,
    }
}

/// Codex writes both events of one response together.
const SAME_RESPONSE_SECS: f64 = 60.0;

/// `token_count` may omit cache writes, which the raw input already includes.
fn same_response(count: &Counts, record: &Counts) -> bool {
    (count.input, count.cache_read, count.output) == (record.input, record.cache_read, record.output)
}

const CODEX_MARKERS: [&[u8]; 4] = [b"\"token_usage_record\"", b"\"turn_context\"", b"\"session_meta\"", b"\"token_count\""];

/// Codex lines begin `{"timestamp":…,"ordinal":…,"type":"…","payload":{"type":"…"`, so the
/// kind is decided from the first bytes; lines of another layout fall back to a full search.
fn json_type_value(tail: &[u8]) -> Option<&[u8]> {
    Some(tail.trim_ascii_start().strip_prefix(b":")?.trim_ascii_start())
}

fn codex_candidate(line: &[u8]) -> bool {
    let head = &line[..line.len().min(200)];
    if let (Some(kind), Some(payload)) = (memmem::find(head, b"\"type\""), memmem::find(head, b"\"payload\"")) {
        if kind < payload {
            if let Some(value) = json_type_value(&head[kind + 6..]) {
                if CODEX_MARKERS.iter().any(|marker| value.starts_with(marker)) { return true; }
                if !value.starts_with(b"\"event_msg\"") { return false; }
            }
        }
    }
    // Reordered or whitespace-formatted JSON can put the relevant type after byte 200.
    memmem::find_iter(line, b"\"type\"").any(|start| json_type_value(&line[start + 6..])
        .is_some_and(|value| CODEX_MARKERS.iter().any(|marker| value.starts_with(marker))))
}

fn codex_line(line: &[u8], state: &mut FileState, keyer: &mut DayKeyer, hours_since: f64, fine_since: f64) -> LineOutcome {
    if !codex_candidate(line) { return LineOutcome::Ignored; }
    let usage_candidate = [CODEX_MARKERS[0], CODEX_MARKERS[3]].iter().any(|marker| memmem::find(line, marker).is_some());
    let Ok(parsed) = serde_json::from_slice::<CodexLine>(line) else {
        return if usage_candidate { LineOutcome::Rejected } else { LineOutcome::Ignored };
    };
    let kind = parsed.kind.as_deref().unwrap_or("");
    let Some(payload) = parsed.payload else {
        return if usage_candidate { LineOutcome::Rejected } else { LineOutcome::Ignored };
    };
    if kind == "turn_context" || kind == "session_meta" {
        if let Some(model) = payload.model.filter(|m| !m.is_empty()) { state.model = Some(model.into_owned()); }
        if let Some(project) = crate::util::project_name(payload.cwd.as_deref()) { state.project = Some(project); }
        return LineOutcome::Ignored;
    }
    let is_record = kind == "token_usage_record";
    if !is_record && !(kind == "event_msg" && payload.kind.as_deref() == Some("token_count")) {
        return LineOutcome::Ignored;
    }
    let Some(time) = parsed.timestamp.as_deref().and_then(timestamp_secs) else { return LineOutcome::Rejected };
    if future_dated(time, fine_since) { return LineOutcome::Deferred; }
    let model = state.model.clone().unwrap_or_else(|| "unknown".into());
    if is_record {
        let Some(usage) = payload.usage.filter(CodexTokens::valid) else { return LineOutcome::Rejected };
        let counts = codex_stored_counts(&usage);
        if !state.uses_records {
            // Records start here; usage from before them exists only as token counts.
            state.uses_records = true;
            state.ledger = std::mem::take(&mut state.fallback);
            if state.last_count.take().is_some_and(|(at, last)| (time - at).abs() <= SAME_RESPONSE_SECS && same_response(&last, &counts)) {
                return LineOutcome::Accepted;
            }
        }
        state.ledger.record(keyer, time, &model, &counts, state.project.as_deref(), hours_since, fine_since);
    } else {
        // Codex also emits token_count events with null info before its first model usage.
        let info = match payload.info {
            CodexInfoValue::Empty(()) => return LineOutcome::Ignored,
            CodexInfoValue::Usage(info) => info,
            CodexInfoValue::Missing => return LineOutcome::Rejected,
        };
        let Some(last) = info.last_token_usage.filter(CodexTokens::valid) else { return LineOutcome::Rejected };
        let total = info.total_token_usage.and_then(|tokens| tokens.total_tokens);
        if !valid_token_fields(&[total]) { return LineOutcome::Rejected; }
        let total = tokens(total);
        if Some(total) == state.last_total { return LineOutcome::Ignored; }
        state.last_total = Some(total);
        let counts = codex_stored_counts(&last);
        state.last_count = Some((time, counts));
        state.fallback.record(keyer, time, &model, &counts, state.project.as_deref(), hours_since, fine_since);
    }
    LineOutcome::Accepted
}

impl CodexTokens {
    fn valid(&self) -> bool {
        valid_token_fields(&[self.input_tokens, self.cached_input_tokens, self.output_tokens, self.cache_write_input_tokens])
            && [self.input_tokens, self.cached_input_tokens, self.output_tokens, self.cache_write_input_tokens].iter().flatten().all(|n| n.fract() == 0.0)
            && self.cached_input_tokens.unwrap_or(0.0) + self.cache_write_input_tokens.unwrap_or(0.0) <= self.input_tokens.unwrap_or(0.0)
            && self.total_tokens.map_or(true, |total| valid_token_fields(&[Some(total)]))
    }
}

/// FNV-1a: stable across launches.
pub fn stable_hash(text: &str) -> u64 {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for byte in text.bytes() {
        hash ^= byte as u64;
        hash = hash.wrapping_mul(0x0000_0100_0000_01b3);
    }
    hash
}

fn stable_hash_pair(left: &str, right: &str) -> u64 {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for byte in left.bytes().chain(std::iter::once(b'|')).chain(right.bytes()) {
        hash ^= byte as u64;
        hash = hash.wrapping_mul(0x0000_0100_0000_01b3);
    }
    hash
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    /// Run alone in an optimized test process; uses synthetic metadata, never user caches.
    #[test]
    #[ignore]
    fn cache_memory_probe() {
        let root = temp_dir("memory-probe");
        let scan = scanner(Source::Claude, &root);
        let mut cache = Cache { version: CACHE_VERSION, ..Default::default() };
        for index in 0..6000 {
            let mut file = FileState::default();
            for day in 1..=7 {
                file.ledger.days.entry(format!("2026-10-{day:02}"))
                    .or_default().insert(format!("synthetic-model-{}", index % 4),
                        Counts { input: 1000, output: 100, requests: 1, ..Default::default() });
            }
            cache.files.insert(format!("synthetic-{index}.jsonl"), file);
        }
        cache.seen = (0..250_000).collect();
        // Keep a frozen binary source, as upgraded installations do.
        std::fs::write(scan.cache_path.as_ref().unwrap(), bincode::serialize(&cache).unwrap()).unwrap();
        scan.save_cache(&cache, None).unwrap();
        drop(cache);
        let bytes = std::fs::metadata(scan.cache_path.as_ref().unwrap().with_extension("day-v1.json")).unwrap().len();
        let started = Instant::now();
        for _ in 0..3 {
            let cache = scan.load_cache().unwrap();
            assert_eq!(cache.files.len(), 6000);
            assert_eq!(cache.seen.len(), 250_000);
            scan.save_cache(&cache, None).unwrap();
        }
        println!("cache_memory_probe bytes={bytes} elapsed_ms={}", started.elapsed().as_millis());
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn day_cache_decode_keeps_schema_and_size_guards() {
        let root = temp_dir("bounded-day-cache");
        let path = root.join("cache.json");
        let saved = DayCache { day_version: 1, cache: Cache { version: CACHE_VERSION, ..Default::default() }, source_generations: vec![], pending_hour_replay: None };
        let data = serde_json::to_vec(&saved).unwrap();
        std::fs::write(&path, &data).unwrap();
        assert_eq!(read_day_cache(&path).unwrap().cache.version, CACHE_VERSION);
        let mut invalid = serde_json::to_value(&saved).unwrap();
        invalid["cache"]["seen"] = serde_json::json!(["not-a-hash"]);
        for bytes in [serde_json::to_vec(&invalid).unwrap(), [&data[..], b" trailing"].concat(), data[..data.len()-1].to_vec()] {
            std::fs::write(&path, bytes).unwrap();
            assert!(read_day_cache(&path).is_err());
        }
        let file = std::fs::File::create(&path).unwrap();
        file.set_len(crate::util::DAY_CACHE_LIMIT as u64 + 1).unwrap();
        assert!(read_day_cache(&path).is_err());
        drop(file);
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn fast_hash_pair_and_bounded_chunk_line_reader_preserve_semantics() {
        for (left, right) in [("", ""), ("msg_01abc", "req_99xyz"), ("a|b", "c"), ("msg", "")] {
            assert_eq!(stable_hash_pair(left, right), stable_hash(&format!("{left}|{right}")));
        }
        let root = temp_dir("bounded-chunk-reader");
        let path = root.join("large-lines.jsonl");
        let long_line = format!("{{\"pad\":\"{}\"}}", "x".repeat(150_000));
        std::fs::write(&path, format!("{long_line}\n{{\"short\":1}}\npartial")).unwrap();
        let mut seen_lens = Vec::new();
        let progress = read_lines(&path, 0, |line| {
            seen_lens.push(line.len());
            LineOutcome::Accepted
        }).unwrap();
        assert_eq!(seen_lens, vec![long_line.len(), b"{\"short\":1}".len()]);
        assert_eq!(progress.offset as usize, long_line.len() + 1 + b"{\"short\":1}\n".len());
        std::fs::remove_dir_all(root).unwrap();
    }

    fn temp_dir(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("aimeter-scan-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn scanner(source: Source, root: &Path) -> Scanner {
        Scanner { source, roots: vec![root.to_path_buf()], cache_path: Some(root.join("cache.bin")), horizon_days: 100_000, background: false }
    }

    fn preserved(scan: &Scanner, version: u32) -> Vec<u8> {
        std::fs::read(scan.cache_path.as_ref().unwrap().with_extension(format!("v{version}.bin"))).unwrap()
    }

    fn simulate_eight_day_cache(scan: &Scanner, now: f64) -> Cache {
        let mut old = scan.load_cache().unwrap();
        let cutoff = crate::util::utc_hour_key(now - 8.0 * 86_400.0);
        for state in old.files.values_mut() {
            for ledger in [&mut state.ledger, &mut state.fallback] {
                ledger.hours.retain(|hour, _| hour >= &cutoff);
            }
        }
        scan.save_cache(&old, None).unwrap();
        old
    }

    #[test]
    fn hourly_upgrade_replays_codex_records_and_fallback_without_changing_other_evidence() {
        let now = crate::util::now_secs();
        let day = 86_400.0;
        let recent = now - 900.0;
        let restored_time = now - 35.0 * day;
        for fallback in [false, true] {
            let root = temp_dir(if fallback { "hour-upgrade-fallback" } else { "hour-upgrade-record" });
            let scan = scanner(Source::Codex, &root);
            let path = root.join("active.jsonl");
            let restored_path = root.join("restored.jsonl");
            let row = |time: f64, total: i64| {
                let usage = serde_json::json!({"input_tokens":10,"output_tokens":3});
                let payload = if fallback {
                    serde_json::json!({"type":"token_count","info":{"last_token_usage":usage,"total_token_usage":{"total_tokens":total}}})
                } else {
                    serde_json::json!({"usage":usage})
                };
                format!("{}\n", serde_json::json!({"timestamp":crate::util::iso(time),
                    "type":if fallback {"event_msg"} else {"token_usage_record"}, "payload":payload}))
            };
            let context = "{\"type\":\"turn_context\",\"payload\":{\"model\":\"fixture\",\"cwd\":\"/synthetic/project\"}}\n";
            let times = [now - 91.0 * day, now - 89.0 * day, now - 20.0 * day, recent];
            let active = times.iter().enumerate().map(|(i, time)| row(*time, i as i64 + 1)).collect::<String>();
            std::fs::write(&path, format!("{context}{active}")).unwrap();
            let restored = row(restored_time, 10);
            std::fs::write(&restored_path, &restored).unwrap();
            let (fresh, stats) = scan.scan_raw();
            assert!(stats.error.is_none());
            let hour = crate::util::utc_hour_key;
            assert_eq!(fresh.hours.keys().cloned().collect::<Vec<_>>(), times[1..].iter().copied()
                .chain([restored_time]).map(hour).collect::<BTreeSet<_>>().into_iter().collect::<Vec<_>>());
            assert_eq!(fresh.fine.keys().cloned().collect::<Vec<_>>(), vec![crate::util::utc_fine_key(recent)]);

            let old = simulate_eight_day_cache(&scan, now);
            std::fs::remove_file(&restored_path).unwrap();
            let (replayed, stats) = scan.scan_raw();
            assert_eq!(stats.files_read, 0, "only the already consumed prefix was replayed");
            assert!(stats.bytes_read > 0);
            assert!(stats.coverage_since.is_some_and(|since| since >= now));
            assert_eq!(replayed.hours.keys().cloned().collect::<Vec<_>>(), times[1..].iter().copied().map(hour).collect::<Vec<_>>());
            assert_eq!(replayed.days, fresh.days);
            assert_eq!(replayed.projects, fresh.projects);
            assert_eq!(replayed.day_buckets, fresh.day_buckets);
            assert_eq!(replayed.fine, fresh.fine);
            let saved = scan.load_cache().unwrap();
            assert_eq!(saved.files["active.jsonl"].offset, old.files["active.jsonl"].offset);
            assert_eq!(saved.checkpoints, old.checkpoints);
            assert!(saved.tombstones.contains_key("restored.jsonl"));
            assert_eq!(scanner(Source::Codex, &root).scan_raw().1.bytes_read, 0);

            std::fs::write(&restored_path, &restored).unwrap();
            let (resumed, stats) = scanner(Source::Codex, &root).scan_raw();
            assert_eq!(resumed, fresh);
            assert!(stats.bytes_read > 0);
            assert_eq!(scanner(Source::Codex, &root).scan_raw().1.bytes_read, 0);
            std::fs::remove_dir_all(root).unwrap();
        }
    }

    #[test]
    fn hourly_upgrade_preserves_claude_dedup_and_leaves_unprovable_hours_absent() {
        let root = temp_dir("hour-upgrade-claude");
        let scan = scanner(Source::Claude, &root);
        let now = crate::util::now_secs();
        let first = now - 20.0 * 86_400.0;
        let second = now - 10.0 * 86_400.0;
        let row = |id: &str, time: f64| format!("{}\n", serde_json::json!({
            "timestamp":crate::util::iso(time), "type":"assistant", "cwd":"/synthetic/project",
            "message":{"id":id,"model":"fixture","usage":{"input_tokens":10}}}));
        let duplicate = row("shared", first);
        std::fs::write(root.join("first.jsonl"), &duplicate).unwrap();
        std::fs::write(root.join("second.jsonl"), format!("{duplicate}{}", row("second", second))).unwrap();
        let (fresh, _) = scan.scan_raw();
        let before = simulate_eight_day_cache(&scan, now);
        let (replayed, stats) = scan.scan_raw();
        let hour = crate::util::utc_hour_key;
        assert_eq!(replayed.hours, [(hour(first), 10)].into_iter().collect());
        assert_eq!(replayed.days, fresh.days);
        assert_eq!(replayed.projects, fresh.projects);
        assert!(!replayed.hours.contains_key(&hour(second)));
        assert!(stats.notice.unwrap().contains("Older hourly detail is partial"));
        let saved = scan.load_cache().unwrap();
        assert_eq!(saved.seen.into_iter().collect::<SeenSet>(), before.seen.into_iter().collect::<SeenSet>());
        assert_eq!(scanner(Source::Claude, &root).scan_raw().1.bytes_read, 0);
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn codex_accounting_projection_preserves_raw_cache_across_append_and_tombstone() {
        for fallback in [false, true] {
            let root = temp_dir(if fallback { "accounting-fallback" } else { "accounting-records" });
            let scan = scanner(Source::Codex, &root);
            let file = root.join("session.jsonl");
            let timestamp = crate::util::iso(crate::util::now_secs() - 60.0);
            let event = |total| {
                let usage = serde_json::json!({"input_tokens":1200,"cached_input_tokens":400,"cache_write_input_tokens":500,"output_tokens":100});
                let payload = if fallback { serde_json::json!({"type":"token_count","info":{"last_token_usage":usage,"total_token_usage":{"total_tokens":total}}}) }
                    else { serde_json::json!({"usage":usage}) };
                format!("{}\n", serde_json::json!({"type":if fallback {"event_msg"} else {"token_usage_record"},"timestamp":timestamp,"payload":payload}))
            };
            let check = |ledger: &Ledger, factor: i64| {
                let c = ledger.days.values().flat_map(|m| m.values()).fold(Counts::default(), |mut sum,c| { sum.add(c); sum });
                assert_eq!((c.input,c.cache_read,c.cache_write,c.output,c.total()),(300*factor,400*factor,500*factor,100*factor,1300*factor));
                assert!(ledger.projects.is_empty() && ledger.hours.is_empty() && ledger.fine.is_empty());
                assert_eq!(ledger.accounting_detail_unavailable,Some(true));
                assert_eq!(ledger.accounting_raw_evidence.as_ref().unwrap()[0].days.values().flat_map(|m| m.values()).fold(Counts::default(), |mut sum,c| { sum.add(c); sum }).total(),1800*factor);
                assert_eq!(ledger.day_buckets.values().flat_map(|b|b.models.values()).map(Counts::total).sum::<i64>(),1300*factor);
            };
            std::fs::write(&file,format!("{{\"type\":\"turn_context\",\"payload\":{{\"model\":\"synthetic\",\"cwd\":\"/synthetic/project\"}}}}\n{}",event(1300))).unwrap();
            let (first,stats) = scan.scan(); check(&first,1);
            assert!(stats.error.unwrap().contains("unknown"));
            let raw = scan.load_cache().unwrap();
            assert_eq!(raw.files["session.jsonl"].contribution().days.values().flat_map(|m| m.values()).fold(Counts::default(), |mut sum,c| { sum.add(c); sum }).total(),1800);
            assert!(raw.files["session.jsonl"].contribution().token_accounting_basis.is_none());
            let (restart,stats) = scanner(Source::Codex,&root).scan(); check(&restart,1); assert_eq!(stats.bytes_read,0);
            let mut output = std::fs::OpenOptions::new().append(true).open(&file).unwrap();
            output.write_all(event(2600).as_bytes()).unwrap();
            if fallback { output.write_all(event(2600).as_bytes()).unwrap(); }
            drop(output); check(&scan.scan().0,2);
            std::fs::remove_file(&file).unwrap(); check(&scan.scan().0,2);
            let cache = scan.load_cache().unwrap();
            assert!(cache.tombstones.contains_key("session.jsonl"));
            check(&scanner(Source::Codex,&root).scan().0,2);
            std::fs::remove_dir_all(root).unwrap();
        }
    }

    #[test]
    fn codex_accounting_rejects_inconsistent_unresolved_ownership() {
        let mut raw = Ledger::default(); let mut keyer = DayKeyer::default();
        let time = crate::util::now_secs()-60.0;
        raw.record(&mut keyer,time,"synthetic",&Counts{input:100,requests:1,..Counts::default()},None,0.0,0.0);
        let label = raw.day_buckets.values().next().unwrap().label.clone();
        raw.add(&label,"synthetic",&Counts{cache_write:90,requests:1,..Counts::default()});
        assert!(raw.valid_day_evidence());
        let projected = raw.codex_accounting_projection();
        assert_eq!(projected.token_accounting_basis.as_deref(),Some("codex-accounting-unknown"));
        assert_eq!(projected.accounting_raw_evidence.unwrap()[0],raw);
    }

    #[test]
    fn codex_accounting_mixed_cache_basis_is_preserved_without_appending() {
        let root = temp_dir("accounting-mixed");
        let scan = scanner(Source::Codex, &root);
        let mut raw = Ledger::default();
        raw.add("opaque", "synthetic", &Counts { input:800, cache_write:500, cache_read:400, output:100, ..Counts::default() });
        let saved = DayCache { day_version:1, source_generations:vec![], pending_hour_replay: None, cache:Cache {
            version:CACHE_VERSION, archive:raw.codex_accounting_projection(), ..Cache::default()
        }};
        let path = scan.cache_path.as_ref().unwrap().with_extension("day-v1.json");
        let bytes = serde_json::to_vec(&saved).unwrap(); std::fs::write(&path,&bytes).unwrap();
        let (ledger,stats) = scan.scan();
        assert_eq!(ledger.token_accounting_basis.as_deref(),Some("codex-accounting-unknown"));
        assert_eq!(stats.bytes_read,0); assert!(stats.error.unwrap().contains("unsupported"));
        assert_eq!(std::fs::read(path).unwrap(),bytes);
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn codex_accounting_subset_validation_and_record_precedence() {
        let now = crate::util::now_secs();
        let mut keyer = DayKeyer::default();
        for kind in ["token_usage_record","event_msg"] {
            let mut state = FileState::default();
            for (input,accepted) in [(899,false),(900,true)] {
                let usage=serde_json::json!({"input_tokens":input,"cached_input_tokens":400,"cache_write_input_tokens":500,"output_tokens":100});
                let payload=if kind=="event_msg" {serde_json::json!({"type":"token_count","info":{"last_token_usage":usage,"total_token_usage":{"total_tokens":1000}}})} else {serde_json::json!({"usage":usage})};
                let bytes=serde_json::to_vec(&serde_json::json!({"type":kind,"timestamp":crate::util::iso(now-60.0),"payload":payload})).unwrap();
                let outcome=codex_line(&bytes,&mut state,&mut keyer,0.0,now-48.0*3600.0);
                assert!(if accepted {outcome==LineOutcome::Accepted} else {outcome==LineOutcome::Rejected});
                if !accepted { assert!(state.contribution().is_empty()); assert!(state.last_total.is_none()); }
            }
            assert_eq!(state.contribution().codex_accounting_projection().days.values().flat_map(|m| m.values()).fold(Counts::default(), |mut sum,c| { sum.add(c); sum }).input,0);
        }
        let mut invalid=Ledger::default();
        invalid.days.insert("opaque".into(),[("synthetic".into(),Counts{input:1,cache_write:2,..Counts::default()})].into());
        let unknown=invalid.codex_accounting_projection();
        assert!(unknown.days.is_empty());
        assert_eq!(unknown.token_accounting_basis.as_deref(),Some("codex-accounting-unknown"));
        assert_eq!(unknown.accounting_raw_evidence.unwrap()[0],invalid);
    }

    #[test]
    fn history_root_discovery_does_not_require_credentials_or_distinct_accounts() {
        let home = temp_dir("history-roots");
        let default = home.join(".claude");
        for name in [".claude", ".claude-work", ".claude-signed-out", ".claude2", "custom"] {
            std::fs::create_dir_all(home.join(name).join("projects")).unwrap();
            // Matching identities must not deduplicate different history folders.
            std::fs::write(home.join(name).join(".claude.json"), br#"{"oauthAccount":{"emailAddress":"same@example.com","accountUuid":"same"}}"#).unwrap();
        }
        let extra = vec![home.join("custom").to_string_lossy().into_owned(), home.join(".claude-work").to_string_lossy().into_owned()];
        let roots = claude_history_roots(&home, default.clone(), &extra, None);
        assert_eq!(roots.len(), 5);
        assert_eq!(roots[0], default.join("projects"));
        assert!(roots.contains(&home.join(".claude-signed-out/projects")));
        assert!(roots.contains(&home.join(".claude2/projects")));
        assert!(roots.contains(&home.join("custom/projects")));
        assert!(!home.join(".claude-work/.credentials.json").exists());
        std::fs::remove_dir_all(&home).unwrap();
    }

    #[test]
    fn desktop_agent_mode_sessions_are_history_roots() {
        let home = temp_dir("agent-mode");
        let sessions = home.join("Claude").join("local-agent-mode-sessions");
        let local = sessions.join("account-a").join("workspace-1").join("local_session-1").join(".claude");
        let ditto = sessions.join("account-a").join("workspace-2").join("agent").join("local_ditto_session-2").join(".claude");
        let too_deep = sessions.join("a").join("b").join("c").join("d").join("e").join("f").join("g").join(".claude");
        for dir in [&local, &ditto, &too_deep] {
            std::fs::create_dir_all(dir.join("projects")).unwrap();
        }
        let plugin = sessions.join("account-a").join("workspace-1").join("rpm").join("plugin_x").join(".claude");
        std::fs::create_dir_all(&plugin).unwrap();
        assert_eq!(desktop_agent_folders(&sessions, 6), vec![local.clone(), ditto.clone()]);
        assert!(desktop_agent_folders(&home.join("missing"), 6).is_empty());
        let default = home.join(".claude");
        std::fs::create_dir_all(default.join("projects")).unwrap();
        let roots = claude_history_roots(&home, default.clone(), &[], Some(&sessions));
        assert_eq!(roots[0], default.join("projects"));
        assert!(roots.contains(&local.join("projects")) && roots.contains(&ditto.join("projects")));
        assert!(!roots.contains(&too_deep.join("projects")) && !roots.contains(&plugin.join("projects")));

        std::fs::write(ditto.join("projects").join("session.jsonl"), CLAUDE_A.to_string() + "\n").unwrap();
        let mut scan = scanner(Source::Claude, &ditto.join("projects"));
        scan.horizon_days = 0;
        let (ledger, stats) = scan.scan();
        assert!(stats.error.is_none());
        assert_eq!(ledger.days["2026-09-26"]["claude-opus-5-5"].total(), 135, "agent-mode usage is counted");
        std::fs::remove_dir_all(&home).unwrap();
    }

    const CLAUDE_A: &str = r#"{"parentUuid":null,"message":{"model":"claude-opus-5-5","id":"msg_1","type":"message","role":"assistant","content":[{"type":"text","text":"secret words"}],"usage":{"input_tokens":10,"cache_creation_input_tokens":5,"cache_read_input_tokens":100,"output_tokens":20}},"requestId":"req_1","type":"assistant","timestamp":"2026-09-26T12:00:00.000Z"}"#;

    #[test]
    fn all_time_keeps_old_daily_history_when_a_log_is_archived() {
        let root = temp_dir("all-time");
        let file = root.join("old.jsonl");
        let data = CLAUDE_A.replace("2026-09-26", "2001-01-01") + "\n";
        std::fs::write(&file, data).unwrap();
        let mut scan = scanner(Source::Claude, &root);
        scan.horizon_days = 0;
        let (ledger, stats) = scan.scan();
        assert!(stats.error.is_none());
        assert_eq!(ledger.days["2001-01-01"]["claude-opus-5-5"].total(), 135);
        assert!(ledger.hours.is_empty() && ledger.fine.is_empty());
        std::fs::remove_file(&file).unwrap();
        let (archived, stats) = scan.scan();
        assert!(stats.error.is_none());
        assert_eq!(archived.days, ledger.days, "deleted source logs retain their recorded daily totals");
        assert_eq!(scan.scan().0.days, ledger.days, "incremental scans do not double-count old history");
        std::fs::remove_dir_all(&root).unwrap();
    }

    fn save_as_v8(scan: &Scanner, cache: Cache) -> Vec<u8> {
        let old = LegacyV8Cache {
            version: 8, files: cache.files, seen: cache.seen, archive: cache.archive,
            observed_roots: cache.observed_roots, unknown_file_roots: cache.unknown_file_roots,
            checkpoints: cache.checkpoints,
        };
        let _ = std::fs::remove_file(scan.cache_path.as_ref().unwrap().with_extension("day-v1.json"));
        let bytes = bincode::serialize(&old).unwrap();
        std::fs::write(scan.cache_path.as_ref().unwrap(), &bytes).unwrap();
        bytes
    }

    #[test]
    fn v8_backfill_recovers_trimmed_seen_records_and_dedupes_resumed_history() {
        let root = temp_dir("v8-trimmed-backfill");
        let data = CLAUDE_A.replace("2026-09-26", "2001-01-01") + "\n";
        std::fs::write(root.join("old.jsonl"), &data).unwrap();
        std::fs::write(root.join("resumed.jsonl"), &data).unwrap();
        let mut scan = scanner(Source::Claude, &root);
        scan.horizon_days = 0;
        let expected = scan.scan().0;
        let mut old = scan.load_cache().unwrap();
        assert_eq!(old.seen.len(), 1);
        // The old 400-day archive was trimmed, but its global hash survived.
        old.files.clear();
        old.archive = Ledger::default();
        let original = save_as_v8(&scan, old);
        let (backfilled, stats) = scan.scan();
        assert!(stats.notice.as_deref().is_some_and(|notice| notice.contains("conservative floor")));
        assert_eq!(stats.files_read, 2);
        assert_eq!(backfilled, expected);
        assert_eq!(backfilled.days["2001-01-01"]["claude-opus-5-5"].requests, 1);
        let saved = scan.load_cache().unwrap();
        assert_eq!(saved.version, CACHE_VERSION);
        assert!(saved.legacy.unwrap().original_cache.is_empty(), "the original is kept beside the cache, not in every save");
        assert_eq!(preserved(&scan, 8), original);
        let (again, stats) = scan.scan();
        assert_eq!(again, expected);
        assert_eq!(stats.files_read, 0);
        std::fs::remove_file(root.join("old.jsonl")).unwrap();
        std::fs::remove_file(root.join("resumed.jsonl")).unwrap();
        assert_eq!(scan.scan().0, expected);
        std::fs::write(root.join("returned.jsonl"), &data).unwrap();
        assert_eq!(scan.scan().0, expected, "returned archived records stay deduplicated");
        std::fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn v8_backfill_keeps_unqualified_rows_separate_from_owned_history() {
        let root = temp_dir("v8-retained-floor");
        let timestamp = chrono::Utc::now().to_rfc3339();
        let now = parse_timestamp_str(&timestamp).unwrap();
        let data = CLAUDE_A.replace("2026-09-26T12:00:00.000Z", &timestamp) + "\n";
        std::fs::write(root.join("available.jsonl"), &data).unwrap();
        let mut scan = scanner(Source::Claude, &root);
        scan.horizon_days = 0;
        let fresh = scan.scan().0;
        let mut old = scan.load_cache().unwrap();
        let kept = Counts { input: 200, output: 0, requests: 3, cents: 1.25, ..Default::default() };
        let mut deleted = Ledger::default();
        deleted.record(&mut DayKeyer::default(), now, "claude-opus-5-5", &kept, Some("deleted-project"), 0.0, 0.0);
        // This retained archive overlaps the available record; adding it would be unsafe.
        old.archive = deleted.clone();
        old.files.clear();
        let mut gone = Ledger::default();
        gone.add("2001-01-02", "deleted-model", &Counts { output: 80, requests: 1, ..Default::default() });
        gone.add_project("2001-01-02", "old-project", 80);
        old.files.insert("deleted.jsonl".into(), FileState { ledger: gone.clone(), project: Some("old-project".into()), ..Default::default() });
        // Expired subday metadata must age out even though the original snapshot is preserved.
        old.archive.add_hour("2001-01-02T12Z", 80);
        old.archive.add_fine("2001-01-02T12:00Z", "deleted-model", 80);
        let original = save_as_v8(&scan, old);
        let (result, stats) = scan.scan();
        assert!(stats.notice.as_deref().is_some_and(|notice| notice.contains("conservative floor")));
        let day = crate::util::day_key(now);
        assert_eq!(result.days, fresh.days, "unqualified rows never replace or add to owned count fields");
        assert_eq!(result.day_buckets, fresh.day_buckets);
        assert_eq!(result.projects, fresh.projects);
        assert_eq!(result.days[&day]["claude-opus-5-5"], Counts {
            input: 10, output: 20, cache_read: 100, cache_write: 5, requests: 1, cents: 0.0 });
        assert_eq!(result.overlapping_legacy_days[&day]["claude-opus-5-5"], kept);
        assert_eq!(result.overlapping_legacy_days["2001-01-02"], gone.days["2001-01-02"]);
        assert_eq!(result.overlapping_legacy_projects["2001-01-02"], gone.projects["2001-01-02"]);
        assert_eq!(result.overlapping_legacy_projects[&day]["deleted-project"], 200);
        assert_eq!(result.hours, deleted.hours);
        assert_eq!(result.fine, deleted.fine);
        let saved = scan.load_cache().unwrap().legacy.unwrap();
        assert!(saved.original_cache.is_empty());
        assert_eq!(preserved(&scan, 8), original);
        assert!(!saved.floor.hours.contains_key("2001-01-02T12Z"));
        assert!(!saved.floor.fine.contains_key("2001-01-02T12:00Z"));
        assert_eq!(scan.scan().0, result);
        let mut file = std::fs::OpenOptions::new().append(true).open(root.join("available.jsonl")).unwrap();
        write!(file, "{}", data.replace("msg_1", "msg_new")).unwrap();
        drop(file);
        let (grown, stats) = scan.scan();
        assert!(stats.notice.as_deref().is_some_and(|notice| notice.contains("conservative floor")));
        assert_eq!(grown.days[&day]["claude-opus-5-5"].total(), 270);
        assert_eq!(grown.days[&day]["claude-opus-5-5"].requests, 2, "only distinct recovered records enter owned totals");
        assert_eq!(grown.overlapping_legacy_days, result.overlapping_legacy_days);
        assert_eq!(grown.overlapping_legacy_projects, result.overlapping_legacy_projects);
        assert_eq!(scan.scan().0, grown);
        std::fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn v8_backfill_unavailable_roots_return_retained_history_without_overwriting_cache() {
        let root = temp_dir("v8-unavailable-root");
        let logs = root.join("logs");
        std::fs::create_dir_all(&logs).unwrap();
        std::fs::write(logs.join("a.jsonl"), format!("{CLAUDE_A}\n")).unwrap();
        let mut scan = scanner(Source::Claude, &root);
        scan.roots = vec![logs.clone()];
        let expected = scan.scan().0;
        let original = save_as_v8(&scan, scan.load_cache().unwrap());
        std::fs::rename(&logs, root.join("hidden")).unwrap();
        let (result, stats) = scan.scan();
        assert!(stats.error.is_some());
        assert_eq!(result.days, expected.days);
        assert_eq!(result.projects, expected.projects);
        assert_eq!(result.hours, expected.hours);
        assert_eq!(result.fine, expected.fine);
        assert!(result.day_buckets.is_empty(), "v8 bytes contain no civil-day provenance");
        assert_eq!(result.unresolved().days, expected.days);
        assert_eq!(std::fs::read(scan.cache_path.as_ref().unwrap()).unwrap(), original);
        std::fs::rename(root.join("hidden"), &logs).unwrap();
        let (recovered, stats) = scan.scan();
        assert!(stats.error.is_none());
        assert_eq!(recovered.days, expected.days);
        assert_eq!(recovered.day_buckets, expected.day_buckets);
        assert_eq!(recovered.overlapping_legacy_days, expected.days);
        assert_eq!(recovered.overlapping_legacy_projects, expected.projects);
        assert_eq!(scan.scan().0, recovered);
        // An existing non-directory root follows the unreadable-listing error path.
        std::fs::rename(&logs, root.join("hidden")).unwrap();
        std::fs::write(&logs, "not a directory").unwrap();
        let (result, stats) = scan.scan();
        assert!(stats.error.is_some());
        assert_eq!(result, recovered, "a failed listing keeps the last saved qualified and raw evidence");
        assert_eq!(std::fs::read(scan.cache_path.as_ref().unwrap()).unwrap(), original);
        assert_eq!(preserved(&scan, 8), original);
        std::fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn history_floor_keeps_legacy_whole_row_on_equal_totals() {
        let mut fresh = Ledger::default();
        fresh.add("2001-01-01", "model", &Counts { input: 100, requests: 1, ..Default::default() });
        fresh.add_project("2001-01-01", "fresh-project", 100);
        let mut old = Ledger::default();
        let kept = Counts { output: 100, requests: 2, cents: 1.0, ..Default::default() };
        old.add("2001-01-01", "model", &kept);
        old.add_project("2001-01-01", "legacy-project", 100);
        apply_history_floor(&mut fresh, &old);
        assert_eq!(fresh.days["2001-01-01"]["model"], kept);
        assert_eq!(fresh.projects["2001-01-01"], old.projects["2001-01-01"], "overlapping project labels are not added together");
    }
    #[test]
    fn legacy_floor_cannot_overwrite_owned_count_fields() {
        let mut fresh = Ledger::default();
        let stamp = crate::util::parse_timestamp_str("2026-10-12T12:00:00Z").unwrap();
        let mut keyer = DayKeyer::with_zone(Some(jiff::tz::TimeZone::get("UTC").unwrap()));
        let measured = Counts { input: 1, output: 100, requests: 3, cents: 1.5, ..Default::default() };
        fresh.record(&mut keyer, stamp, "synthetic", &measured, Some("Fresh"), 0.0, 0.0);
        let measured_days = fresh.days.clone();
        let measured_projects = fresh.projects.clone();
        let owned = fresh.day_buckets.clone();
        let mut old = Ledger::default();
        old.add("2026-10-12", "synthetic", &Counts { input: 200, requests: 1, ..Default::default() });
        old.add_project("2026-10-12", "Legacy", 80);
        old.add("opaque-zero", "zero", &Counts::default());
        old.add_project("project-only", "Legacy zero", 0);
        let original_old = old.clone();
        apply_history_floor(&mut fresh, &old);
        assert_eq!(fresh.days, measured_days);
        assert_eq!(fresh.projects, measured_projects);
        assert_eq!(fresh.day_buckets, owned);
        assert_eq!(fresh.overlapping_legacy_days, old.days);
        assert_eq!(fresh.overlapping_legacy_projects, old.projects);
        assert_eq!(fresh.qualified().daily_totals().values().sum::<i64>(), 101);
        assert!(fresh.valid_day_evidence());
        assert!(fresh.unresolved().days.is_empty());
        let restarted: Ledger = serde_json::from_slice(&serde_json::to_vec(&fresh).unwrap()).unwrap();
        assert_eq!(restarted, fresh);
        assert_eq!(old, original_old);
    }

    #[test]
    fn original_floor_cannot_replace_a_newer_legacy_source() {
        let mut fresh = Ledger::default();
        let stamp = crate::util::parse_timestamp_str("2026-10-12T12:00:00Z").unwrap();
        let mut keyer = DayKeyer::with_zone(Some(jiff::tz::TimeZone::get("UTC").unwrap()));
        fresh.record(&mut keyer, stamp, "synthetic", &Counts { input: 1, output: 100, ..Default::default() }, None, 0.0, 0.0);
        let mut old = Ledger::default();
        old.add("2026-10-12", "synthetic", &Counts { input: 200, ..Default::default() });
        old.add_project("2026-10-12", "Original project", 200);
        old.add("explicit-empty", "synthetic", &Counts { input: 9, ..Default::default() });
        let newer_models = std::collections::BTreeMap::from([
            ("synthetic".to_string(), Counts { input: 250, requests: 4, cents: 2.5, ..Default::default() }),
            ("New model".to_string(), Counts { output: 2, ..Default::default() }),
        ]);
        let newer_projects = std::collections::BTreeMap::from([("New project".to_string(), 252), ("New zero".to_string(), 0)]);
        fresh.overlapping_legacy_days.insert("2026-10-12".into(), newer_models.clone());
        fresh.overlapping_legacy_projects.insert("2026-10-12".into(), newer_projects.clone());
        fresh.overlapping_legacy_days.insert("explicit-empty".into(), Default::default());
        apply_history_floor(&mut fresh, &old);
        assert_eq!(fresh.overlapping_legacy_days["2026-10-12"], newer_models);
        assert_eq!(fresh.overlapping_legacy_projects["2026-10-12"], newer_projects);
        assert!(fresh.overlapping_legacy_days["explicit-empty"].is_empty());
        assert_eq!(fresh.qualified().daily_totals().values().sum::<i64>(), 101);
        assert!(fresh.valid_day_evidence());
        let restarted: Ledger = serde_json::from_slice(&serde_json::to_vec(&fresh).unwrap()).unwrap();
        assert_eq!(restarted, fresh);
    }

    #[test]
    fn newer_legacy_day_cannot_regain_old_project_attribution() {
        let mut fresh = Ledger::default();
        let stamp = crate::util::parse_timestamp_str("2026-10-12T12:00:00Z").unwrap();
        let mut keyer = DayKeyer::with_zone(Some(jiff::tz::TimeZone::get("UTC").unwrap()));
        fresh.record(&mut keyer, stamp, "synthetic", &Counts { input: 1, output: 100, ..Default::default() }, None, 0.0, 0.0);
        let mut old = Ledger::default();
        for day in ["corrected", "empty", "project-only"] {
            old.add(day, "synthetic", &Counts { input: 200, ..Default::default() });
            old.add_project(day, "Stale", 200);
        }
        let corrected = std::collections::BTreeMap::from([("synthetic".to_string(), Counts { input: 10, ..Default::default() })]);
        fresh.overlapping_legacy_days.insert("corrected".into(), corrected.clone());
        fresh.overlapping_legacy_days.insert("empty".into(), Default::default());
        let projects = std::collections::BTreeMap::from([("New project only".to_string(), 0)]);
        fresh.overlapping_legacy_projects.insert("project-only".into(), projects.clone());
        apply_history_floor(&mut fresh, &old);
        assert_eq!(fresh.overlapping_legacy_days["corrected"], corrected);
        assert!(fresh.overlapping_legacy_days["empty"].is_empty());
        assert!(!fresh.overlapping_legacy_projects.contains_key("corrected"));
        assert!(!fresh.overlapping_legacy_projects.contains_key("empty"));
        assert!(!fresh.overlapping_legacy_days.contains_key("project-only"));
        assert_eq!(fresh.overlapping_legacy_projects["project-only"], projects);
        assert_eq!(fresh.qualified().daily_totals().values().sum::<i64>(), 101);
        assert!(fresh.valid_day_evidence());
        let restarted: Ledger = serde_json::from_slice(&serde_json::to_vec(&fresh).unwrap()).unwrap();
        assert_eq!(restarted, fresh);
    }

    const CLAUDE_SYNTH: &str = r#"{"message":{"model":"<synthetic>","id":"msg_2","usage":{"input_tokens":1,"output_tokens":1}},"type":"assistant","timestamp":"2026-09-26T12:00:00.000Z"}"#;
    const CLAUDE_USER: &str = r#"{"message":{"role":"user","content":"what is \"usage\"?"},"type":"user","timestamp":"2026-09-26T12:00:00.000Z"}"#;

    #[test]
    fn claude_scan_dedupes_resumed_messages_and_resumes_from_offset() {
        let root = temp_dir("claude");
        let first = root.join("a.jsonl");
        std::fs::write(&first, format!("{CLAUDE_A}\n{CLAUDE_SYNTH}\n{CLAUDE_USER}\n")).unwrap();
        std::thread::sleep(std::time::Duration::from_millis(20));
        // A resumed session repeats msg_1 in a newer file.
        std::fs::write(root.join("b.jsonl"), format!("{CLAUDE_A}\n")).unwrap();
        let scan = scanner(Source::Claude, &root);
        let (ledger, stats) = scan.scan();
        let day = crate::util::day_key(crate::util::parse_timestamp_str("2026-09-26T12:00:00Z").unwrap());
        let counts = ledger.days[&day]["claude-opus-5-5"];
        assert_eq!((counts.input, counts.output, counts.cache_read, counts.cache_write, counts.requests), (10, 20, 100, 5, 1));
        assert_eq!(ledger.days[&day].len(), 1);
        assert!(stats.rebuilt);
        // Appending a new message (and an unfinished line) reads only the new bytes.
        let mut file = std::fs::OpenOptions::new().append(true).open(&first).unwrap();
        write!(file, "{}\n{{\"partial", CLAUDE_A.replace("msg_1", "msg_9")).unwrap();
        drop(file);
        let (ledger, stats) = scan.scan();
        assert_eq!(ledger.days[&day]["claude-opus-5-5"].requests, 2);
        assert_eq!(stats.files_read, 1);
        assert!(!stats.rebuilt);
        let (again, stats) = scan.scan();
        assert_eq!(again, ledger);
        assert_eq!(stats.files_read, 1, "the unfinished line keeps the file pending");
        let _ = std::fs::remove_dir_all(&root);
    }

    const CODEX: &str = concat!(
        r#"{"timestamp":"2026-09-26T10:00:00.000Z","ordinal":1,"type":"turn_context","payload":{"turn_id":"t","cwd":"x","model":"gpt-6-sol","effort":"high"}}"#, "\n",
        r#"{"timestamp":"2026-09-26T10:00:01.000Z","ordinal":2,"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"mention token_count here"}]}}"#, "\n",
        r#"{"timestamp":"2026-09-26T10:00:02.000Z","ordinal":3,"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":150},"last_token_usage":{"input_tokens":100,"cached_input_tokens":40,"output_tokens":50,"total_tokens":150}}}}"#, "\n",
        r#"{"timestamp":"2026-09-26T10:00:03.000Z","ordinal":4,"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":150},"last_token_usage":{"input_tokens":100,"cached_input_tokens":40,"output_tokens":50,"total_tokens":150}}}}"#, "\n",
    );
    const CODEX_RECORD: &str = r#"{"timestamp":"2026-09-26T10:00:04.000Z","ordinal":5,"type":"token_usage_record","payload":{"thread_id":"a","usage":{"input_tokens":1000,"cached_input_tokens":800,"cache_write_input_tokens":0,"output_tokens":70,"reasoning_output_tokens":10,"total_tokens":1070}}}"#;

    #[test]
    fn codex_fallback_counts_until_records_appear() {
        let root = temp_dir("codex");
        let file = root.join("rollout.jsonl");
        std::fs::write(&file, CODEX).unwrap();
        let scan = scanner(Source::Codex, &root);
        let (ledger, _) = scan.scan();
        let day = crate::util::day_key(crate::util::parse_timestamp_str("2026-09-26T10:00:00Z").unwrap());
        let fallback = ledger.days[&day]["gpt-6-sol"];
        assert_eq!((fallback.input, fallback.cache_read, fallback.output, fallback.requests), (60, 40, 50, 1), "repeated totals count once");
        let mut handle = std::fs::OpenOptions::new().append(true).open(&file).unwrap();
        writeln!(handle, "{CODEX_RECORD}").unwrap();
        drop(handle);
        let (ledger, _) = scan.scan();
        let records = ledger.days[&day]["gpt-6-sol"];
        assert_eq!((records.input, records.cache_read, records.output, records.requests), (260, 840, 120, 2), "records add to the usage from before them");
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn same_size_codex_rewrite_updates_burn_instead_of_reusing_stale_file_state() {
        let root = temp_dir("codex-rewrite");
        let path = root.join("rollout.jsonl");
        let original = format!("{CODEX}{CODEX_RECORD}\n");
        std::fs::write(&path, &original).unwrap();
        let scan = scanner(Source::Codex, &root);
        let (before, _) = scan.scan();
        let changed = original.replace("\"input_tokens\":1000", "\"input_tokens\":2000")
            .replace("\"total_tokens\":1070", "\"total_tokens\":2070");
        assert_eq!(changed.len(), original.len());
        std::fs::write(&path, changed).unwrap();
        let (after, stats) = scan.scan();
        assert_eq!(stats.files_read, 1);
        let day = crate::util::day_key(crate::util::parse_timestamp_str("2026-09-26T10:00:00Z").unwrap());
        assert_eq!(before.daily_totals()[&day], 1220);
        assert_eq!(after.daily_totals()[&day], 2220);
        let (again, stats) = scan.scan();
        assert_eq!(again.daily_totals(), after.daily_totals());
        assert_eq!(stats.files_read, 0);
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn same_size_claude_rewrite_reads_new_message_once() {
        let root = temp_dir("claude-rewrite");
        let path = root.join("a.jsonl");
        std::fs::write(&path, format!("{CLAUDE_A}\n")).unwrap();
        let scan = scanner(Source::Claude, &root);
        let (before, _) = scan.scan();
        let changed = CLAUDE_A.replace("msg_1", "msg_9").replace("\"input_tokens\":10", "\"input_tokens\":20");
        assert_eq!(changed.len(), CLAUDE_A.len());
        std::fs::write(&path, format!("{changed}\n")).unwrap();
        let (after, stats) = scan.scan();
        assert_eq!(stats.files_read, 1);
        let day = crate::util::day_key(crate::util::parse_timestamp_str("2026-09-26T12:00:00Z").unwrap());
        assert_eq!(before.daily_totals()[&day], 135);
        assert_eq!(after.daily_totals()[&day], 280);
        let (again, stats) = scan.scan();
        assert_eq!(again.daily_totals(), after.daily_totals());
        assert_eq!(stats.files_read, 0);
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn recent_lines_fill_hour_and_five_minute_buckets() {
        let root = temp_dir("fine");
        let recent = crate::util::now_secs() - 600.0;
        let stamp = crate::util::iso(recent);
        let line = CLAUDE_A.replace("2026-09-26T12:00:00.000Z", &stamp);
        let old = CLAUDE_A.replace("msg_1", "msg_old").replace("2026-09-26T12:00:00.000Z", "2025-01-01T12:00:00.000Z");
        std::fs::write(root.join("a.jsonl"), format!("{line}\n{old}\n")).unwrap();
        let (ledger, _) = scanner(Source::Claude, &root).scan();
        let fine = &ledger.fine[&crate::util::utc_fine_key(recent)];
        assert_eq!(fine["claude-opus-5-5"], 135);
        assert_eq!(ledger.hours[&crate::util::utc_hour_key(recent)], 135);
        assert_eq!(ledger.fine.len(), 1, "old lines stay out of the 48-hour buckets");
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn deleted_transcripts_stay_counted() {
        let root = temp_dir("archive");
        std::fs::write(root.join("a.jsonl"), format!("{CLAUDE_A}\n")).unwrap();
        let scan = scanner(Source::Claude, &root);
        let (before, _) = scan.scan();
        std::fs::remove_file(root.join("a.jsonl")).unwrap();
        let (after, stats) = scan.scan();
        assert_eq!(stats.files, 0);
        assert_eq!(after.daily_totals(), before.daily_totals(), "Claude Code deleting a transcript keeps its tokens");
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn restored_codex_archive_resumes_without_recounting_and_quarantines_changed_prefix() {
        let root = temp_dir("codex-restore");
        let path = root.join("rollout.jsonl");
        let original = format!("{CODEX}{CODEX_RECORD}\n");
        std::fs::write(&path, &original).unwrap();
        let scan = scanner(Source::Codex, &root);
        let first = scan.scan().0;
        std::fs::remove_file(&path).unwrap();
        assert_eq!(scan.scan().0, first);
        std::fs::write(&path, &original).unwrap();
        let (restored, stats) = scan.scan();
        assert_eq!(restored, first, "a restored prefix was already retained");
        assert_eq!(stats.files_read, 0);
        std::fs::remove_file(&path).unwrap();
        scan.scan();
        std::fs::write(&path, format!("{original}{CODEX_RECORD}\n")).unwrap();
        let (grown, stats) = scan.scan();
        assert_eq!(grown.daily_totals().values().sum::<i64>(), 2290);
        assert_eq!(stats.bytes_read, CODEX_RECORD.len() as u64 + 1);
        std::fs::remove_file(&path).unwrap();
        scan.scan();
        std::fs::write(&path, original.replace("1000", "2000")).unwrap();
        let (quarantined, stats) = scan.scan();
        assert_eq!(quarantined, grown);
        assert!(stats.error.is_some(), "an unmatched restored prefix cannot be recounted");
        assert_eq!(scan.scan().0, grown, "the quarantine survives another cache load");
        std::fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn reactivated_codex_prefix_stays_reserved_while_other_files_advance() {
        let root = temp_dir("codex-reactivated");
        let path = root.join("rollout.jsonl");
        let original = format!("{CODEX}{CODEX_RECORD}\n");
        std::fs::write(&path, &original).unwrap();
        let scan = scanner(Source::Codex, &root);
        let first = scan.scan().0;
        std::fs::remove_file(&path).unwrap();
        scan.scan();
        std::fs::write(&path, &original).unwrap();
        assert_eq!(scan.scan().0, first);
        std::fs::write(&path, original.replace("1000", "2000")).unwrap();
        std::fs::write(root.join("independent.jsonl"), &original).unwrap();
        let (partial, stats) = scan.scan();
        assert!(stats.error.is_some());
        assert_eq!(partial.daily_totals().values().sum::<i64>(), 2440, "the old contribution stays fixed while unrelated usage advances");
        assert_eq!(scan.scan().0, partial, "changed bytes must not become the new accepted checkpoint");
        std::fs::write(&path, format!("{original}{CODEX_RECORD}\n")).unwrap();
        let (resumed, stats) = scan.scan();
        assert!(stats.error.is_none());
        assert_eq!(resumed.daily_totals().values().sum::<i64>(), 3510);
        std::fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn v9_migration_preserves_original_bytes_and_avoids_unowned_archive_overlap() {
        let root = temp_dir("v9-archive-migration");
        let scan = scanner(Source::Codex, &root);
        let path = root.join("returned.jsonl");
        std::fs::write(&path, format!("{CODEX}{CODEX_RECORD}\n")).unwrap();
        let first = scan.scan().0;
        let old = LegacyV9Cache {
            version: 9, files: HashMap::new(), seen: vec![], archive: first.clone(),
            observed_roots: vec![root.to_string_lossy().into()], unknown_file_roots: false,
            checkpoints: HashMap::new(), legacy: None,
        };
        let original = bincode::serialize(&old).unwrap();
        std::fs::write(scan.cache_path.as_ref().unwrap(), &original).unwrap();
        // Model a genuinely old installation, without this test's modern cache sidecar.
        std::fs::remove_file(scan.cache_path.as_ref().unwrap().with_extension("day-v1.json")).unwrap();
        let (upgraded, stats) = scan.scan();
        assert_eq!(upgraded.days, first.days, "old unowned archive rows never add to owned totals");
        assert_eq!(upgraded.projects, first.projects);
        assert_eq!(upgraded.day_buckets, first.day_buckets);
        assert_eq!(upgraded.overlapping_legacy_days, first.days);
        assert_eq!(upgraded.overlapping_legacy_projects, first.projects);
        assert_eq!(stats.error, None, "the legacy floor qualifies older history without making coverage partial");
        assert!(stats.notice.as_deref().is_some_and(|notice| notice.contains("conservative floor")));
        assert!(stats.coverage_through.is_some());
        let saved = scan.load_cache().unwrap();
        assert_eq!(saved.version, CACHE_VERSION);
        assert!(saved.legacy.unwrap().original_cache.is_empty());
        assert_eq!(preserved(&scan, 9), original);
        assert_eq!(std::fs::read(scan.cache_path.as_ref().unwrap()).unwrap(), original);
        assert_eq!(scan.scan().0, upgraded);
        std::fs::remove_file(&path).unwrap();
        assert_eq!(scan.scan().0, upgraded);
        std::fs::write(&path, format!("{CODEX}{CODEX_RECORD}\n{CODEX_RECORD}\n")).unwrap();
        let grown = scan.scan().0;
        assert_eq!(grown.daily_totals().values().sum::<i64>(), 2290);
        assert_eq!(grown.overlapping_legacy_days, first.days);
        assert_eq!(grown.overlapping_legacy_projects, first.projects);
        assert_eq!(scan.scan().0, grown);
        assert_eq!(preserved(&scan, 9), original);
        std::fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn upgrade_never_overwrites_a_different_preserved_original() {
        let root = temp_dir("v9-sidecar-conflict");
        let scan = scanner(Source::Codex, &root);
        let old = LegacyV9Cache {
            version: 9, files: HashMap::new(), seen: vec![], archive: Ledger::default(),
            observed_roots: vec![], unknown_file_roots: false, checkpoints: HashMap::new(), legacy: None,
        };
        let original = bincode::serialize(&old).unwrap();
        std::fs::write(scan.cache_path.as_ref().unwrap(), &original).unwrap();
        let sidecar = scan.cache_path.as_ref().unwrap().with_extension("v9.bin");
        std::fs::write(&sidecar, b"an earlier original").unwrap();
        scan.scan();
        assert_eq!(std::fs::read(&sidecar).unwrap(), b"an earlier original");
        assert_eq!(scan.load_cache().unwrap().legacy.unwrap().original_cache, original, "without a verified copy the bytes stay embedded");
        std::fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn v9_replay_rechecks_previously_consumed_malformed_usage() {
        let root = temp_dir("v9-malformed-replay");
        let scan = scanner(Source::Codex, &root);
        let bad = format!("{}\n", CODEX_RECORD.replace("1000", "\"broken\""));
        std::fs::write(root.join("bad.jsonl"), &bad).unwrap();
        let old = LegacyV9Cache {
            version: 9, files: [("bad.jsonl".into(), FileState { offset: bad.len() as u64, ..Default::default() })].into(),
            seen: vec![], archive: Ledger::default(), observed_roots: vec![], unknown_file_roots: false,
            checkpoints: HashMap::new(), legacy: None,
        };
        let original = bincode::serialize(&old).unwrap();
        std::fs::write(scan.cache_path.as_ref().unwrap(), &original).unwrap();
        let (ledger, stats) = scan.scan();
        assert!(ledger.is_empty());
        assert_eq!(stats.skipped_usage_lines, 1);
        assert!(stats.error.as_deref().is_some_and(|error| error.contains("skipped")));
        assert!(stats.coverage_through.is_none());
        assert_eq!(preserved(&scan, 9), original);
        assert_eq!(scan.scan().1.skipped_usage_lines, 1, "rejection tracking survives restart without recounting");
        std::fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn recognizable_bad_token_shapes_are_rejected_but_empty_codex_events_are_ignored() {
        for (source, line) in [
            (Source::Claude, CLAUDE_A.to_string()),
            (Source::Codex, CODEX_RECORD.to_string()),
        ] {
            for bad in ["null", "\"oops\"", "{}", "-1", "1.5", "1e100"] {
                let mut value: serde_json::Value = serde_json::from_str(&line).unwrap();
                let field = if source == Source::Claude { &mut value["message"]["usage"]["input_tokens"] }
                    else { &mut value["payload"]["usage"]["input_tokens"] };
                *field = serde_json::from_str(bad).unwrap();
                let mut keyer = DayKeyer::default();
                let bytes = serde_json::to_vec(&value).unwrap();
                let outcome = if source == Source::Claude {
                    claude_line(&bytes, &mut ClaudeRecords::default(), &mut keyer, 0.0, crate::util::now_secs())
                } else { codex_line(&bytes, &mut FileState::default(), &mut keyer, 0.0, crate::util::now_secs()) };
                assert!(outcome == LineOutcome::Rejected, "bad token field: {bad}");
            }
        }
        let mut state = FileState::default();
        let empty = br#"{"type": "event_msg", "timestamp": "2026-09-26T12:00:00Z", "payload": {"type": "token_count", "info": null}}"#;
        assert!(codex_line(empty, &mut state, &mut DayKeyer::default(), 0.0, crate::util::now_secs()) == LineOutcome::Ignored);
        assert!(state.ledger.is_empty() && state.fallback.is_empty());
    }

    #[test]
    fn future_usage_stays_before_the_cursor_until_a_later_scan() {
        let root = temp_dir("future-usage");
        let future = crate::util::now_secs() + 3600.0;
        let line = CODEX_RECORD.replace("2026-09-26T10:00:04.000Z", &crate::util::iso(future));
        let path = root.join("future.jsonl");
        std::fs::write(&path, format!("{line}\n")).unwrap();
        let scan = scanner(Source::Codex, &root);
        let (ledger, stats) = scan.scan();
        assert!(ledger.is_empty());
        assert!(stats.error.as_deref().is_some_and(|error| error.contains("deferred")));
        assert_eq!(stats.bytes_read, 0);
        assert_eq!(stats.skipped_usage_lines, 0);
        let mut state = FileState::default();
        let progress = read_lines(&path, 0, |bytes| codex_line(bytes, &mut state, &mut DayKeyer::default(), 0.0, future)).unwrap();
        assert_eq!(progress.offset, line.len() as u64 + 1);
        assert_eq!(state.ledger.daily_totals().values().sum::<i64>(), 1070);
        std::fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn usage_written_while_a_scan_runs_is_counted() {
        let root = temp_dir("usage-during-scan");
        let soon = crate::util::now_secs() + 2.0;
        let line = CODEX_RECORD.replace("2026-09-26T10:00:04.000Z", &crate::util::iso(soon));
        std::fs::write(root.join("soon.jsonl"), format!("{line}\n")).unwrap();
        let (ledger, stats) = scanner(Source::Codex, &root).scan();
        assert_eq!(stats.error, None);
        assert!(stats.coverage_since.is_some());
        assert_eq!(ledger.daily_totals().values().sum::<i64>(), 1070);
        std::fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn a_persistent_scan_error_does_not_rewrite_the_cache_every_scan() {
        let root = temp_dir("persistent-error");
        let future = crate::util::now_secs() + 3600.0;
        let line = CODEX_RECORD.replace("2026-09-26T10:00:04.000Z", &crate::util::iso(future));
        std::fs::write(root.join("future.jsonl"), format!("{line}\n")).unwrap();
        let scan = scanner(Source::Codex, &root);
        assert!(scan.scan().1.error.is_some());
        let cache = root.join("cache.day-v1.json");
        let marked = SystemTime::UNIX_EPOCH + std::time::Duration::from_secs(1_000_000_000);
        std::fs::File::options().write(true).open(&cache).unwrap().set_modified(marked).unwrap();
        for _ in 0..2 {
            assert!(scan.scan().1.error.as_deref().is_some_and(|error| error.contains("deferred")));
        }
        assert_eq!(std::fs::metadata(&cache).unwrap().modified().unwrap(), marked, "an unchanged failing scan rewrote the cache");
        std::fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn malformed_usage_is_persistently_partial_and_breaks_prior_coverage() {
        for (source, name, bad) in [
            (Source::Claude, "claude-malformed", "{\"type\":\"assistant\",\"message\":{\"usage\":BROKEN}}\n".to_string()),
            (Source::Codex, "codex-malformed", format!("{}\n", CODEX_RECORD.replace("1000", "\"broken\""))),
        ] {
            let root = temp_dir(name);
            let scan = scanner(source, &root);
            scan.scan();
            let now = crate::util::now_secs();
            std::fs::write(root.join("cache.coverage.json"), format!("{{\"since\":{},\"through\":{}}}", now - 3600.0, now - 30.0)).unwrap();
            std::fs::write(root.join("bad.jsonl"), &bad).unwrap();
            let (ledger, failed) = scan.scan();
            assert!(ledger.is_empty());
            assert!(failed.error.as_deref().is_some_and(|error| error.contains("skipped")));
            assert!(failed.coverage_through.is_none());
            let (_, next) = scan.scan();
            assert_eq!(next.files_read, 0, "the durable rejection count prevents repeated retries");
            assert!(next.error.as_deref().is_some_and(|error| error.contains("skipped")));
            assert!(next.coverage_since.is_some_and(|since| since >= now), "later clean intervals cannot bridge the skipped record");
            std::fs::remove_dir_all(&root).unwrap();
        }
    }

    #[test]
    fn a_replaced_log_or_a_new_time_zone_is_not_reported_as_lost_usage() {
        let root = temp_dir("unsaved-replaced");
        let mut scan = scanner(Source::Codex, &root);
        scan.horizon_days = 0;
        let log = |count: i64, id: &str| (1..=count).map(|n| format!("{}\n", serde_json::json!({"timestamp": format!("2026-09-21T10:0{n}:00Z"), "type": "event_msg",
            "payload": {"type": "token_count", "note": id, "info": {"last_token_usage": {"input_tokens": 10}, "total_token_usage": {"total_tokens": n * 10}}}}))).collect::<String>();
        let messages = |ledger: &Ledger| ledger.days.values().flat_map(|models| models.values()).map(|counts| counts.requests).sum::<i64>();
        TEST_CACHE_LIMIT.with(|limit| limit.set(10));
        std::fs::write(root.join("a.jsonl"), log(5, "first")).unwrap();
        let (ledger, stats) = scan.scan();
        assert_eq!((messages(&ledger), stats.held_in_memory), (5, true));
        std::fs::write(root.join("a.jsonl"), log(3, "again")).unwrap();
        assert_eq!(messages(&scan.scan().0), 3);
        TEST_CACHE_LIMIT.with(|limit| limit.set(crate::util::DAY_CACHE_LIMIT));
        held_caches().lock().unwrap().get_mut(scan.cache_path.as_ref().unwrap()).unwrap().retry_at = 0.0;
        for _ in 0..2 {
            let (ledger, stats) = scan.scan();
            assert_eq!((messages(&ledger), stats.error), (3, None));
        }
        std::fs::remove_dir_all(root).unwrap();

        let counts = |zone: &str, day: &str, count: i64| UnsavedCounts { zone: Some(zone.into()), requests: [(day.to_string(), count)].into() };
        let mut note = counts("Europe/London", "2026-09-21", 10);
        note.raise_to(&counts("Asia/Tokyo", "2026-09-22", 10));
        assert_eq!(note, counts("Asia/Tokyo", "2026-09-22", 10));
        note.raise_to(&counts("Europe/London", "2026-09-21", 4));
        assert_eq!(note.missing_from(&counts("Europe/London", "2026-09-21", 4)), 6, "a real loss is still reported");
    }

    #[test]
    fn a_cache_over_the_limit_is_held_without_reading_logs_again_and_a_loss_is_reported() {
        let root = temp_dir("cache-too-large");
        let mut scan = scanner(Source::Claude, &root);
        scan.horizon_days = 0;
        let row = |id: usize| format!("{}\n", CLAUDE_A.replace("msg_1", &format!("msg_{id}")));
        let messages = |ledger: &Ledger| ledger.days.values().flat_map(|models| models.values()).map(|counts| counts.requests).sum::<i64>();
        std::fs::write(root.join("a.jsonl"), row(1)).unwrap();
        let (_, stats) = scan.scan();
        assert!(stats.coverage_since.is_some());
        let saved_path = scan.cache_path.as_ref().unwrap().with_extension("day-v1.json");
        let note = scan.cache_path.as_ref().unwrap().with_extension("unsaved.json");
        let durable = std::fs::read(&saved_path).unwrap();

        TEST_CACHE_LIMIT.with(|limit| limit.set(10));
        std::fs::write(root.join("b.jsonl"), row(2)).unwrap();
        let (ledger, stats) = scan.scan();
        assert_eq!(messages(&ledger), 2, "the totals stay visible");
        assert!(stats.persistence_failed && stats.held_in_memory && stats.bytes_read > 0);
        assert_eq!((stats.coverage_since, stats.day_coverage.is_some()), (None, false));
        assert!(stats.error.unwrap().contains("64 MiB"));
        for _ in 0..3 {
            let (ledger, stats) = scan.scan();
            assert_eq!((messages(&ledger), stats.bytes_read, stats.held_in_memory), (2, 0, true), "nothing is read again");
            assert!(stats.error.is_some() && stats.coverage_since.is_none());
        }
        // New usage is still read, and a deleted log stays counted while the app runs.
        std::fs::write(root.join("c.jsonl"), row(3)).unwrap();
        std::fs::remove_file(root.join("b.jsonl")).unwrap();
        assert_eq!(messages(&scan.scan().0), 3);
        assert_eq!(std::fs::read(&saved_path).unwrap(), durable, "the saved history is untouched");
        assert!(note.exists());

        // Under the limit again: the next due attempt saves everything and coverage starts over.
        let release = |scan: &Scanner| held_caches().lock().unwrap().get_mut(scan.cache_path.as_ref().unwrap()).unwrap().retry_at = 0.0;
        TEST_CACHE_LIMIT.with(|limit| limit.set(crate::util::DAY_CACHE_LIMIT));
        assert!(scan.scan().1.held_in_memory, "the save is not tried again before its time");
        release(&scan);
        let resumed_at = crate::util::now_secs();
        let (ledger, stats) = scan.scan();
        assert_eq!((messages(&ledger), stats.error.clone(), stats.held_in_memory), (3, None, false));
        assert!(stats.coverage_since.is_some_and(|since| since >= resumed_at), "the gap is not covered");
        assert!(!note.exists());

        // Stopping while held loses a message whose log is gone by the next start: say so.
        TEST_CACHE_LIMIT.with(|limit| limit.set(10));
        std::fs::write(root.join("d.jsonl"), format!("{}{}", row(4), row(5))).unwrap();
        assert_eq!(messages(&scan.scan().0), 5);
        held_caches().lock().unwrap().remove(scan.cache_path.as_ref().unwrap());
        TEST_CACHE_LIMIT.with(|limit| limit.set(crate::util::DAY_CACHE_LIMIT));
        std::fs::remove_file(root.join("d.jsonl")).unwrap();
        for _ in 0..2 {
            let (ledger, stats) = scan.scan();
            assert_eq!(messages(&ledger), 3);
            assert!(stats.error.unwrap().starts_with("2 usage message(s) could not be saved"));
        }
        std::fs::write(root.join("d.jsonl"), format!("{}{}", row(4), row(5))).unwrap();
        let (ledger, stats) = scan.scan();
        assert_eq!((messages(&ledger), stats.error), (5, None), "the log came back");
        std::fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn failed_cache_write_retains_previous_bytes_and_reports_partial() {
        let root = temp_dir("cache-save-failure");
        let scan = scanner(Source::Claude, &root);
        std::fs::write(root.join("a.jsonl"), format!("{CLAUDE_A}\n")).unwrap();
        let first = scan.scan().0;
        let cache_path = scan.cache_path.as_ref().unwrap().with_extension("day-v1.json");
        let before = std::fs::read(&cache_path).unwrap();
        let blocker = cache_path.with_extension(format!("tmp-{}", std::process::id()));
        std::fs::create_dir(&blocker).unwrap();
        scan.certify_scan(crate::util::now_secs() - 600.0, 0.0).unwrap();
        let coverage = scan.cache_path.as_ref().unwrap().with_extension("coverage.json");
        let checkpoint = std::fs::read(&coverage).unwrap();
        std::fs::remove_file(&coverage).unwrap();
        std::fs::create_dir(&coverage).unwrap();
        std::fs::write(coverage.join("blocked"), &checkpoint).unwrap();
        std::fs::write(root.join("b.jsonl"), format!("{}\n", CLAUDE_A.replace("msg_1", "msg_2"))).unwrap();
        let failed_at = crate::util::now_secs();
        let (observed, stats) = scan.scan();
        assert_eq!(observed.daily_totals().values().sum::<i64>(), first.daily_totals().values().sum::<i64>() * 2);
        assert!(stats.error.as_deref().is_some_and(|error| error.contains("save civil-day cache")));
        assert!(stats.persistence_failed);
        assert!(stats.coverage_through.is_none());
        assert_eq!(std::fs::read(&cache_path).unwrap(), before, "failed atomic writes preserve the durable cache");
        std::fs::remove_dir(&blocker).unwrap();
        std::fs::remove_dir_all(&coverage).unwrap();
        std::fs::write(&coverage, checkpoint).unwrap();
        let (recovered, next) = scan.scan();
        assert_eq!(recovered, observed, "retry consumes only the uncommitted suffix");
        assert!(next.coverage_since.is_some_and(|since| since >= failed_at),
            "even failed cache writes plus failed sidecar removal must break coverage continuity");
        std::fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn failed_coverage_write_does_not_certify_a_durable_interval() {
        let root = temp_dir("coverage-save-failure");
        let scan = scanner(Source::Claude, &root);
        std::fs::create_dir(root.join("cache.coverage.json")).unwrap();
        let (_, stats) = scan.scan();
        assert!(stats.error.as_deref().is_some_and(|error| error.contains("coverage")));
        assert!(stats.coverage_through.is_none());
        assert!(scan.cache_path.as_ref().unwrap().with_extension("day-v1.json").is_file());
        std::fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn failed_enumeration_cannot_rejoin_an_unremovable_coverage_checkpoint() {
        let base = temp_dir("enumeration-coverage-failure");
        let root = base.join("logs");
        std::fs::create_dir(&root).unwrap();
        std::fs::write(root.join("a.jsonl"), format!("{CLAUDE_A}\n")).unwrap();
        let mut scan = scanner(Source::Claude, &root);
        scan.cache_path = Some(base.join("cache.bin"));
        let original = scan.scan().0;
        let earlier = crate::util::now_secs() - 600.0;
        scan.certify_scan(earlier, 0.0).unwrap();
        let coverage = base.join("cache.coverage.json");
        let checkpoint = std::fs::read(&coverage).unwrap();
        std::fs::remove_file(&coverage).unwrap();
        std::fs::create_dir(&coverage).unwrap(); // remove_file cannot delete this checkpoint location.
        std::fs::write(coverage.join("blocked"), &checkpoint).unwrap();
        std::fs::rename(&root, base.join("saved-logs")).unwrap();
        std::fs::write(&root, b"not a directory").unwrap();
        let failed_at = crate::util::now_secs();
        let (retained, failed) = scan.scan();
        assert_eq!(retained, original);
        assert!(failed.error.is_some());
        assert!(failed.coverage_through.is_none());
        std::fs::remove_file(&root).unwrap();
        std::fs::rename(base.join("saved-logs"), &root).unwrap();
        std::fs::remove_dir_all(&coverage).unwrap();
        std::fs::write(&coverage, &checkpoint).unwrap();
        let (recovered, next) = scan.scan();
        assert_eq!(recovered, original);
        assert!(next.error.is_none());
        assert!(next.coverage_since.is_some_and(|since| since >= failed_at),
            "a failed listing cannot be hidden by an old checkpoint within 900 seconds");
        std::fs::remove_dir_all(&base).unwrap();
    }

    #[test]
    fn failed_cache_read_cannot_rejoin_an_unremovable_coverage_checkpoint() {
        let root = temp_dir("cache-read-coverage-failure");
        let scan = scanner(Source::Claude, &root);
        let cache = scan.cache_path.as_ref().unwrap().with_extension("day-v1.json");
        std::fs::write(root.join("a.jsonl"), format!("{CLAUDE_A}\n")).unwrap();
        let original = scan.scan().0;
        scan.certify_scan(crate::util::now_secs() - 600.0, 0.0).unwrap();
        let saved_cache = std::fs::read(&cache).unwrap();
        let coverage = scan.cache_path.as_ref().unwrap().with_extension("coverage.json");
        let checkpoint = std::fs::read(&coverage).unwrap();
        std::fs::remove_file(&cache).unwrap();
        std::fs::create_dir(&cache).unwrap();
        std::fs::remove_file(&coverage).unwrap();
        std::fs::create_dir(&coverage).unwrap();
        std::fs::write(coverage.join("blocked"), &checkpoint).unwrap();
        let failed_at = crate::util::now_secs();
        let (_, failed) = scan.scan();
        assert!(failed.error.is_some());
        std::fs::remove_dir(&cache).unwrap();
        std::fs::write(&cache, saved_cache).unwrap();
        std::fs::remove_dir_all(&coverage).unwrap();
        std::fs::write(&coverage, checkpoint).unwrap();
        let (recovered, next) = scan.scan();
        assert_eq!(recovered, original);
        assert!(next.error.is_none());
        assert!(next.coverage_since.is_some_and(|since| since >= failed_at),
            "a cache read failure cannot leave the previous complete interval joinable");
        std::fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn codex_session_moved_to_archive_is_not_counted_twice() {
        let root = temp_dir("codexmove");
        let (sessions, archived) = (root.join("sessions"), root.join("archived_sessions"));
        std::fs::create_dir_all(&sessions).unwrap();
        std::fs::create_dir_all(&archived).unwrap();
        std::fs::write(sessions.join("rollout-1.jsonl"), format!("{CODEX}{CODEX_RECORD}\n")).unwrap();
        let scan = Scanner { source: Source::Codex, roots: vec![sessions.clone(), archived.clone()], cache_path: Some(root.join("cache.bin")), horizon_days: 100_000, background: false };
        let (first, _) = scan.scan();
        std::fs::rename(sessions.join("rollout-1.jsonl"), archived.join("rollout-1.jsonl")).unwrap();
        let (second, stats) = scan.scan();
        assert_eq!(second.daily_totals(), first.daily_totals());
        assert_eq!(stats.files_read, 0, "same name, same size: nothing to re-read");
        let _ = std::fs::remove_dir_all(&root);
    }

    fn set_modified(path: &Path, time: SystemTime) {
        std::fs::File::options().write(true).open(path).unwrap().set_modified(time).unwrap();
    }

    #[test]
    fn settled_unchanged_transcripts_are_neither_resampled_nor_rewritten() {
        let root = temp_dir("settled-stamps");
        let path = root.join("a.jsonl");
        std::fs::write(&path, format!("{CLAUDE_A}\n")).unwrap();
        let settled = SystemTime::now() - std::time::Duration::from_secs(3_600);
        set_modified(&path, settled);
        let scan = scanner(Source::Claude, &root);
        let (first, _) = scan.scan();
        let stamps = root.join("cache.stamps.bin");
        assert!(stamps.exists(), "a settled transcript is stamped");
        let cache = root.join("cache.day-v1.json");
        let marker = SystemTime::now() - std::time::Duration::from_secs(7_200);
        set_modified(&cache, marker);
        let (again, stats) = scan.scan();
        assert_eq!(stats.files_read, 0);
        assert_eq!(again.daily_totals(), first.daily_totals());
        assert_eq!(std::fs::metadata(&cache).unwrap().modified().unwrap(), marker, "an unchanged cache is not rewritten");
        // Unchanged size and time mean nothing wrote the file, so its prefix is not sampled: a
        // same-length edit that also restores the old time goes unseen until the time moves.
        let changed = CLAUDE_A.replace("msg_1", "msg_9").replace("\"input_tokens\":10", "\"input_tokens\":20");
        std::fs::write(&path, format!("{changed}\n")).unwrap();
        set_modified(&path, settled);
        let (unsampled, stats) = scan.scan();
        assert_eq!(stats.files_read, 0);
        assert_eq!(unsampled.daily_totals(), first.daily_totals());
        set_modified(&path, settled + std::time::Duration::from_secs(1));
        let (after, stats) = scan.scan();
        assert_eq!(stats.files_read, 1);
        let day = crate::util::day_key(crate::util::parse_timestamp_str("2026-09-26T12:00:00Z").unwrap());
        assert_eq!(after.daily_totals()[&day], 280);
        // An unreadable sidecar only costs a full sampling pass; it is then rewritten.
        std::fs::write(&stamps, b"corrupt").unwrap();
        let (resampled, stats) = scan.scan();
        assert!(stats.error.is_none());
        assert_eq!(stats.files_read, 0);
        assert_eq!(resampled.daily_totals(), after.daily_totals());
        assert!(bincode::deserialize::<StampFile>(&std::fs::read(&stamps).unwrap()).is_ok());
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn a_just_written_transcript_is_resampled_even_if_size_and_time_repeat() {
        let root = temp_dir("racy-stamps");
        let path = root.join("a.jsonl");
        std::fs::write(&path, format!("{CLAUDE_A}\n")).unwrap();
        let fresh = std::fs::metadata(&path).unwrap().modified().unwrap();
        let scan = scanner(Source::Claude, &root);
        let (before, _) = scan.scan();
        // A rewrite within the same timestamp tick keeps both size and time, so no stamp was kept.
        let changed = CLAUDE_A.replace("msg_1", "msg_9").replace("\"input_tokens\":10", "\"input_tokens\":20");
        std::fs::write(&path, format!("{changed}\n")).unwrap();
        set_modified(&path, fresh);
        let (after, stats) = scan.scan();
        assert_eq!(stats.files_read, 1);
        let day = crate::util::day_key(crate::util::parse_timestamp_str("2026-09-26T12:00:00Z").unwrap());
        assert_eq!(before.daily_totals()[&day], 135);
        assert_eq!(after.daily_totals()[&day], 280);
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn a_truncated_file_resets_alone() {
        let root = temp_dir("truncate");
        std::fs::write(root.join("a.jsonl"), format!("{CODEX}{CODEX_RECORD}\n")).unwrap();
        std::fs::write(root.join("b.jsonl"), format!("{CODEX}{CODEX_RECORD}\n")).unwrap();
        let scan = scanner(Source::Codex, &root);
        let (both, _) = scan.scan();
        std::fs::write(root.join("a.jsonl"), "").unwrap();
        let (after, stats) = scan.scan();
        assert!(!stats.rebuilt);
        let day = crate::util::day_key(crate::util::parse_timestamp_str("2026-09-26T10:00:00Z").unwrap());
        assert_eq!(after.daily_totals()[&day] * 2, both.daily_totals()[&day], "b keeps its count; a starts over");
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn prefilter_rejects_other_lines_quickly() {
        assert!(!codex_candidate(br#"{"timestamp":"x","ordinal":1,"type":"response_item","payload":{"type":"message","content":"token_count"}}"#));
        assert!(codex_candidate(br#"{"timestamp":"x","ordinal":1,"type":"turn_context","payload":{"model":"m"}}"#));
        assert!(codex_candidate(br#"{"type":"turn_context","timestamp":"x"}"#));
    }

    #[test]
    fn codex_projects_follow_cwd_and_reconcile_with_model_totals() {
        let root = temp_dir("projects");
        std::fs::write(root.join("rollout.jsonl"), format!("{CODEX}{CODEX_RECORD}\n")).unwrap();
        let (ledger, _) = scanner(Source::Codex, &root).scan();
        let day = crate::util::day_key(crate::util::parse_timestamp_str("2026-09-26T10:00:00Z").unwrap());
        assert_eq!(ledger.projects[&day]["x"], ledger.daily_totals()[&day]);
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn claude_project_is_taken_from_usage_line_cwd() {
        let root = temp_dir("claude-project");
        let line = CLAUDE_A.replace("\"parentUuid\":null,", "\"parentUuid\":null,\"cwd\":\"C:/Users/Person/Developer/meter\",");
        std::fs::write(root.join("a.jsonl"), format!("{line}\n")).unwrap();
        let (ledger, _) = scanner(Source::Claude, &root).scan();
        let day = crate::util::day_key(crate::util::parse_timestamp_str("2026-09-26T12:00:00Z").unwrap());
        assert_eq!(ledger.projects[&day]["meter"], 135);
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn missing_root_preserves_last_good_ledger_and_reports_error() {
        let base = temp_dir("missing-root");
        let logs = base.join("logs");
        std::fs::create_dir_all(&logs).unwrap();
        std::fs::write(logs.join("a.jsonl"), format!("{CLAUDE_A}\n")).unwrap();
        let scan = Scanner { source: Source::Claude, roots: vec![logs.clone()], cache_path: Some(base.join("cache.bin")), horizon_days: 100_000, background: false };
        let (first, _) = scan.scan();
        std::fs::remove_dir_all(&logs).unwrap();
        let (later, stats) = scan.scan();
        assert_eq!(later.daily_totals(), first.daily_totals());
        assert!(stats.error.is_some());
        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn missing_one_root_keeps_file_states_without_archiving_or_double_counting() {
        let base = temp_dir("partial-roots");
        let (first_root, second_root) = (base.join("first"), base.join("second"));
        std::fs::create_dir_all(&first_root).unwrap();
        std::fs::create_dir_all(&second_root).unwrap();
        std::fs::write(first_root.join("a.jsonl"), format!("{CLAUDE_A}\n")).unwrap();
        std::fs::write(second_root.join("b.jsonl"), format!("{}\n", CLAUDE_A.replace("msg_1", "msg_2"))).unwrap();
        let scan = Scanner { source: Source::Claude, roots: vec![first_root, second_root.clone()], cache_path: Some(base.join("cache.bin")), horizon_days: 100_000, background: false };
        let (complete, _) = scan.scan();
        let hidden = base.join("hidden");
        std::fs::rename(&second_root, &hidden).unwrap();
        let (partial, stats) = scan.scan();
        assert!(stats.error.as_deref().unwrap().contains("partial"));
        assert_eq!(partial.daily_totals(), complete.daily_totals());
        let saved = scan.load_cache().unwrap();
        assert_eq!(saved.files.len(), 2, "missing files remain live in the cache");
        assert!(saved.archive.is_empty(), "missing files must not become deleted history");
        std::fs::rename(&hidden, &second_root).unwrap();
        let (restored, stats) = scan.scan();
        assert!(stats.error.is_none());
        assert_eq!(restored.daily_totals(), complete.daily_totals());
        assert_eq!(stats.files_read, 0);
        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn claude_roots_list_default_first_then_other_folders_with_transcripts() {
        let base = temp_dir("claude-roots");
        let (default, work, fresh) = (base.join(".claude"), base.join(".claude-work"), base.join(".claude-fresh"));
        std::fs::create_dir_all(work.join("projects")).unwrap();
        std::fs::create_dir_all(&fresh).unwrap();
        let default_respelled = PathBuf::from(format!("{}/", default.to_string_lossy().to_uppercase()));
        let roots = claude_roots(default.clone(), [default_respelled, work.clone(), fresh, work.join("")]);
        assert_eq!(roots, vec![default.join("projects"), work.join("projects")]);
        assert_eq!(roots[0].to_string_lossy(), default.join("projects").to_string_lossy(), "the default keeps its spelling, so its cache keys");
        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn claude_sign_in_folders_add_without_rescan_and_count_each_message_once() {
        let base = temp_dir("claude-folders");
        let (default, work) = (base.join(".claude"), base.join(".claude-work"));
        std::fs::create_dir_all(default.join("projects").join("p")).unwrap();
        std::fs::write(default.join("projects").join("p").join("a.jsonl"), format!("{CLAUDE_A}\n")).unwrap();
        let before = Scanner { source: Source::Claude, roots: claude_roots(default.clone(), [base.join(".claude-none")]), cache_path: Some(base.join("cache.bin")), horizon_days: 100_000, background: false };
        let (first, _) = before.scan();
        let keys: Vec<String> = before.load_cache().unwrap().files.into_keys().collect();
        // Another sign-in's folder holds a copy of msg_1 (a copied folder) and its own msg_3.
        std::fs::create_dir_all(work.join("projects").join("p")).unwrap();
        std::fs::write(work.join("projects").join("p").join("b.jsonl"), format!("{CLAUDE_A}\n{}\n", CLAUDE_A.replace("msg_1", "msg_3"))).unwrap();
        let after = Scanner { roots: claude_roots(default.clone(), [work.clone()]), ..before };
        let (second, stats) = after.scan();
        assert!(stats.error.is_none() && !stats.rebuilt);
        assert_eq!((stats.files, stats.files_read), (2, 1), "existing transcripts are not read again");
        let day = crate::util::day_key(crate::util::parse_timestamp_str("2026-09-26T12:00:00Z").unwrap());
        assert_eq!(first.days[&day]["claude-opus-5-5"].requests, 1);
        assert_eq!(second.days[&day]["claude-opus-5-5"].requests, 2, "msg_1 counts once across folders");
        let cache = after.load_cache().unwrap();
        assert!(keys.iter().all(|key| cache.files.contains_key(key)), "default folder files keep their cache keys");
        // Signing out drops the folder and archives its totals; signing back in reads it again
        // without counting its messages twice.
        let signed_out = Scanner { roots: claude_roots(default.clone(), [base.join(".claude-none")]), ..after };
        let (out, stats) = signed_out.scan();
        assert!(stats.error.is_none());
        assert_eq!(out.daily_totals(), second.daily_totals());
        let signed_in = Scanner { roots: claude_roots(default, [work]), ..signed_out };
        let (back, stats) = signed_in.scan();
        assert!(stats.error.is_none());
        assert_eq!(back.daily_totals(), second.daily_totals());
        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn codex_archive_root_can_disappear_and_return_without_duplicate_usage() {
        let base = temp_dir("codex-partial-root");
        let (sessions, archived) = (base.join("sessions"), base.join("archived_sessions"));
        std::fs::create_dir_all(&sessions).unwrap();
        std::fs::create_dir_all(&archived).unwrap();
        std::fs::write(archived.join("rollout.jsonl"), format!("{CODEX}{CODEX_RECORD}\n")).unwrap();
        let scan = Scanner { source: Source::Codex, roots: vec![sessions, archived.clone()], cache_path: Some(base.join("cache.bin")), horizon_days: 100_000, background: false };
        let (complete, _) = scan.scan();
        let hidden = base.join("hidden");
        std::fs::rename(&archived, &hidden).unwrap();
        let (partial, stats) = scan.scan();
        assert!(stats.error.is_some());
        assert_eq!(partial.daily_totals(), complete.daily_totals());
        std::fs::rename(&hidden, &archived).unwrap();
        let (restored, stats) = scan.scan();
        assert!(stats.error.is_none());
        assert_eq!(restored.daily_totals(), complete.daily_totals());
        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn never_created_codex_archive_root_does_not_force_partial_coverage() {
        let base = temp_dir("codex-no-archive");
        let sessions = base.join("sessions");
        std::fs::create_dir_all(&sessions).unwrap();
        std::fs::write(sessions.join("rollout.jsonl"), format!("{CODEX}{CODEX_RECORD}\n")).unwrap();
        let scan = Scanner { source: Source::Codex, roots: vec![sessions.clone(), base.join("archived_sessions")], cache_path: Some(base.join("cache.bin")), horizon_days: 100_000, background: false };
        let (first, stats) = scan.scan();
        assert!(stats.error.is_none());
        assert!(!first.is_empty());
        let (again, stats) = scan.scan();
        assert!(stats.error.is_none());
        assert_eq!(again.daily_totals(), first.daily_totals());
        assert_eq!(scan.load_cache().unwrap().observed_roots, vec![sessions.to_string_lossy().into_owned()]);
        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn v6_cache_keeps_unknown_file_roots_until_complete_listing() {
        let base = temp_dir("migrate-v6-roots");
        let sessions = base.join("sessions");
        std::fs::create_dir_all(&sessions).unwrap();
        let mut ledger = Ledger::default();
        ledger.add("2026-09-26", "gpt-6-sol", &Counts { input: 10, ..Default::default() });
        ledger.add_project("2026-09-26", "retained-project", 10);
        let old = LegacyV6Cache { version: 6, files: [("rollout.jsonl".into(), FileState { ledger, ..Default::default() })].into(), seen: vec![], archive: Ledger::default() };
        let path = base.join("cache.bin");
        std::fs::write(&path, bincode::serialize(&old).unwrap()).unwrap();
        let archived = base.join("archived_sessions");
        let scan = Scanner { source: Source::Codex, roots: vec![sessions, archived.clone()], cache_path: Some(path), horizon_days: 100_000, background: false };
        let (partial, stats) = scan.scan();
        assert!(stats.error.as_deref().unwrap().contains("partial"));
        assert_eq!(partial.daily_totals()["2026-09-26"], 10);
        assert_eq!(partial.projects["2026-09-26"]["retained-project"], 10);
        assert!(scan.load_cache().unwrap().unknown_file_roots);
        assert_eq!(preserved(&scan, 6), bincode::serialize(&old).unwrap());
        std::fs::create_dir_all(&archived).unwrap();
        let (complete, stats) = scan.scan();
        assert!(stats.notice.as_deref().is_some_and(|notice| notice.contains("conservative floor")));
        assert_eq!(complete.daily_totals(), partial.daily_totals());
        assert!(!scan.load_cache().unwrap().unknown_file_roots);
        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn v7_cache_keeps_history_and_root_observations_on_checkpoint_upgrade() {
        let base = temp_dir("migrate-v7-checkpoints");
        let path = base.join("cache.bin");
        let mut ledger = Ledger::default();
        ledger.add("2026-09-26", "gpt-6-sol", &Counts { input: 10, ..Default::default() });
        ledger.add_project("2026-09-26", "retained-project", 10);
        let old = LegacyV7Cache {
            version: 7,
            files: [("rollout.jsonl".into(), FileState { ledger, ..Default::default() })].into(),
            seen: vec![], archive: Ledger::default(),
            observed_roots: vec!["observed".into()], unknown_file_roots: false,
        };
        std::fs::write(&path, bincode::serialize(&old).unwrap()).unwrap();
        let scan = scanner(Source::Codex, &base);
        let upgraded = scan.load_cache().unwrap();
        assert_eq!(upgraded.version, CACHE_VERSION);
        assert_eq!(upgraded.ledger().daily_totals()["2026-09-26"], 10);
        assert_eq!(upgraded.ledger().projects["2026-09-26"]["retained-project"], 10);
        assert!(upgraded.files.is_empty(), "old offsets must not suppress the backfill");
        assert_eq!(upgraded.legacy.as_ref().unwrap().original_cache, bincode::serialize(&old).unwrap());
        assert_eq!(upgraded.observed_roots, vec!["observed"]);
        assert!(upgraded.checkpoints.is_empty());
        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn newer_legacy_generation_revokes_missing_project_detail() {
        let base = temp_dir("legacy-generation-projects");
        let scan = scanner(Source::Claude, &base);
        let path = scan.cache_path.as_ref().unwrap();
        let mut original = Cache { version: CACHE_VERSION, ..Default::default() };
        original.archive.add("corrected", "synthetic", &Counts { input: 200, ..Default::default() });
        original.archive.add_project("corrected", "Stale", 200);
        original.archive.add("project-only", "synthetic", &Counts { output: 80, ..Default::default() });
        std::fs::write(path, bincode::serialize(&original).unwrap()).unwrap();
        let mut saved = Cache { version: CACHE_VERSION, ..Default::default() };
        saved.archive.overlapping_legacy_days = original.archive.days.clone();
        saved.archive.overlapping_legacy_projects = original.archive.projects.clone();
        saved.archive.overlapping_legacy_projects.insert("omitted".into(), [("Keep".into(), 7)].into());
        scan.save_cache(&saved, None).unwrap();
        original.archive.days.get_mut("corrected").unwrap().get_mut("synthetic").unwrap().input = 10;
        original.archive.projects.clear();
        original.archive.days.remove("project-only");
        original.archive.add_project("project-only", "New zero", 0);
        std::fs::write(path, bincode::serialize(&original).unwrap()).unwrap();
        let (loaded, changed, _) = scan.read_cache().unwrap();
        assert!(changed);
        assert_eq!(loaded.archive.overlapping_legacy_days["corrected"]["synthetic"].input, 10);
        assert!(!loaded.archive.overlapping_legacy_projects.contains_key("corrected"));
        assert!(!loaded.archive.overlapping_legacy_days.contains_key("project-only"));
        assert_eq!(loaded.archive.overlapping_legacy_projects["project-only"]["New zero"], 0);
        assert_eq!(loaded.archive.overlapping_legacy_projects["omitted"]["Keep"], 7);
        scan.save_cache(&loaded, None).unwrap();
        assert_eq!(scan.read_cache().unwrap().0.ledger(), loaded.ledger());
        let _ = std::fs::remove_dir_all(base);
    }

    #[test]
    fn invalid_cache_is_reported_and_never_overwritten() {
        let base = temp_dir("invalid-cache");
        let path = base.join("cache.bin");
        std::fs::write(base.join("a.jsonl"), format!("{CLAUDE_A}\n")).unwrap();
        let scan = scanner(Source::Claude, &base);
        let (first, _) = scan.scan();
        assert!(!first.is_empty());
        std::fs::remove_file(base.join("a.jsonl")).unwrap();
        let (archived, _) = scan.scan();
        assert_eq!(archived.daily_totals(), first.daily_totals());
        let canonical = path.with_extension("day-v1.json");
        let good_cache = std::fs::read(&canonical).unwrap();
        for bytes in [b"corrupt".to_vec(), serde_json::to_vec(&DayCache { day_version:2, cache:Cache { version:CACHE_VERSION, ..Default::default() },source_generations:vec![], pending_hour_replay: None }).unwrap()] {
            std::fs::write(&canonical, &bytes).unwrap();
            let (ledger, stats) = scan.scan();
            assert!(ledger.is_empty(), "unavailable saved history must not appear complete");
            assert!(stats.error.as_deref().unwrap().contains("cache"));
            assert_eq!(std::fs::read(&canonical).unwrap(), bytes, "scanner must preserve the cache for recovery");
        }
        std::fs::write(&canonical, good_cache).unwrap();
        let (recovered, stats) = scan.scan();
        assert!(stats.error.is_none());
        assert_eq!(recovered.daily_totals(), archived.daily_totals());
        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn coverage_begins_at_first_scan_and_does_not_bridge_offline_gaps() {
        let base = temp_dir("coverage-bounds");
        let scan = scanner(Source::Claude, &base);
        assert_eq!(scan.certify_scan(1000.0, 0.0).unwrap(), 1000.0);
        assert_eq!(scan.certify_scan(1300.0, 0.0).unwrap(), 1000.0);
        assert_eq!(scan.certify_scan(10_000.0, 0.0).unwrap(), 10_000.0);
        assert_eq!(scan.certify_scan(10_300.0, 0.0).unwrap(), 10_000.0);
        // Simulate a new process: disk evidence alone cannot prove that every intervening
        // attempt succeeded, because a prior process could have been unable to invalidate it.
        coverage_continuity().lock().unwrap().remove(&base.join("cache.coverage.json"));
        assert_eq!(scan.certify_scan(10_400.0, 0.0).unwrap(), 10_400.0);
        assert_eq!(scan.certify_scan(10_500.0, 0.0).unwrap(), 10_400.0);
        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn v5_cache_keeps_deleted_transcript_day_totals() {
        let base = temp_dir("migrate-v5");
        let mut days = std::collections::BTreeMap::new();
        days.insert("2026-09-26".into(), [("opus".into(), Counts { input: 10, ..Default::default() })].into());
        let old = LegacyCache { version: 5, files: HashMap::new(), seen: vec![],
            archive: LegacyLedger { days, hours: Default::default(), fine: Default::default() } };
        let path = base.join("cache.bin");
        std::fs::write(&path, bincode::serialize(&old).unwrap()).unwrap();
        let scan = Scanner { source: Source::Claude, roots: vec![base.clone()], cache_path: Some(path), horizon_days: 100_000, background: false };
        let cache = scan.load_cache().unwrap();
        assert_eq!(cache.version, CACHE_VERSION);
        assert_eq!(cache.ledger().daily_totals()["2026-09-26"], 10);
        let _ = std::fs::remove_dir_all(&base);
    }
}

#[cfg(test)]
mod day_coverage_tests {
    use super::*;
    #[test]
    fn empty_scan_context_survives_and_timezone_change_breaks_daily_only() {
        let path=std::env::temp_dir().join(format!("aimeter-day-proof-{}",uuid::Uuid::new_v4()));
        let scan=Scanner{source:Source::Claude,roots:vec![],cache_path:Some(path),horizon_days:0,background:false};
        let context=|zone:&str| crate::activity::DayContext{time_zone:zone.into(),reconstruction:false};
        assert_eq!(scan.certify_day_scan(1000.0,1000.0,Some(context("UTC"))).unwrap().since,1000.0);
        assert_eq!(scan.certify_day_scan(1300.0,1000.0,Some(context("UTC"))).unwrap().since,1000.0);
        assert_eq!(scan.certify_day_scan(1400.0,1000.0,Some(context("America/New_York"))).unwrap().since,1400.0);
        assert!(scan.certify_day_scan(1500.0,1000.0,None).is_none());
        assert_eq!(scan.certify_day_scan(1600.0,1000.0,Some(context("UTC"))).unwrap().since,1600.0);
        scan.invalidate_coverage();
    }
}
