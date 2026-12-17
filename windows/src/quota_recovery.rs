//! Explicit local replay. Receipts do not identify a signed-in account or affect live quota.
use crate::claude_cooldown::sha256;
use crate::util::{codex_home, json_number, roaming_app_data};
use memchr::{memchr, memmem};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::{HashMap, HashSet};
use std::fs::{self, File, Metadata, OpenOptions};
use std::io::{self, Read, Seek, SeekFrom};
use std::path::{Component, Path, PathBuf};
use std::time::SystemTime;
use uuid::Uuid;

const MIB: usize = 1024 * 1024;
const MAX_BUDGET: usize = 512 * MIB;
const MAX_LINE: usize = MIB;
const MAX_DESKTOP: usize = 4 * MIB;
const MAX_FILES: usize = 4096;
const MAX_ENTRIES: usize = 30_000;
const MAX_DEPTH: usize = 12;
const MAX_SERIES: usize = 128;
const MAX_POINTS: usize = 20_000;
const MAX_PENDING: usize = 256;
const MAX_GUIDE_SECS: f64 = 3600.0;
const RETENTION: f64 = 400.0 * 86_400.0;
const TOKEN_MARKER: &[u8] = b"\"token_count\"";
const SESSION_MARKER: &[u8] = b"\"session_meta\"";

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct RecoveredSeries {
    pub id: String,
    pub provider: String,
    pub title: String,
    pub minutes: i64,
    pub points: Vec<RecoveredPoint>,
    pub estimates: Vec<EstimatedPoint>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct RecoveredPoint {
    pub time: f64,
    pub used: f64,
    pub reset: Option<f64>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct EstimatedPoint {
    pub time: f64,
    pub used: f64,
    pub segment: String,
}

#[derive(Debug, Default, PartialEq)]
pub struct RecoveryResult {
    pub series: Vec<RecoveredSeries>,
    pub bytes_read: usize,
    pub files_read: usize,
    pub invalid_records: usize,
    pub unreadable_files: usize,
    pub limited: bool,
}

pub(crate) fn recover(maximum_bytes: usize, now: f64) -> RecoveryResult {
    recover_from(&codex_home(), &roaming_app_data(), maximum_bytes, now)
}

fn recover_from(codex: &Path, roaming: &Path, maximum_bytes: usize, now: f64) -> RecoveryResult {
    let budget = maximum_bytes.min(MAX_BUDGET);
    let mut recovery = Recovery { budget, now, ..Recovery::default() };
    read_desktop(&roaming.join("Claude").join("plan-usage-history.json"), &mut recovery);

    let mut candidates = Vec::new();
    let mut visited = 0;
    for subdir in ["sessions", "archived_sessions"] {
        let root = codex.join(subdir);
        match pin_directories(&root) {
            Ok(_pins) => discover(&root, 0, &mut visited, &mut candidates, &mut recovery),
            Err(error) if error.kind() == io::ErrorKind::NotFound => (),
            Err(_) => recovery.result.unreadable_files += 1,
        }
        if visited >= MAX_ENTRIES || candidates.len() >= MAX_FILES {
            recovery.result.limited = true;
            break;
        }
    }
    candidates.sort_by(|a, b| b.modified.cmp(&a.modified).then_with(|| a.path.cmp(&b.path)));
    for candidate in candidates {
        if recovery.remaining() == 0 || recovery.full() {
            recovery.result.limited = true;
            break;
        }
        let cap = recovery.remaining().min((budget / 8).max(8 * MIB));
        if read_codex(&candidate.path, cap, &mut recovery).is_err() {
            recovery.result.unreadable_files += 1;
        }
    }
    recovery.finish()
}

#[derive(Clone, Copy, Debug, Eq, Hash, PartialEq)]
enum Slot {
    Primary,
    Secondary,
}
impl Slot {
    fn name(self) -> &'static str {
        match self {
            Self::Primary => "primary",
            Self::Secondary => "secondary",
        }
    }
}

#[derive(Clone, Eq, Hash, PartialEq)]
enum Scope {
    Codex { plan: Option<&'static str>, bucket: Option<String>, slot: Slot, minutes: i64 },
    Claude { org: Uuid, slot: Slot },
}
impl Scope {
    fn series(&self) -> Option<RecoveredSeries> {
        let (id, provider, title, minutes) = match self {
            Self::Codex { plan, bucket, slot, minutes } => {
                let slot = slot.name();
                let id = fingerprint(
                    format!("{}/{}/{slot}/{minutes}", plan.unwrap_or(""), bucket.as_deref().unwrap_or("")).as_bytes(),
                )?;
                let window = match minutes {
                    300 => "5 hours".into(),
                    10_080 => "Week".into(),
                    _ => format!("{minutes} minutes"),
                };
                let limit = match bucket.as_deref() {
                    Some("codex") => window,
                    Some(bucket) => format!("Other limit · {window} · {}", &fingerprint(bucket.as_bytes())?[..6]),
                    None => format!("Unknown limit · {window}"),
                };
                let plan = plan.map(|p| format!(" · {p}")).unwrap_or_default();
                (
                    format!("codex/{id}"),
                    "codex",
                    format!("Codex session logs · {limit}{plan} · {slot} · account unverified"),
                    *minutes,
                )
            }
            Self::Claude { org, slot } => {
                // Case changes in a provider UUID do not change the organization fingerprint.
                let organization = fingerprint(org.to_string().to_ascii_uppercase().as_bytes())?;
                let (key, minutes, label) = match slot {
                    Slot::Primary => ("fh", 300, "5 hours"),
                    Slot::Secondary => ("sd", 10_080, "Week"),
                };
                (
                    format!("claude/{organization}/{key}"),
                    "claude",
                    format!("Claude Desktop · {label} · organization {} · account unverified", &organization[..6]),
                    minutes,
                )
            }
        };
        Some(RecoveredSeries {
            id,
            provider: provider.into(),
            title,
            minutes,
            points: Vec::new(),
            estimates: Vec::new(),
        })
    }
}

struct Collector {
    series: RecoveredSeries,
    points: HashSet<(u64, u64, Option<u64>)>,
    estimates: HashSet<(u64, u64, String)>,
}
impl Collector {
    fn new(series: RecoveredSeries) -> Self {
        Self { series, points: HashSet::new(), estimates: HashSet::new() }
    }
}

#[derive(Default)]
struct Recovery {
    budget: usize,
    now: f64,
    points: usize,
    result: RecoveryResult,
    series: HashMap<Scope, Collector>,
}
impl Recovery {
    fn remaining(&self) -> usize {
        self.budget - self.result.bytes_read
    }
    fn full(&self) -> bool {
        self.points >= MAX_POINTS
    }

    /// Expired evidence never consumes a point or series slot; malformed/future times are reported.
    fn retained(&mut self, time: Option<f64>) -> Option<f64> {
        let time = time.filter(|t| t.is_finite() && *t > 0.0 && *t <= self.now);
        if time.is_none() {
            self.result.invalid_records += 1;
        }
        time.filter(|t| self.now - t < RETENTION)
    }

    fn record(&mut self, scope: &Scope, point: RecoveredPoint) -> bool {
        if self.full() {
            self.result.limited = true;
            return false;
        }
        if !self.series.contains_key(scope) {
            if self.series.len() >= MAX_SERIES {
                self.result.limited = true;
                return false;
            }
            let Some(series) = scope.series() else {
                self.result.invalid_records += 1;
                return false;
            };
            self.series.insert(scope.clone(), Collector::new(series));
        }
        let target = self.series.get_mut(scope).expect("series recorded");
        let key = (point.time.to_bits(), point.used.to_bits(), point.reset.map(f64::to_bits));
        if target.points.insert(key) {
            target.series.points.push(point);
            self.points += 1;
        }
        true
    }

    fn estimate(&mut self, scope: &Scope, point: EstimatedPoint) {
        if self.full() {
            self.result.limited = true;
            return;
        }
        if let Some(target) = self.series.get_mut(scope) {
            let key = (point.time.to_bits(), point.used.to_bits(), point.segment.clone());
            if target.estimates.insert(key) {
                target.series.estimates.push(point);
                self.points += 1;
            }
        }
    }

    fn read(&mut self, file: &mut File, buffer: &mut [u8]) -> io::Result<usize> {
        debug_assert!(buffer.len() <= self.remaining());
        let count = loop {
            match file.read(buffer) {
                Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
                result => break result?,
            }
        };
        self.result.bytes_read += count;
        if count == 0 && !buffer.is_empty() {
            return Err(io::ErrorKind::UnexpectedEof.into());
        }
        Ok(count)
    }

    fn finish(mut self) -> RecoveryResult {
        self.result.series = self
            .series
            .into_values()
            .map(|mut entry| {
                entry.series.points.sort_by(|a, b| {
                    a.time
                        .total_cmp(&b.time)
                        .then_with(|| a.used.total_cmp(&b.used))
                        .then_with(|| a.reset.unwrap_or(-1.0).total_cmp(&b.reset.unwrap_or(-1.0)))
                });
                entry.series.estimates.sort_by(|a, b| {
                    a.time
                        .total_cmp(&b.time)
                        .then_with(|| a.segment.cmp(&b.segment))
                        .then_with(|| a.used.total_cmp(&b.used))
                });
                entry.series
            })
            .collect();
        self.result
            .series
            .sort_by(|a, b| (&a.provider, &a.title, a.minutes, &a.id).cmp(&(&b.provider, &b.title, b.minutes, &b.id)));
        self.result
    }
}

fn fingerprint(value: &[u8]) -> Option<String> {
    use std::fmt::Write;
    let mut hex = String::with_capacity(64);
    for byte in sha256(value)? {
        write!(&mut hex, "{byte:02x}").ok()?;
    }
    Some(hex)
}

struct Candidate {
    path: PathBuf,
    modified: Option<SystemTime>,
}

fn discover(path: &Path, depth: usize, visited: &mut usize, found: &mut Vec<Candidate>, recovery: &mut Recovery) {
    let entries = match fs::read_dir(path) {
        Ok(entries) => entries,
        Err(_) => {
            recovery.result.unreadable_files += 1;
            return;
        }
    };
    for entry in entries {
        if *visited >= MAX_ENTRIES || found.len() >= MAX_FILES {
            recovery.result.limited = true;
            break;
        }
        *visited += 1;
        let Ok(entry) = entry else {
            recovery.result.unreadable_files += 1;
            continue;
        };
        if entry.file_name().to_string_lossy().starts_with('.') {
            continue;
        }
        let path = entry.path();
        let Ok(info) = fs::symlink_metadata(&path) else {
            recovery.result.unreadable_files += 1;
            continue;
        };
        if is_link(&info) {
            continue;
        }
        if info.is_dir() {
            if depth + 1 >= MAX_DEPTH {
                recovery.result.limited = true;
                continue;
            }
            // The ancestor handles remain open while traversing a directory on Windows.
            match pin_directory(&path) {
                Ok(_pin) => discover(&path, depth + 1, visited, found, recovery),
                Err(_) => recovery.result.unreadable_files += 1,
            }
        } else if info.is_file() && path.extension().is_some_and(|ext| ext == "jsonl") {
            found.push(Candidate { path, modified: info.modified().ok() });
        }
    }
}

fn is_link(info: &Metadata) -> bool {
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        const FILE_ATTRIBUTE_REPARSE_POINT: u32 = 0x400;
        info.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT != 0
    }
    #[cfg(not(windows))]
    {
        info.file_type().is_symlink()
    }
}

fn pin_directory(path: &Path) -> io::Result<Option<File>> {
    #[cfg(windows)]
    let (info, pin) = {
        use std::os::windows::fs::OpenOptionsExt;
        const FILE_LIST_DIRECTORY: u32 = 0x1;
        const FILE_READ_ATTRIBUTES: u32 = 0x80;
        const FILE_SHARE_READ: u32 = 0x1;
        const FILE_FLAG_OPEN_REPARSE_POINT: u32 = 0x0020_0000;
        const FILE_FLAG_BACKUP_SEMANTICS: u32 = 0x0200_0000;
        // Disallow replacement/reparse edits while a descendant is being enumerated or opened.
        let pin = OpenOptions::new()
            .access_mode(FILE_LIST_DIRECTORY | FILE_READ_ATTRIBUTES)
            .share_mode(FILE_SHARE_READ)
            .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_BACKUP_SEMANTICS)
            .open(path)?;
        (pin.metadata()?, Some(pin))
    };
    #[cfg(not(windows))]
    let (info, pin) = (fs::symlink_metadata(path)?, None);

    if is_link(&info) || !info.is_dir() {
        return Err(io::ErrorKind::InvalidData.into());
    }
    Ok(pin)
}

fn pin_directories(path: &Path) -> io::Result<Vec<File>> {
    let mut absolute = std::path::absolute(path)?;
    // macOS system aliases such as /var -> /private/var are outside the Windows source
    // layout. Test callers pass a canonical fixture root and still reject descendant links.
    let mut ancestors = Vec::new();
    while !absolute.as_os_str().is_empty() {
        ancestors.push(absolute.clone());
        if !absolute.pop() {
            break;
        }
    }
    if path.components().any(|c| c == Component::ParentDir) {
        return Err(io::ErrorKind::InvalidInput.into());
    }
    let mut pins = Vec::new();
    for ancestor in ancestors.into_iter().rev() {
        // A Windows volume prefix alone (such as C:) is not a directory to open.
        if ancestor.components().all(|c| matches!(c, Component::Prefix(_))) {
            continue;
        }
        if let Some(pin) = pin_directory(&ancestor)? {
            pins.push(pin);
        }
    }
    Ok(pins)
}

fn open_regular(path: &Path) -> io::Result<(File, u64)> {
    let _pins = pin_directories(path.parent().ok_or(io::ErrorKind::InvalidInput)?)?;
    let info = fs::symlink_metadata(path)?;
    if is_link(&info) || !info.is_file() {
        return Err(io::ErrorKind::InvalidData.into());
    }
    let mut options = OpenOptions::new();
    options.read(true);
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        const FILE_FLAG_OPEN_REPARSE_POINT: u32 = 0x0020_0000;
        options.custom_flags(FILE_FLAG_OPEN_REPARSE_POINT);
    }
    #[cfg(target_os = "macos")]
    {
        use std::os::unix::fs::OpenOptionsExt;
        // This code is also exercised by the macOS Rust test build. Do not follow the
        // final component or block on a FIFO if it changes between metadata and open.
        options.custom_flags(0x100 | 0x4); // Darwin O_NOFOLLOW | O_NONBLOCK
    }
    let file = options.open(path)?;
    let info = file.metadata()?;
    if is_link(&info) || !info.is_file() {
        return Err(io::ErrorKind::InvalidData.into());
    }
    Ok((file, info.len()))
}

fn read_desktop(path: &Path, recovery: &mut Recovery) {
    let (mut file, size) = match open_regular(path) {
        Ok(source) => source,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return,
        Err(_) => {
            recovery.result.unreadable_files += 1;
            return;
        }
    };
    if size > recovery.remaining().min(MAX_DESKTOP) as u64 {
        recovery.result.limited = true;
        return;
    }
    recovery.result.files_read += 1;
    let mut data = vec![0; size as usize];
    let mut at = 0;
    while at < data.len() {
        let end = data.len().min(at + 64 * 1024);
        match recovery.read(&mut file, &mut data[at..end]) {
            Ok(read) => at += read,
            Err(_) => {
                recovery.result.unreadable_files += 1;
                return;
            }
        }
    }
    parse_desktop(&data, recovery);
}

fn parse_desktop(data: &[u8], recovery: &mut Recovery) {
    let root: Value = serde_json::from_slice(data).unwrap_or(Value::Null);
    let Some(samples) = root["samples"].as_array().filter(|_| number(&root["version"]) == Some(2.0)) else {
        recovery.result.invalid_records += 1;
        return;
    };
    for sample in samples {
        let Some(time) = recovery.retained(number(&sample["t"]).map(|ms| ms / 1000.0)) else {
            continue;
        };
        let Some(org) = sample["org"].as_str().and_then(|s| Uuid::parse_str(s).ok()) else {
            recovery.result.invalid_records += 1;
            continue;
        };
        let Some(usage) = sample["u"].as_object() else {
            recovery.result.invalid_records += 1;
            continue;
        };
        if !usage.contains_key("fh") && !usage.contains_key("sd") {
            recovery.result.invalid_records += 1;
        }
        for (key, slot) in [("fh", Slot::Primary), ("sd", Slot::Secondary)] {
            let Some(raw) = usage.get(key).filter(|v| !v.is_null()) else {
                continue;
            };
            let Some(used) = percent(raw) else {
                recovery.result.invalid_records += 1;
                continue;
            };
            recovery.record(&Scope::Claude { org, slot }, RecoveredPoint { time, used, reset: None });
        }
        if recovery.full() {
            recovery.result.limited = true;
            break;
        }
    }
}

fn read_codex(path: &Path, maximum: usize, recovery: &mut Recovery) -> io::Result<()> {
    let (mut file, size) = open_regular(path)?;
    let mut remaining = size.min(maximum as u64) as usize;
    let offset = size - remaining as u64;
    if offset > 0 {
        recovery.result.limited = true;
        file.seek(SeekFrom::Start(offset))?;
    }
    recovery.result.files_read += 1;
    let mut scanner = CodexScanner { discard_first: offset > 0, ..CodexScanner::default() };
    let mut chunk = [0; 64 * 1024];
    while remaining > 0 {
        let cap = remaining.min(chunk.len());
        let count = recovery.read(&mut file, &mut chunk[..cap])?;
        remaining -= count;
        scanner.feed(&chunk[..count], recovery);
        if recovery.full() && remaining > 0 {
            recovery.result.limited = true;
            break;
        }
    }
    // Logs can be actively written. Accept only a complete newline-terminated receipt.
    if contains(&scanner.line, TOKEN_MARKER) {
        recovery.result.invalid_records += 1;
    }
    Ok(())
}

struct Anchor {
    scope: Scope,
    point: RecoveredPoint,
    tokens: f64,
}

#[derive(Default)]
struct CodexScanner {
    discard_first: bool,
    oversized: bool,
    line: Vec<u8>,
    anchors: HashMap<Slot, Anchor>,
    pending: Vec<(f64, f64)>,
    last_time: Option<f64>,
}
impl CodexScanner {
    fn feed(&mut self, mut chunk: &[u8], recovery: &mut Recovery) {
        while !chunk.is_empty() {
            if recovery.full() {
                recovery.result.limited = true;
                return;
            }
            let newline = memchr(b'\n', chunk);
            let end = newline.unwrap_or(chunk.len());
            let part = &chunk[..end];
            if !self.discard_first && !self.oversized {
                if self.line.len() + part.len() <= MAX_LINE {
                    self.line.extend_from_slice(part);
                } else {
                    if contains(&self.line, TOKEN_MARKER) || contains(part, TOKEN_MARKER) {
                        recovery.result.invalid_records += 1;
                    }
                    recovery.result.limited = true;
                    self.oversized = true;
                    self.line.clear();
                    self.clear_continuity();
                }
            }
            let Some(newline) = newline else {
                return;
            };
            if !self.discard_first && !self.oversized {
                self.parse_line(recovery);
            }
            self.line.clear();
            self.oversized = false;
            self.discard_first = false;
            chunk = &chunk[newline + 1..];
        }
    }

    fn parse_line(&mut self, recovery: &mut Recovery) {
        if !contains(&self.line, TOKEN_MARKER) && !contains(&self.line, SESSION_MARKER) {
            return;
        }
        let Ok(object) = serde_json::from_slice::<Value>(&self.line) else {
            recovery.result.invalid_records += 1;
            self.clear_continuity();
            return;
        };
        if object["type"] == "session_meta" {
            self.clear_continuity();
            self.last_time = None;
            return;
        }
        let payload = &object["payload"];
        if object["type"] != "event_msg" || payload["type"] != "token_count" {
            return;
        }
        let time = object["timestamp"]
            .as_str()
            .filter(|s| s.len() <= 64)
            .and_then(|s| chrono::DateTime::parse_from_rfc3339(s).ok())
            .map(|date| date.timestamp() as f64 + f64::from(date.timestamp_subsec_nanos()) / 1e9);
        let Some(time) = recovery.retained(time) else {
            self.clear_continuity();
            return;
        };
        let chronological = self.last_time.map_or(true, |previous| previous < time);
        if chronological {
            self.last_time = Some(time);
        } else {
            self.clear_continuity();
        }
        let tokens = chronological.then(|| cumulative(payload)).flatten();
        let limits = &payload["rate_limits"];
        if limits.is_object() {
            self.record_receipt(limits, time, tokens, recovery);
        } else if limits.is_null() {
            if let Some(tokens) = tokens {
                self.append_usage(time, tokens);
            } else {
                self.clear_continuity();
            }
        } else {
            recovery.result.invalid_records += 1;
            self.clear_continuity();
        }
    }

    fn record_receipt(&mut self, limits: &Value, time: f64, tokens: Option<f64>, recovery: &mut Recovery) {
        let plan = known_plan(&limits["plan_type"]);
        let bucket = identifier(&limits["limit_id"]);
        if bucket.is_none() && !limits["limit_id"].is_null() {
            recovery.result.invalid_records += 1;
        }
        let mut next = HashMap::new();
        for slot in [Slot::Primary, Slot::Secondary] {
            let window = &limits[slot.name()];
            if window.is_null() {
                continue;
            }
            let Some((point, minutes)) = parse_window(window, time, recovery) else {
                continue;
            };
            let scope = Scope::Codex { plan, bucket: bucket.map(str::to_owned), slot, minutes };
            if !recovery.record(&scope, point.clone()) {
                continue;
            }
            if let Some(tokens) = tokens.filter(|_| bucket == Some("codex") && plan.is_some() && point.reset.is_some())
            {
                let anchor = Anchor { scope, point, tokens };
                if let Some(previous) = self.anchors.get(&slot) {
                    emit_guide(previous, &anchor, &self.pending, recovery);
                }
                next.insert(slot, anchor);
            }
        }
        self.anchors = next;
        self.pending.clear();
    }

    fn append_usage(&mut self, time: f64, tokens: f64) {
        let Some(anchor) = self.anchors.values().next() else {
            return;
        };
        let previous = self.pending.last().map_or(anchor.tokens, |(_, tokens)| *tokens);
        if self.pending.len() >= MAX_PENDING || time - anchor.point.time > MAX_GUIDE_SECS || tokens < previous {
            self.clear_continuity();
        } else {
            self.pending.push((time, tokens));
        }
    }

    fn clear_continuity(&mut self) {
        self.anchors.clear();
        self.pending.clear();
    }
}

fn parse_window(raw: &Value, time: f64, recovery: &mut Recovery) -> Option<(RecoveredPoint, i64)> {
    let minutes = number(&raw["window_minutes"]).filter(|m| (1.0..=525_600.0).contains(m) && m.fract() == 0.0);
    let (Some(used), Some(minutes)) = (percent(&raw["used_percent"]), minutes) else {
        recovery.result.invalid_records += 1;
        return None;
    };
    let reset = number(&raw["resets_at"]).filter(|r| *r > 0.0 && *r <= 4_102_444_800.0);
    if reset.is_none() && !raw["resets_at"].is_null() {
        recovery.result.invalid_records += 1;
    }
    Some((RecoveredPoint { time, used, reset }, minutes as i64))
}

fn emit_guide(from: &Anchor, to: &Anchor, pending: &[(f64, f64)], recovery: &mut Recovery) {
    let Scope::Codex { minutes, .. } = &from.scope else {
        return;
    };
    let Some(reset) = from.point.reset else {
        return;
    };
    if pending.is_empty()
        || from.scope != to.scope
        || to.point.reset != Some(reset)
        || to.point.time >= reset
        || from.point.time < reset - *minutes as f64 * 60.0
        || to.point.time <= from.point.time
        || to.point.time - from.point.time > MAX_GUIDE_SECS
        || to.point.used <= from.point.used
        || to.tokens <= from.tokens
        || pending[0].1 < from.tokens
        || pending[pending.len() - 1].1 > to.tokens
    {
        return;
    }
    let Some(target) = recovery.series.get(&to.scope) else {
        return;
    };
    // Hash the complete evidence rather than a path, account, or session ID. Copies and
    // moves deduplicate; distinct token sequences with identical anchors remain separate.
    let mut evidence = Vec::with_capacity(target.series.id.len() + 8 * (7 + 2 * pending.len()));
    evidence.extend_from_slice(target.series.id.as_bytes());
    for value in [reset, from.point.time, from.point.used, from.tokens, to.point.time, to.point.used, to.tokens] {
        evidence.extend_from_slice(&value.to_bits().to_be_bytes());
    }
    for &(time, tokens) in pending {
        evidence.extend_from_slice(&time.to_bits().to_be_bytes());
        evidence.extend_from_slice(&tokens.to_bits().to_be_bytes());
    }
    let Some(segment) = fingerprint(&evidence) else {
        return;
    };
    for &(time, tokens) in pending {
        if time <= from.point.time || time >= to.point.time || tokens <= from.tokens || tokens >= to.tokens {
            continue;
        }
        let portion = (tokens - from.tokens) / (to.tokens - from.tokens);
        let used = from.point.used + portion * (to.point.used - from.point.used);
        recovery.estimate(&to.scope, EstimatedPoint { time, used, segment: segment.clone() });
    }
}

fn contains(data: &[u8], needle: &[u8]) -> bool {
    memmem::find(data, needle).is_some()
}

fn number(raw: &Value) -> Option<f64> {
    json_number(raw).map(|n| if n == 0.0 { 0.0 } else { n })
}

fn percent(raw: &Value) -> Option<f64> {
    number(raw).filter(|p| (0.0..=100.0).contains(p))
}

fn cumulative(payload: &Value) -> Option<f64> {
    number(&payload["info"]["total_token_usage"]["total_tokens"])
        .filter(|n| (0.0..=9_007_199_254_740_991.0).contains(n) && n.fract() == 0.0)
}

fn identifier(raw: &Value) -> Option<&str> {
    raw.as_str().filter(|s| {
        (1..=80).contains(&s.len()) && s.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'.' | b'_'))
    })
}

fn known_plan(raw: &Value) -> Option<&'static str> {
    Some(match identifier(raw)?.to_ascii_lowercase().as_str() {
        "free" => "Free",
        "free_trial" => "Trial",
        "plus" => "Plus",
        "pro" => "Pro",
        "pro_plus" | "proplus" => "Pro+",
        "prolite" => "Pro Lite",
        "team" => "Team",
        "business" => "Business",
        "enterprise" => "Enterprise",
        "edu" => "Edu",
        "edu_plus" => "Edu+",
        "go" => "Go",
        _ => return None,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::io::Write;

    const EPOCH: i64 = 1_790_000_000;
    const NOW: f64 = EPOCH as f64 + 100_000.0;
    const RESET: i64 = EPOCH + 6_000;
    const ORG_A: &str = "10000000-0000-4000-a000-000000000001";
    const ORG_B: &str = "10000000-0000-4000-a000-000000000002";

    struct Fixture(PathBuf);
    impl Fixture {
        fn new() -> Self {
            let temp = std::env::temp_dir();
            #[cfg(not(windows))]
            let temp = temp.canonicalize().unwrap();
            // Keep the ordinary Windows path spelling for cmd.exe's junction fixture.
            let root = temp.join(format!("meter-recovery-{}", Uuid::new_v4()));
            fs::create_dir(&root).unwrap();
            Self(root)
        }
        fn log(&self, path: &str, lines: &[Value]) {
            let path = self.0.join(path);
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            let mut file = File::create(path).unwrap();
            for line in lines {
                writeln!(file, "{line}").unwrap();
            }
        }
        fn desktop(&self, samples: Vec<Value>) {
            let path = self.0.join("Claude").join("plan-usage-history.json");
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            fs::write(path, json!({"version": 2, "samples": samples}).to_string()).unwrap();
        }
        fn scan(&self, cap: usize) -> RecoveryResult {
            recover_from(&self.0, &self.0, cap, NOW)
        }
    }
    impl Drop for Fixture {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn event(offset: i64, tokens: Option<i64>, limits: Value) -> Value {
        let timestamp = chrono::DateTime::from_timestamp(EPOCH + offset, 0).unwrap().to_rfc3339();
        let info = tokens.map_or(Value::Null, |t| json!({"total_token_usage": {"total_tokens": t}}));
        json!({"type": "event_msg", "timestamp": timestamp, "payload": {
            "type": "token_count", "info": info, "rate_limits": limits,
        }})
    }

    fn receipt(offset: i64, used: u8, tokens: i64) -> Value {
        event(
            offset,
            Some(tokens),
            json!({"limit_id": "codex", "plan_type": "plus", "primary": {
                "used_percent": used, "resets_at": RESET, "window_minutes": 300
            }}),
        )
    }

    fn usage(offset: i64, tokens: i64) -> Value {
        event(offset, Some(tokens), Value::Null)
    }

    fn desktop_sample(offset: i64, org: &str, usage: Value) -> Value {
        json!({"t": (EPOCH + offset) * 1000, "org": org, "u": usage})
    }

    #[test]
    fn exact_receipts_are_local_unverified_and_keep_disagreements() {
        let fixture = Fixture::new();
        let first = receipt(1, 10, 100);
        let mut invalid_window = receipt(2, 11, 130);
        invalid_window["payload"]["rate_limits"]["primary"]["used_percent"] = Value::Bool(false);
        invalid_window["payload"]["rate_limits"]["secondary"] = json!({"used_percent": 55, "window_minutes": 10080});
        let heartbeat = event(
            3,
            None,
            json!({
                "primary": {"used_percent": 0, "window_minutes": 300},
                "limit_id": "private-fixture-bucket", "plan_type": "private-fixture-plan",
            }),
        );
        fixture.log(
            "sessions/2026/09/26/active.jsonl",
            &[
                first.clone(),
                first.clone(),
                receipt(1, 12, 110),
                invalid_window,
                heartbeat,
                receipt(100_001, 7, 1),
                json!({"type": "session_meta", "payload": {"account": "private-fixture-owner"}}),
                json!({"type": "assistant", "payload": {"quote": "token_count", "body": "private-fixture-prompt"}}),
            ],
        );
        fixture.log("archived_sessions/copy.jsonl", &[first]);
        fixture.desktop(vec![
            desktop_sample(1, ORG_A, json!({"fh": 0, "sd": 10})),
            desktop_sample(1, &ORG_A.to_uppercase(), json!({"fh": 0, "sd": 10})),
            desktop_sample(2, ORG_B, json!({"sd": 5})),
            desktop_sample(3, "not-an-organization", json!({"fh": 99})),
        ]);
        let recovered = fixture.scan(64 * MIB);
        assert_eq!(recovered.files_read, 3);
        assert_eq!(recovered.invalid_records, 3);
        assert!(!recovered.limited);
        assert!(recovered.series.iter().all(|row| row.title.contains("account unverified")));
        let primary = recovered
            .series
            .iter()
            .find(|s| s.provider == "codex" && s.title.contains("Plus") && s.minutes == 300)
            .unwrap();
        assert_eq!(primary.points.iter().map(|p| p.used).collect::<Vec<_>>(), [10.0, 12.0]);
        assert!(primary.points.iter().all(|p| p.reset == Some(RESET as f64)));
        let other = recovered.series.iter().find(|s| s.title.contains("Other limit")).unwrap();
        assert_eq!((other.points[0].used, other.points[0].reset), (0.0, None));
        let claude = recovered.series.iter().filter(|s| s.provider == "claude").collect::<Vec<_>>();
        assert_eq!(claude.len(), 3);
        assert!(claude.iter().all(|s| s.points.len() == 1 && s.points[0].reset.is_none() && s.estimates.is_empty()));
        let encoded = serde_json::to_string(&recovered.series).unwrap();
        for secret in ["private-fixture", ORG_A, ORG_B, "active.jsonl"] {
            assert!(!encoded.contains(secret));
        }
        assert_eq!(serde_json::from_str::<Vec<RecoveredSeries>>(&encoded).unwrap(), recovered.series);
        assert_eq!(fixture.scan(64 * MIB), recovered);
    }

    #[test]
    fn estimates_require_stable_bounds_scope_reset_and_counter() {
        let fixture = Fixture::new();
        let changed_reset = |at, used, tokens| {
            let mut row = receipt(at, used, tokens);
            row["payload"]["rate_limits"]["primary"]["resets_at"] = (RESET + 1).into();
            row
        };
        let changed_plan = |at, used, tokens| {
            let mut row = changed_reset(at, used, tokens);
            row["payload"]["rate_limits"]["plan_type"] = "pro".into();
            row
        };
        fixture.log(
            "sessions/active.jsonl",
            &[
                usage(1, 50),
                receipt(10, 20, 100),
                usage(20, 140),
                usage(30, 160),
                receipt(40, 50, 200),
                usage(50, 210),
                receipt(60, 5, 220), // Dropped quota.
                usage(70, 230),
                changed_reset(80, 15, 240),
                usage(90, 260),
                changed_plan(100, 30, 280),
                usage(110, 290),
                usage(120, 285),
                changed_plan(130, 35, 300), // Backwards tokens.
                usage(140, 320),
                changed_plan(3_731, 45, 340), // More than one hour.
                usage(3_740, 360),
                json!({"type": "session_meta"}),
                changed_plan(3_750, 50, 380),
                usage(3_760, 400), // Never extrapolate after the last receipt.
            ],
        );
        fixture.log("archived_sessions/other.jsonl", &[usage(3_770, 410), changed_plan(3_780, 60, 420)]);
        let recovered = fixture.scan(64 * MIB);
        let guides = recovered.series.iter().flat_map(|s| &s.estimates).collect::<Vec<_>>();
        assert_eq!(guides.iter().map(|p| p.time as i64 - EPOCH).collect::<Vec<_>>(), [20, 30]);
        assert_eq!(guides.iter().map(|p| p.used).collect::<Vec<_>>(), [32.0, 38.0]);
        assert_eq!(guides[0].segment, guides[1].segment);
        assert_eq!(recovered.invalid_records, 0);
    }

    #[test]
    fn guides_deduplicate_after_copy_or_move_but_distinct_tokens_survive() {
        let fixture = Fixture::new();
        let lines = [receipt(10, 20, 100), usage(20, 140), usage(30, 160), receipt(40, 50, 200)];
        fixture.log("sessions/active.jsonl", &lines);
        let initial = fixture.scan(64 * MIB).series;
        assert_eq!(initial[0].estimates.len(), 2);
        fixture.log("archived_sessions/copied.jsonl", &lines);
        assert_eq!(fixture.scan(64 * MIB).series, initial);
        fs::remove_file(fixture.0.join("sessions/active.jsonl")).unwrap();
        assert_eq!(fixture.scan(64 * MIB).series, initial);
        fixture
            .log("sessions/independent.jsonl", &[lines[0].clone(), lines[1].clone(), usage(30, 180), lines[3].clone()]);
        let distinct = fixture.scan(64 * MIB).series;
        assert_eq!(distinct[0].points.len(), 2);
        assert_eq!(distinct[0].estimates.len(), 4);
        assert!(distinct[0].estimates.iter().any(|p| p.used == 44.0));
    }

    #[test]
    fn expired_inputs_do_not_use_the_series_or_point_budget() {
        let fixture = Fixture::new();
        let cutoff = (NOW - RETENTION) as i64 - EPOCH;
        let mut rows = (0..MAX_POINTS).map(|i| receipt(cutoff - 30_000 + i as i64, 30, 0)).collect::<Vec<_>>();
        rows.extend([receipt(cutoff, 1, 0), receipt(cutoff + 1, 2, 0), receipt(100_000, 3, 0), receipt(100_001, 4, 0)]);
        fixture.log("sessions/retained.jsonl", &rows);
        fixture.desktop(
            (0..MAX_SERIES)
                .map(|i| {
                    let org = format!("10000000-0000-4000-a000-{i:012}");
                    desktop_sample(cutoff, &org, json!({"fh": 80}))
                })
                .collect(),
        );
        let recovered = fixture.scan(64 * MIB);
        assert!(!recovered.limited);
        assert_eq!(recovered.invalid_records, 1);
        assert_eq!(recovered.series.len(), 1);
        assert_eq!(recovered.series[0].points.iter().map(|p| p.used).collect::<Vec<_>>(), [2.0, 3.0]);
    }

    #[test]
    fn truncation_and_oversized_lines_do_not_hide_complete_tail_receipts() {
        let fixture = Fixture::new();
        let oversize = event(0, None, json!({"padding": "x".repeat(MAX_LINE)}));
        fixture.log("sessions/active.jsonl", &[oversize, receipt(1, 12, 100), receipt(2, 13, 120)]);
        let mut file = OpenOptions::new().append(true).open(fixture.0.join("sessions/active.jsonl")).unwrap();
        write!(file, "{}", receipt(3, 99, 130)).unwrap(); // A writer has not terminated this line.
        drop(file);
        let full = fixture.scan(64 * MIB);
        assert!(full.limited);
        assert_eq!(full.invalid_records, 2);
        assert_eq!(full.series[0].points.len(), 2);
        let tail = fixture.scan(1024);
        assert_eq!(tail.bytes_read, 1024);
        assert!(tail.limited);
        assert_eq!(tail.invalid_records, 1);
        assert_eq!(tail.series, full.series);
        let none = fixture.scan(0);
        assert!(none.limited && none.series.is_empty());
        assert_eq!(none.bytes_read, 0);
    }

    #[cfg(any(windows, unix))]
    #[test]
    fn linked_directories_cannot_add_evidence() {
        let fixture = Fixture::new();
        fixture.log("outside/private.jsonl", &[receipt(1, 99, 0)]);
        fixture.log("sessions/active.jsonl", &[receipt(2, 10, 0)]);
        #[cfg(unix)]
        {
            std::os::unix::fs::symlink(fixture.0.join("outside"), fixture.0.join("sessions/nested")).unwrap();
            std::os::unix::fs::symlink(fixture.0.join("outside"), fixture.0.join("archived_sessions")).unwrap();
            std::os::unix::fs::symlink(
                fixture.0.join("outside/private.jsonl"),
                fixture.0.join("sessions/linked.jsonl"),
            )
            .unwrap();
        }
        #[cfg(windows)]
        for link in ["sessions\\nested", "archived_sessions"] {
            let status = std::process::Command::new("cmd.exe")
                .args(["/d", "/c", "mklink", "/j", link, "outside"])
                .current_dir(&fixture.0)
                .output()
                .unwrap();
            assert!(status.status.success(), "could not create junction: {:?}", status);
        }
        let recovered = fixture.scan(64 * MIB);
        assert_eq!(recovered.files_read, 1);
        assert_eq!(recovered.unreadable_files, 1); // The directly configured source is a reparse point.
        assert_eq!(recovered.series[0].points.iter().map(|p| p.used).collect::<Vec<_>>(), [10.0]);
    }
}
