//! Shared state and the refresh scheduler: limits every 3–5 minutes, local logs every 5, Cursor
//! events every 15, Codex account history every 30, the reset feed every 30 and healthy peers every 5.
//! Every network read runs on its own thread; the state lock is released during provider requests and while building
//! documents (callers take a cheap clone: heavy fields are reference-counted).

mod plan_calibration;

use crate::activity::{account_id, current_claude_accounts, same_provider_uuid, visible_accounts, AccountCache, CachedAccount, ClaudeOwner, CodexTokenUsage, Ledger};
use crate::burn::BurnHistory;
use crate::model::{Detail, Entry, Fix, PromoKind, Promotion, Provider, QuotaIdentity, ReadError, UsageReport, Window};
use crate::quota_accounts::{Observation, PreparedQuotaAccounts, QuotaAccounts, QuotaUpdate};
use crate::routing::{self, Capabilities, Recommendation, Seat};
use crate::runway::Runway;
#[cfg(test)]
use crate::runway::RunwayState;
use crate::scanner::{ScanStats, Scanner, Source};
use crate::settings::Settings;
use crate::snapshot::{self, MeterReading};
use crate::sync::{self, Peer, PeerPollSchedule};
use crate::universal_reset::{AssumedReset, ResetAlert, ResetProjection, UniversalReset};
use crate::util::{app_data_dir, atomic_write, iso, now_secs, parse_timestamp};
use serde_json::{json, Value};
use std::collections::{BTreeMap, BTreeSet};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};

/// Cursor dashboard pages (100 events each) read per refresh.
pub const CURSOR_PAGES: usize = 400;
/// A built snapshot is reused for this long (serving and writing).
pub const SNAPSHOT_TTL: f64 = 30.0;

fn limit_read_due(meter: &Meter, provider: Provider, now: f64, force: bool, claude_changed: bool) -> bool {
    !meter.refreshing && (force || (provider == Provider::Claude && claude_changed)
        // An attempt stamped in the future (the clock moved back) must not hold off the next read.
        || meter.last_attempt.map_or(true, |t| !(-sync::PEER_CLOCK_SKEW..provider.refresh_interval()).contains(&(now - t))))
}

fn initial_providers(mut detected: Vec<Provider>, saved: &QuotaAccounts, now: f64) -> Vec<Provider> {
    // A remembered provider still belongs on the dock when the local app or sign-in files
    // disappear. This applies only before the user has a saved provider selection.
    detected.extend(saved.rows().filter(|row| row.observed_at <= now).map(|row| row.identity.provider()));
    detected.sort();
    detected.dedup();
    detected
}

#[derive(Clone, Debug, Default)]
pub struct Meter {
    pub report: Option<UsageReport>,
    pub updated_at: Option<f64>,
    pub error: Option<String>,
    pub fix: Option<Fix>,
    pub refreshing: bool,
    pub last_attempt: Option<f64>,
    reset_requested_for: Option<f64>,
    pub universal_reset: Option<UniversalReset>,
}

impl Meter {
    /// The last read predates the announced reset.
    pub fn awaits_universal_reset(&self) -> bool {
        let (Some(reset), Some(updated_at)) = (&self.universal_reset, self.updated_at) else { return false };
        updated_at < reset.date
    }

    /// The reading as shown: windows reset by the clock or an announcement since the last read
    /// appear unused. `report` stays the provider's own reading for routing, alerts and caches.
    pub fn projection(&self, now: f64) -> Option<(UsageReport, BTreeMap<String, AssumedReset>)> {
        self.report.as_ref().map(|report| {
            ResetProjection::apply(report, self.updated_at, self.universal_reset.as_ref(), now)
        })
    }

    pub fn shown_report(&self, now: f64) -> Option<UsageReport> {
        self.projection(now).map(|(report, _)| report)
    }

    pub fn assumed_resets(&self, now: f64) -> BTreeMap<String, AssumedReset> {
        self.projection(now).map(|(_, assumed)| assumed).unwrap_or_default()
    }

    pub fn headline_assumed_reset(&self, now: f64) -> Option<AssumedReset> {
        let (report, assumed) = self.projection(now)?;
        let id = report.preferred_entry()?.id.clone();
        assumed.get(&id).cloned()
    }

    /// The last read's headline reset time has passed and no read has confirmed it yet.
    pub fn reset_pending(&self, now: f64) -> bool {
        self.report
            .as_ref()
            .and_then(UsageReport::preferred_entry)
            .and_then(|e| e.window.resets_at)
            .map_or(false, |r| r <= now)
    }

    pub fn stale(&self, now: f64) -> bool {
        self.error.is_some() || self.updated_at.map_or(true, |at| at > now || now - at > 600.0)
    }

    /// A locally reset headline is unused since its reset as far as this meter knows; otherwise an
    /// old or failed read leaves current usage uncertain.
    pub fn uncertain(&self, now: f64) -> bool {
        self.headline_assumed_reset(now).is_none() && (self.stale(now) || self.reset_pending(now))
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Change {
    /// Limits, settings, sync or timing changed.
    State,
    /// Activity ledgers changed (heavier payload).
    Activity,
}

#[derive(Clone, Debug, Default)]
pub struct SessionContact {
    pub received_at: f64,
    pub error: Option<String>,
}

#[derive(Clone, Debug, Default)]
pub struct SyncStatus {
    pub address: Option<String>,
    pub listening: bool,
    pub error: Option<String>,
    pub last_poll: Option<f64>,
    /// Current-process contact evidence; never restored from retained peer history.
    pub contacts: BTreeMap<String, SessionContact>,
    pub address_devices: BTreeMap<std::net::Ipv4Addr, String>,
    pub missing_sources: usize,
    pub poll_error: Option<String>,
}

#[derive(Clone)]
pub struct State {
    pub settings: Settings,
    pub device_id: String,
    pub device_name: String,
    pub meters: BTreeMap<Provider, Meter>,
    /// Codex logins read on this PC.
    pub accounts: Arc<AccountCache>,
    /// Claude logins read on this PC.
    pub claude_accounts: Arc<AccountCache>,
    pub quota_accounts: Arc<QuotaAccounts>,
    pub quota_accounts_warning: Option<String>,
    quota_accounts_revision: u64,
    cursor_quota_identity: Option<QuotaIdentity>,
    cursor_quota_generation: u64,
    cursor_context_ticket: u64,
    cursor_attempt: u64,
    pub claude_log: Arc<Ledger>,
    pub codex_log: Arc<Ledger>,
    pub cursor: Arc<Ledger>,
    pub cursor_unowned: Arc<Ledger>,
    pub cursor_activity_accounts: Arc<crate::cursor::ActivityAccounts>,
    cursor_persistence_baseline: Arc<crate::cursor::ActivityAccounts>,
    cursor_fetched_through: Option<f64>,
    cursor_covered_since: Option<f64>,
    cursor_day_coverage: Option<crate::scanner::DayCoverage>,
    pub burn: Arc<BurnHistory>,
    pub(crate) calibration: Arc<crate::calibration::Learner>,
    calibration_epochs: BTreeMap<Provider, u64>,
    calibration_revision: u64,
    pub(crate) calibration_storage_error: Option<String>,
    pub(crate) telemetry_error: Option<String>,
    pub scan_stats: BTreeMap<&'static str, ScanStats>,
    pub activity_errors: BTreeMap<&'static str, String>,
    pub running: BTreeSet<&'static str>,
    last_run: BTreeMap<&'static str, f64>,
    pub feed: Vec<Promotion>,
    pub universal_resets: Vec<UniversalReset>,
    /// Official provider changelogs (official_updates.rs), read on their own 6-hour schedule.
    pub official_updates: Arc<crate::official_updates::Updates>,
    /// Universal-reset notifications already sent (key → epoch seconds), saved across restarts.
    alerts_sent: BTreeMap<String, f64>,
    /// Notifications the shell has not shown yet (`take_alerts`).
    pending_alerts: Vec<ResetAlert>,
    pub peers: BTreeMap<String, Arc<Peer>>,
    pub sync: SyncStatus,
    peer_polls: PeerPollSchedule,
    peer_resume_pending: bool,
    /// The Claude Code folder whose sign-in is being renewed.
    pub renewing: Option<std::path::PathBuf>,
    /// Claude Code sign-ins on this PC with their latest read (in memory only).
    pub claude_logins: ClaudeLogins,
    /// Why the Claude reading shows the sign-in it does, when there are several.
    pub claude_basis: Option<String>,
    pub claude_desktop_unlinked: bool,
    /// Claude Desktop's account (UUID, email when a synced reading names it) while it has no
    /// Claude Code sign-in here: the panel offers a one-time setup.
    pub claude_desktop_setup: Option<(String, Option<String>)>,
    claude_context: Option<Arc<crate::claude::AccountContext>>,
    claude_generation: u64,
    claude_selection_generation: u64,
    claude_context_ticket: u64,
    claude_refresh_pending: bool,
    pub capabilities: Option<Arc<Capabilities>>,
    pub activity_version: u64,
    pub usage_reports: Arc<crate::usage_tracking::Reports>,
    pub usage_tracking_warning: Option<String>,
    /// Scans have produced at least one ledger (so the snapshot does not publish empty activity).
    pub scanned: BTreeSet<&'static str>,
}

/// One Claude Code sign-in and its latest read on this PC. `headline` marks the one shown as
/// the Claude reading (dock, tray, card headline).
#[derive(Clone, Debug)]
pub struct ClaudeLogin {
    pub login: crate::claude::Login,
    pub identity: Option<crate::claude::Identity>,
    pub result: Result<UsageReport, ReadError>,
    pub read_at: f64,
    pub headline: bool,
}

/// Arc-backed list of Claude Code sign-ins so `State::clone()` is O(1) while
/// `for login in &state.claude_logins` (used by CLI check output) remains zero-copy.
#[derive(Clone, Debug, Default)]
pub struct ClaudeLogins(Arc<Vec<ClaudeLogin>>);

impl ClaudeLogins {
    pub fn make_mut(&mut self) -> &mut Vec<ClaudeLogin> {
        Arc::make_mut(&mut self.0)
    }
}

impl std::ops::Deref for ClaudeLogins {
    type Target = Vec<ClaudeLogin>;
    fn deref(&self) -> &Self::Target {
        &self.0
    }
}

impl From<Vec<ClaudeLogin>> for ClaudeLogins {
    fn from(logins: Vec<ClaudeLogin>) -> Self {
        Self(Arc::new(logins))
    }
}

impl<'a> IntoIterator for &'a ClaudeLogins {
    type Item = &'a ClaudeLogin;
    type IntoIter = std::slice::Iter<'a, ClaudeLogin>;
    fn into_iter(self) -> Self::IntoIter {
        self.0.iter()
    }
}

#[derive(Clone)]
struct ClaudeRenewalTarget {
    login: crate::claude::Login,
    identity: Option<crate::claude::Identity>,
    context: Arc<crate::claude::AccountContext>,
    generation: u64,
}

struct ClaudeRead {
    result: Result<UsageReport, ReadError>,
    logins: Vec<ClaudeLogin>,
    basis: String,
    setup: Option<(String, Option<String>)>,
}

impl ClaudeLogin {
    pub(crate) fn can_sign_in(&self) -> bool {
        self.result.as_ref().err().is_some_and(|error| error.fix == Some(Fix::RenewClaude))
    }

    pub fn account_id(&self) -> Option<String> {
        self.identity.as_ref().map(crate::claude::Identity::account_id)
    }

    pub(crate) fn matches_saved_account(&self, account: &CachedAccount) -> bool {
        let owner = self.identity.as_ref().and_then(|identity| {
            ClaudeOwner::new(identity.account_uuid.as_deref(), identity.organization_uuid.as_deref())
        });
        ClaudeOwner::matches_or_legacy(owner, account.claude_owner(), || self.account_id() == Some(account.id()))
    }
}

impl ClaudeRead {
    fn discard_revised_profiles(&mut self, original: &crate::claude::AccountContext, current: &crate::claude::AccountContext) {
        for row in &mut self.logins {
            if original.revision_matches(current, &row.login) { continue; }
            if row.result.is_err() && !row.can_sign_in() { continue; }
            row.result = Err(ReadError::new("Claude Code sign-in changed during the usage read.").with_unverified_owner());
            if row.headline { self.result = row.result.clone(); }
        }
    }

    fn identities_match(&self, context: &crate::claude::AccountContext) -> bool {
        self.logins.iter().all(|row| {
            let Ok(report) = &row.result else { return true };
            let Some(identity) = &row.identity else { return false };
            let expected = context.logins.iter().find(|(login, _)| login == &row.login)
                .and_then(|(_, expected)| expected.as_ref());
            crate::claude::same_owner(expected, Some(identity))
                && report.account.as_deref() == Some(identity.email.as_str())
                && report.account_uuid == identity.account_uuid && report.account_type == identity.account_type
                && report.workspace == identity.workspace && report.organization_uuid == identity.organization_uuid
        })
    }

    fn assemble(context: &crate::claude::AccountContext, mut logins: Vec<ClaudeLogin>, peer: Option<UsageReport>) -> Self {
        let folders: Vec<_> = logins.iter().map(|row| row.login.clone()).collect();
        let identities: Vec<_> = logins.iter().map(|row| row.identity.clone()).collect();
        // A working duplicate can replace a pinned expired folder, but its account must retain
        // the pin's priority over an unrelated default when Desktop has no account identity.
        let pinned = context.pinned.as_deref().and_then(|dir| context.logins.iter()
            .find(|(login, _)| crate::claude::same_folder(&login.dir, std::path::Path::new(dir))))
            .and_then(|(_, identity)| logins.iter().find(|row| crate::claude::same_owner(identity.as_ref(), row.identity.as_ref())))
            .map(|row| row.login.key()).or_else(|| context.pinned.clone());
        let (index, mut basis) = crate::claude::headline(&folders, &identities, context.desktop.as_deref(), pinned.as_deref());
        let peer = peer.filter(|report| index.is_none() && context.desktop.as_deref().zip(report.account_uuid.as_deref())
            .is_some_and(|(desktop, account)| desktop.eq_ignore_ascii_case(account)));
        let setup = context.desktop.clone().filter(|_| index.is_none())
            .map(|uuid| (uuid, peer.as_ref().and_then(|p| p.account.clone())));
        let result = if let Some(peer) = peer {
            basis = format!("Follows Claude Desktop's account · read on {}", peer.source_device.as_deref().unwrap_or("another device"));
            Ok(peer)
        } else if let Some(index) = index {
            logins[index].headline = true;
            logins[index].result.clone()
        } else {
            Err(ReadError::new("Claude Desktop's account has no matching Claude Code sign-in or synced reading. Set up this account for AI Meter to read its usage."))
        };
        Self { result, logins, basis, setup }
    }
}

type Listener = Arc<dyn Fn(Change) + Send + Sync>;

#[derive(Default)]
struct SnapshotCache {
    built_at: f64,
    document: Option<Arc<[u8]>>,
    last_written_hash: Option<(u64, u64)>,
    last_write: f64,
}

#[derive(Clone, Debug, PartialEq, Eq)]
enum DbFileStamp {
    Missing,
    Present { modified: std::time::SystemTime, len: u64 },
}

/// Non-secret metadata for skipping redundant SQLite opens on unchanged Cursor `state.vscdb`.
/// Tokens and sessions are NEVER stored here.
#[derive(Clone, Debug)]
struct CursorDbStamp {
    files: [DbFileStamp; 3],
    has_identity: bool,
    expires_at: Option<f64>,
}

fn stat_cursor_db_files() -> Option<[DbFileStamp; 3]> {
    let db = crate::cursor::database_path();
    let suffix = |ext: &str| {
        let mut s = db.as_os_str().to_os_string();
        s.push(ext);
        std::path::PathBuf::from(s)
    };
    let stat = |path: &std::path::Path| match std::fs::metadata(path) {
        Ok(meta) => Some(DbFileStamp::Present { modified: meta.modified().ok()?, len: meta.len() }),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => Some(DbFileStamp::Missing),
        Err(_) => None,
    };
    Some([stat(&db)?, stat(&suffix("-wal"))?, stat(&suffix("-shm"))?])
}

pub struct Engine {
    sync_enabled: AtomicBool,
    state: Mutex<State>,
    listeners: Mutex<Vec<Listener>>,
    snapshot: Mutex<SnapshotCache>,
    usage_import: Mutex<()>,
    claude_reader: Mutex<()>,
    claude_ticket: AtomicU64,
    quota_writer: Mutex<()>,
    burn_writer: Mutex<BurnSaveState>,
    cursor_ticket: AtomicU64,
    cursor_db_cache: Mutex<Option<CursorDbStamp>>,
    last_state_minute: Mutex<Option<i64>>,
    calibration_runtime: plan_calibration::Runtime,
}

#[derive(Default)]
struct BurnSaveState {
    revision: u64,
    archive_revision: Option<u64>,
    archive_attempt: Option<f64>,
    last_attempt: f64,
}

/// The display archive is rewritten whole, and burn history keeps every reading for 35 days, so an
/// hourly import loses nothing if the app stops in between.
const ARCHIVE_EVERY: f64 = 3_600.0;

#[derive(serde::Serialize, serde::Deserialize, Default)]
struct CursorCache {
    ledger: Ledger,
    fetched_through: Option<f64>,
    #[serde(default)]
    covered_since: Option<f64>,
    #[serde(default)]
    day_coverage: Option<crate::scanner::DayCoverage>,
}

fn cursor_accounts_path() -> std::path::PathBuf { app_data_dir().join("activity-cursor.accounts-v1.json") }
fn load_cursor_accounts_at(path:&std::path::Path) -> Result<crate::cursor::ActivityAccounts,String> {
    let bytes=match crate::util::bounded_day_read(path) {
        Ok(bytes)=>bytes, Err(e) if e.kind()==std::io::ErrorKind::NotFound=>return Ok(Default::default()),
        Err(_)=>return Err("Cursor owned activity cache unreadable; original files kept".into()),
    };
    let history:crate::cursor::ActivityAccounts=serde_json::from_slice(&bytes).map_err(|_|"Cursor owned activity cache invalid; original files kept".to_string())?;
    if !history.valid() { return Err("Unsupported Cursor owned activity cache; original files kept".into()); }
    Ok(history)
}
fn prepare_cursor_accounts(history:&crate::cursor::ActivityAccounts)->Result<Vec<u8>,String> {
    if !history.valid() { return Err("Invalid Cursor account history; previous cache kept".into()); }
    let bytes=serde_json::to_vec(history).map_err(|_|"Cursor account history could not be encoded".to_string())?;
    if bytes.len()>crate::util::DAY_CACHE_LIMIT { return Err("Cursor account history exceeds 64 MiB; previous cache kept".into()); }
    Ok(bytes)
}
/// A permanent lock file keeps all writers in one OS lock domain. Closing the
/// handle releases ownership even after process failure; the file is never unlinked.
struct CursorCacheLock { _file: std::fs::File }
impl CursorCacheLock {
    fn acquire(path:&std::path::Path)->Result<Self,String> {
        if let Some(parent)=path.parent() {std::fs::create_dir_all(parent).map_err(|_|"Cursor cache directory unavailable".to_string())?;}
        let mut options=std::fs::OpenOptions::new();options.read(true).write(true).create(true);
        #[cfg(windows)] {use std::os::windows::fs::OpenOptionsExt;options.share_mode(0);}
        let file=options.open(path.with_extension("json.lock")).map_err(|_|"Cursor account cache is busy or unavailable; unsaved history retained in memory".to_string())?;
        #[cfg(unix)] {
            use std::os::fd::AsRawFd;
            extern "C" {fn flock(fd:i32,operation:i32)->i32;}
            if unsafe {flock(file.as_raw_fd(),2|4)} != 0 {return Err("Cursor account cache is busy in another process; refresh to retry".into());}
        }
        Ok(Self{_file:file})
    }
}
struct CursorPreparedFile(std::path::PathBuf);
impl Drop for CursorPreparedFile { fn drop(&mut self) {let _=std::fs::remove_file(&self.0);} }

fn reconcile_cursor_accounts(candidate:&crate::cursor::ActivityAccounts,baseline:&crate::cursor::ActivityAccounts,
                             latest:&crate::cursor::ActivityAccounts)->Result<crate::cursor::ActivityAccounts,String> {
    if !candidate.valid() || !baseline.valid() || !latest.valid() {return Err("Invalid Cursor account history; original files preserved".into());}
    let mut result=latest.clone();
    for (subject,row) in &candidate.accounts {
        let Some(saved)=latest.accounts.get(subject) else {result.accounts.insert(subject.clone(),row.clone());continue;};
        if row==saved || Some(row)==baseline.accounts.get(subject) {continue;}
        let newer=row.fetched_through.zip(saved.fetched_through).is_some_and(|(incoming,old)|incoming>old);
        let coverage=row.covered_since.is_some_and(|lower|saved.covered_since.map_or(true,|old|lower<=old));
        if Some(saved)!=baseline.accounts.get(subject) || !newer || !coverage {
            return Err("Cursor account history changed concurrently; saved history and unsaved observations are preserved; reconciliation required".into());
        }
        result.accounts.insert(subject.clone(),row.clone());
    }
    if let Some(subject)=&candidate.last_selected_subject {
        let incoming=result.accounts.get(subject).and_then(|row|row.fetched_through);
        let old=result.last_selected_subject.as_ref().and_then(|key|result.accounts.get(key)).and_then(|row|row.fetched_through);
        if result.last_selected_subject.is_none() || incoming.is_some_and(|time|old.map_or(true,|prior|time>=prior)) {
            result.last_selected_subject=Some(subject.clone());
        }
    }
    Ok(result)
}
fn commit_cursor_accounts_at(path:&std::path::Path, history:&crate::cursor::ActivityAccounts,
                            baseline:&crate::cursor::ActivityAccounts,
                            validate:impl FnOnce()->Result<(),ReadError>)->Result<Result<crate::cursor::ActivityAccounts,String>,ReadError> {
    let prepared=(|| {
        let lock=CursorCacheLock::acquire(path)?;
        let latest=load_cursor_accounts_at(path)?;
        let merged=reconcile_cursor_accounts(history,baseline,&latest)?;
        let bytes=prepare_cursor_accounts(&merged)?;
        let temporary=CursorPreparedFile(path.with_extension(format!("accounts-{}.tmp",uuid::Uuid::new_v4())));
        {use std::io::Write;
         let mut file=std::fs::OpenOptions::new().create_new(true).write(true).open(&temporary.0)
             .map_err(|_|"Cursor temporary cache could not be created".to_string())?;
         file.write_all(&bytes).and_then(|_|file.sync_all()).map_err(|_|"Cursor temporary cache could not be written".to_string())?;}
        Ok::<_,String>((lock,temporary,merged))
    })();
    // The lock and temporary-file guard survive through validation and rename.
    // Rejected sessions/cancellation clean up without touching the committed cache.
    validate()?;
    Ok(prepared.and_then(|(_lock,temporary,merged)| {
        std::fs::rename(&temporary.0,path).map_err(|_|"Cursor account cache could not be saved; previous cache kept".to_string())?;
        Ok(merged)
    }))
}
#[cfg(test)]
fn save_cursor_accounts_at(path:&std::path::Path, history:&crate::cursor::ActivityAccounts)->Result<(),String> {
    let baseline=load_cursor_accounts_at(path)?;
    commit_cursor_accounts_at(path,history,&baseline,||Ok(())).unwrap().map(|_|())
}

fn cursor_cache_path() -> std::path::PathBuf {
    app_data_dir().join("activity-cursor.json")
}

#[derive(serde::Serialize, serde::Deserialize)]
struct CursorDayCache { day_version: u32, cache: CursorCache, source_generations: Vec<String> }

fn load_cursor_cache() -> Result<CursorCache, String> {
    load_cursor_cache_at(&cursor_cache_path())
}
fn load_cursor_cache_at(path: &std::path::Path) -> Result<CursorCache, String> {
    let canonical = path.with_extension("day-v1.json");
    let old = crate::util::bounded_day_read(path).map_err(|e| e.kind());
    let saved = match crate::util::bounded_day_read(&canonical) {
        Ok(data) => {
            if data.len() > crate::util::DAY_CACHE_LIMIT { return Err("Cursor civil-day cache exceeds 64 MiB".into()); }
            let mut saved: CursorDayCache = serde_json::from_slice(&data).map_err(|_| "Cursor civil-day cache invalid; original files kept".to_string())?;
            if saved.day_version != 1 || saved.source_generations.len() > crate::util::DAY_SOURCE_GENERATIONS { return Err("Unsupported Cursor civil-day cache".into()); }
            match old {
                Ok(bytes) => if saved.source_generations.last() != Some(&crate::util::day_source_generation(&bytes)) {
                    let legacy: CursorCache = serde_json::from_slice(&bytes).map_err(|_| "Older Cursor source is invalid; files kept".to_string())?;
                    saved.cache.ledger.replace_overlapping_legacy_days(legacy.ledger);
                    // Loading only adopts metadata. The event worker preserves source receipts
                    // and publishes a new envelope on its next successful save.
                },
                Err(std::io::ErrorKind::NotFound) if saved.source_generations.is_empty() => {},
                Err(_) => return Err("Older Cursor source unavailable; files kept".into()),
            }
            saved.cache
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => match old {
            Ok(bytes) => serde_json::from_slice(&bytes).map_err(|_| "Cursor cache invalid; original files kept".to_string())?,
            Err(std::io::ErrorKind::NotFound) => CursorCache::default(),
            Err(_) => return Err("Cursor cache unreadable; original files kept".into()),
        },
        Err(_) => return Err("Cursor civil-day cache unreadable; files kept".into()),
    };
    Ok(saved)
}
fn save_cursor_cache_at(path: &std::path::Path, cache: &CursorCache) -> Result<(), String> {
    let canonical = path.with_extension("day-v1.json");
    let error = || "Could not retain Cursor civil-day activity; previous files kept".to_string();
    let mut generations = match crate::util::bounded_day_read(&canonical) {
        Ok(data) => serde_json::from_slice::<CursorDayCache>(&data).map_err(|_| error())?.source_generations,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Vec::new(),
        Err(_) => return Err(error()),
    };
    let source = match crate::util::bounded_day_read(path) {
        Ok(bytes) => { crate::util::retain_day_source(path,&bytes,&mut generations)?; Some(bytes) },
        Err(e) if e.kind() == std::io::ErrorKind::NotFound && generations.is_empty() => None,
        Err(_) => return Err(error()),
    };
    #[derive(serde::Serialize)]
    struct Saved<'a> { day_version: u32, cache: &'a CursorCache, source_generations: Vec<String> }
    let data = serde_json::to_vec(&Saved { day_version:1, cache, source_generations: generations }).map_err(|_| error())?;
    if data.len() > crate::util::DAY_CACHE_LIMIT { return Err("Cursor civil-day cache exceeds 64 MiB; no history trimmed".into()); }
    serde_json::from_slice::<CursorDayCache>(&data).map_err(|_| error())?;
    if let Some(source) = source { if crate::util::bounded_day_read(path).ok().as_deref() != Some(source.as_slice()) { return Err("Cursor legacy source changed during save; files kept".into()); } }
    atomic_write(&canonical,&data).map_err(|_| error())
}

/// One provider's reading ready for display and routing: this PC's own, or a fresher one from a
/// peer (limits are account-wide, so the freshest reading wins).
#[derive(Clone, Debug)]
pub struct Reading {
    pub provider: Provider,
    pub plan: Option<String>,
    pub account: Option<String>,
    pub account_uuid: Option<String>,
    pub organization_uuid: Option<String>,
    pub account_type: Option<String>,
    pub workspace: Option<String>,
    pub updated_at: Option<f64>,
    pub status: String,
    pub error: Option<String>,
    pub windows: Vec<(Entry, String)>,
    pub headline: Option<String>,
    pub details: Vec<Detail>,
    pub promotions: Vec<Promotion>,
    pub available_resets: Option<i64>,
    pub codex_credits: Option<crate::model::CodexCredits>,
    /// The peer device's name when this reading came from another device.
    pub via: Option<String>,
    pub fix: Option<Fix>,
    pub refreshing: bool,
    pub assumed_resets: BTreeMap<String, AssumedReset>,
    pub read_resets_at: Option<f64>,
    /// The provider's raw observed quota windows (before any local projection), kept for routing.
    pub raw_entries: Vec<Entry>,
    pub quota_source: Option<String>,
    pub quota_identity: Option<QuotaIdentity>,
    pub quota_unconfirmed: bool,
    pub quota_unconfirmed_at: Option<f64>,
    /// Display-only last observation, with no current quota or sign-in implied.
    pub(crate) saved_quota: bool,
}

impl Default for Reading {
    fn default() -> Self {
        Reading {
            provider: Provider::Codex,
            plan: None,
            account: None,
            account_uuid: None,
            organization_uuid: None,
            account_type: None,
            workspace: None,
            updated_at: None,
            status: "pending".into(),
            error: None,
            windows: Vec::new(),
            headline: None,
            details: Vec::new(),
            promotions: Vec::new(),
            available_resets: None,
            codex_credits: None,
            via: None,
            fix: None,
            refreshing: false,
            assumed_resets: BTreeMap::new(),
            read_resets_at: None,
            raw_entries: Vec::new(),
            quota_source: None,
            quota_identity: None,
            quota_unconfirmed: false,
            quota_unconfirmed_at: None,
            saved_quota: false,
        }
    }
}

impl Reading {
    pub fn account_id(&self) -> Option<String> {
        crate::model::quota_account_id(self.provider, self.quota_identity.as_ref(),
            self.account.as_deref(), self.account_type.as_deref(), self.workspace.as_deref())
    }

    pub(crate) fn claude_owner(&self) -> Option<ClaudeOwner<'_>> {
        (self.provider == Provider::Claude).then(|| ClaudeOwner::new(self.account_uuid.as_deref(), self.organization_uuid.as_deref())).flatten()
    }

    pub(crate) fn matches_saved_account(&self, account: &CachedAccount) -> bool {
        ClaudeOwner::matches_or_legacy(self.claude_owner(), account.claude_owner(), || self.account_id() == Some(account.id()))
    }

    pub(crate) fn supersedes_legacy_claude_account(&self, account: &CachedAccount) -> bool {
        account.claude_owner().is_none() && self.claude_owner().is_some_and(|owner| account.superseded_by_claude_owner(owner))
    }

    pub(crate) fn legacy_claude_superseded(&self, accounts: &[CachedAccount]) -> bool {
        self.provider == Provider::Claude && self.claude_owner().is_none() && accounts.iter().any(|account| {
            account.claude_owner().is_some_and(|owner| same_provider_uuid(self.account_uuid.as_deref(), Some(owner.account)))
        })
    }

    pub fn headline_entry(&self) -> Option<&(Entry, String)> {
        let id = self.headline.as_ref()?;
        self.windows.iter().find(|(e, _)| &e.id == id)
    }

    /// The shorter window shown as a sub-bar under the headline (the five-hour session).
    pub fn short_entry(&self) -> Option<&(Entry, String)> {
        let (main, _) = self.headline_entry()?;
        let short = crate::model::short_limit(self.windows.iter().map(|(e, _)| e), main)?;
        self.windows.iter().find(|(e, _)| e.id == short.id)
    }

    pub fn headline_assumed_reset(&self) -> Option<&AssumedReset> {
        let id = self.headline.as_ref()?;
        self.assumed_resets.get(id)
    }

    pub fn reset_pending(&self, now: f64) -> bool {
        self.read_resets_at
            .or_else(|| self.headline_entry().and_then(|(e, _)| e.window.resets_at))
            .map_or(false, |r| r <= now)
    }

    pub fn uncertain(&self, now: f64) -> bool {
        self.headline_assumed_reset().is_none() && (self.status != "ok" || self.reset_pending(now))
    }

    pub fn runway(&self, now: f64) -> Option<Runway> {
        if self.uncertain(now) {
            return None;
        }
        Runway::new(&self.headline_entry()?.0.window, now)
    }

    /// The 5-hour window's pace while that window is current: the headline when the 5 hours was
    /// chosen, otherwise the short window beside the Week.
    pub fn five_hour_pace(&self, now: f64) -> Option<crate::runway::SessionPace> {
        if self.status != "ok" || self.provider == Provider::Antigravity {
            return None;
        }
        let (entry, _) = [self.headline_entry(), self.short_entry()].into_iter().flatten()
            .find(|(e, _)| e.window.duration_min == Some(crate::runway::SessionPace::MINUTES))?;
        if self.assumed_resets.contains_key(&entry.id) {
            return None;
        }
        crate::runway::SessionPace::new(&entry.window, now)
    }

    pub fn has_bonus(&self) -> bool {
        self.promotions.iter().any(|p| p.kind == PromoKind::Bonus)
    }

    pub(crate) fn from_meter(provider: Provider, meter: &Meter, now: f64) -> Reading {
        let (report_to_show, assumed_resets) = match meter.projection(now) {
            Some((shown, assumed)) => (Some(shown), assumed),
            None => (meter.report.clone(), BTreeMap::new()),
        };
        let reading = MeterReading { provider, report: meter.report.as_ref(), updated_at: meter.updated_at, error: meter.error.as_deref() };
        let headline = reading.headline().cloned();
        let main = report_to_show.as_ref().and_then(|r| crate::model::main_bucket(&r.entries));
        let windows: Vec<(Entry, String)> = report_to_show
            .as_ref()
            .map(|r| r.entries.iter().map(|e| (e.clone(), snapshot::window_label(e, main, headline.as_ref()))).collect())
            .unwrap_or_default();
        let headline_id = headline.as_ref().map(|h| h.id.clone());
        let headline = display_headline(provider, &windows, &assumed_resets, headline_id, now);
        Reading {
            provider,
            plan: meter.report.as_ref().and_then(|r| r.plan.clone()),
            account: meter.report.as_ref().and_then(|r| r.account.clone()),
            account_uuid: meter.report.as_ref().and_then(|r| r.account_uuid.clone()),
            organization_uuid: meter.report.as_ref().and_then(|r| r.organization_uuid.clone()),
            account_type: meter.report.as_ref().and_then(|r| r.account_type.clone()),
            workspace: meter.report.as_ref().and_then(|r| r.workspace.clone()),
            updated_at: meter.updated_at,
            status: reading.status(now).to_string(),
            error: meter.error.clone(),
            windows,
            headline,
            details: meter.report.as_ref().map(|r| r.details.clone()).unwrap_or_default(),
            promotions: meter.report.as_ref().map(|r| r.promotions.clone()).unwrap_or_default(),
            available_resets: meter.report.as_ref().and_then(|r| r.available_reset_count),
            codex_credits: meter.report.as_ref().and_then(|r| r.codex_credits.clone()),
            via: meter.report.as_ref().and_then(|r| r.source_device.clone()),
            fix: meter.fix.clone(),
            refreshing: meter.refreshing,
            assumed_resets,
            read_resets_at: reading.headline().and_then(|h| h.window.resets_at),
            raw_entries: meter.report.as_ref().map(|r| r.entries.clone()).unwrap_or_default(),
            quota_source: meter.report.as_ref().and_then(|report| report.quota_source.clone()),
            quota_identity: meter.report.as_ref().and_then(|report| report.quota_identity.clone()),
            quota_unconfirmed: meter.report.as_ref().is_some_and(|report| report.quota_unconfirmed),
            quota_unconfirmed_at: meter.report.as_ref().and_then(|report| report.quota_unconfirmed_at),
            saved_quota: false,
        }
    }

    /// A provider entry from a peer's snapshot. Its windows are the peer's raw read, so the
    /// clock and any reset announced for everyone since that read are applied here, as for this
    /// PC's own meters (`resets` is this PC's reset feed).
    fn from_peer(value: &Value, peer: &Peer, resets: &[UniversalReset], now: f64) -> Option<Reading> {
        let provider = Provider::from_id(value.get("provider")?.as_str()?)?;
        let updated_at = value.get("observed_at").and_then(parse_timestamp)
            .or_else(|| value.get("updated_at").and_then(parse_timestamp));
        let (windows, announced_reset_at, quota_unconfirmed, quota_unconfirmed_at) = snapshot::quota_windows_from_json(value, updated_at, now);
        let text = |key: &str| value.get(key).and_then(Value::as_str).map(str::to_string);
        let mut status = text("status").unwrap_or_else(|| "pending".into());
        if value.get("source_unavailable").and_then(Value::as_bool) == Some(true)
            || value.get("error").is_some_and(|error| !error.is_null()) { status = "error".into(); }
        // A relayed reading is only as current as its own read: the same 600-second lifetime this
        // PC's readings and the iPhone use, however recently the snapshot carrying it was made.

        let read_current = updated_at.is_some_and(|at| (-300.0..=600.0).contains(&(now - at)));
        if status == "ok" && (peer.stale(now) || !read_current) {
            status = "stale".into();
        }
        let promotions = value.get("promotions").and_then(Value::as_array).into_iter().flatten().filter_map(promotion_from_json).collect();
        let details = value
            .get("details")
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
            .filter_map(|d| Some(Detail { label: d.get("label")?.as_str()?.to_string(), value: d.get("value")?.as_str()?.to_string(), highlight: false, help: None }))
            .collect();
        let entries: Vec<Entry> = windows.iter().map(|(e, _)| e.clone()).collect();
        let report = UsageReport { entries: entries.clone(), announced_reset_at, ..Default::default() };
        let (projected_report, assumed_resets) = ResetProjection::apply(&report, updated_at, latest_universal_reset(resets, provider), now);
        let main = crate::model::main_bucket(&projected_report.entries);
        let projected_windows: Vec<(Entry, String)> = projected_report
            .entries
            .iter()
            .map(|e| (e.clone(), snapshot::window_label(e, main, projected_report.preferred_entry())))
            .collect();
        let raw_headline_reset = report.preferred_entry().and_then(|e| e.window.resets_at);
        // The sender may lead with another limit; this PC leads with its own main limit.
        let headline = display_headline(provider, &projected_windows, &assumed_resets, projected_report.preferred_entry().map(|e| e.id.clone()), now);
        Some(Reading {
            provider,
            plan: text("plan"),
            account: text("account"),
            account_uuid: text("account_uuid"),
            organization_uuid: sync::peer_organization_uuid(value, provider),
            account_type: crate::sync::peer_account_type(value, provider),
            workspace: text("workspace"),
            updated_at,
            status,
            error: text("error"),
            headline,
            windows: projected_windows,
            details,
            promotions,
            available_resets: None,
            codex_credits: (provider == Provider::Codex).then(|| value.get("codex_credits"))
                .flatten().and_then(crate::model::CodexCredits::from_json),
            via: Some(peer.name.clone()),
            fix: None,
            refreshing: false,
            assumed_resets,
            read_resets_at: raw_headline_reset,
            raw_entries: entries,
            quota_source: text("quota_source"),
            quota_identity: None,
            quota_unconfirmed, quota_unconfirmed_at,
            saved_quota: false,
        })
    }
}

enum SeatSource<'a> {
    Live(&'a Reading),
    Saved(&'a CachedAccount),
}

impl SeatSource<'_> {
    fn windows(&self) -> Vec<(Entry, String)> {
        let entries = match self {
            Self::Live(reading) if reading.raw_entries.is_empty() => return reading.windows.clone(),
            Self::Live(reading) => &reading.raw_entries,
            Self::Saved(account) => &account.entries,
        };
        let main = crate::model::main_bucket(entries);
        let headline = crate::model::main_limit(entries);
        entries.iter().map(|entry| (entry.clone(), snapshot::window_label(entry, main, headline))).collect()
    }
}

/// A provider's newest reset announced for everyone.
fn latest_universal_reset(resets: &[UniversalReset], provider: Provider) -> Option<&UniversalReset> {
    resets.iter().filter(|r| r.provider == provider)
        .max_by(|a, b| a.date.partial_cmp(&b.date).unwrap_or(std::cmp::Ordering::Equal))
}

/// The window a reading leads with. Antigravity's per-model quotas never limit the whole login, so
/// it leads with the model that has the most room (one capped model must not make the provider
/// look used up); every other provider keeps its main limit, the Week.
fn display_headline(provider: Provider, windows: &[(Entry, String)], assumed: &BTreeMap<String, AssumedReset>, main: Option<String>, now: f64) -> Option<String> {
    if provider != Provider::Antigravity {
        return main;
    }
    let current = |entry: &Entry| !assumed.contains_key(&entry.id) && entry.window.used.is_some()
        && entry.window.resets_at.map_or(true, |reset| reset > now);
    // A model past its reset or without a value may have room, so it leads ahead of a capped one;
    // a used-up model leads only when every model is a current cap.
    windows.iter()
        .filter(|(entry, _)| current(entry) && !entry.window.exhausted())
        .min_by(|(a, _), (b, _)| a.window.used.partial_cmp(&b.window.used).unwrap_or(std::cmp::Ordering::Equal))
        .or_else(|| windows.iter().find(|(entry, _)| !current(entry)))
        .map(|(entry, _)| entry.id.clone())
        .or(main)
}

/// Retain the reported amount as information, while benefit badges require current evidence.
fn qualify_promotion(promotion: &Promotion, reading: Option<&Reading>, source_healthy: bool, now: f64) -> Promotion {
    let mut p = promotion.clone();
    let public_news = p.id.contains("/feed/") || p.kind == PromoKind::Announcement;
    let fresh = source_healthy && reading.is_some_and(|r| r.provider == p.provider && r.status == "ok" && r.updated_at
        .is_some_and(|at| at.is_finite() && (-300.0..=600.0).contains(&(now - at))));
    let expired = p.expires.is_some_and(|expires| !expires.is_finite() || expires <= now);
    p.actionable &= !public_news && fresh && !expired;
    if p.id == "codex/credits" || p.id == "codex/usage-credits" {
        p.actionable &= reading.and_then(|r| r.codex_credits.as_ref()).is_some_and(|credits| credits.actionable());
    }
    let qualification = if expired { Some("Expired") } else if !public_news && !fresh { Some("Out of date") } else { None };
    if let Some(qualification) = qualification {
        let suffix = format!(" · {qualification}");
        if !p.value.ends_with(&suffix) { p.value += &suffix; }
    }
    p
}

pub fn promotion_from_json(value: &Value) -> Option<Promotion> {
    let kind = match value.get("kind")?.as_str()? {
        "credit" => PromoKind::Credit,
        "reset" => PromoKind::Reset,
        "bonus" => PromoKind::Bonus,
        _ => PromoKind::Announcement,
    };
    Some(Promotion {
        id: value.get("id")?.as_str()?.to_string(),
        provider: Provider::from_id(value.get("provider")?.as_str()?)?,
        kind,
        title: value.get("title").and_then(Value::as_str).unwrap_or("").to_string(),
        value: value.get("value").and_then(Value::as_str).unwrap_or("").to_string(),
        expires: value.get("expires").and_then(parse_timestamp),
        date: value.get("date").and_then(parse_timestamp),
        url: value.get("url").and_then(Value::as_str).filter(|u| u.starts_with("https://")).map(str::to_string),
        actionable: value.get("actionable").and_then(Value::as_bool).unwrap_or(false),
    })
}

/// Whether a peer's reading may stand in for this PC's usable one: both must name the same
/// account (an unknown account on either side never matches).
fn same_account(a: &Reading, b: &Reading) -> bool {
    ClaudeOwner::matches_or_legacy(a.claude_owner(), b.claude_owner(), || a.account_id().is_some_and(|id| b.account_id() == Some(id)))
}

/// Removes a job from `running` even if the job panicked.
struct RunningGuard<'a> {
    engine: &'a Engine,
    job: &'static str,
}

impl Drop for RunningGuard<'_> {
    fn drop(&mut self) {
        self.engine.lock().running.remove(self.job);
    }
}

impl State {
    fn plan_peer_poll(&mut self, now: f64, force: bool) -> bool {
        let force = force || self.peer_resume_pending;
        if self.running.contains("peers") || (!force && !self.peer_polls.due(now)) { return false; }
        self.running.insert("peers");
        self.peer_resume_pending = false;
        self.peer_polls.begin(now, force);
        true
    }

    fn peer_token_unavailable(&mut self) {
        let message = "Device sync token unavailable";
        self.peer_polls.unconfigured();
        self.sync.poll_error = Some(message.into());
        for contact in self.sync.contacts.values_mut() {
            contact.error = Some(message.into());
        }
        self.activity_version += 1;
    }

    fn observe_claude_capture(&mut self, (ticket, context): (u64, crate::claude::AccountContext)) -> bool {
        if ticket < self.claude_context_ticket { return false; }
        self.claude_context_ticket = ticket;
        self.observe_claude_context(context)
    }

    /// Selection changes invalidate the live presentation and queue a read. File revisions
    /// invalidate stale sign-in actions without triggering extra requests to any account.
    fn observe_claude_context(&mut self, context: crate::claude::AccountContext) -> bool {
        if self.claude_context.as_deref() == Some(&context) { return false; }
        self.invalidate_calibration(Provider::Claude);
        self.claude_generation = self.claude_generation.wrapping_add(1);
        if let Some(previous) = self.claude_context.as_deref().filter(|previous| previous.same_selection(&context)) {
            if self.claude_logins.iter().any(|row| row.can_sign_in() && !previous.credentials_match(&context, &row.login)) {
                let mut headline_error = None;
                for row in self.claude_logins.make_mut() {
                    if row.can_sign_in() && !previous.credentials_match(&context, &row.login) {
                        let error = ReadError::new("Claude Code sign-in changed. Usage will refresh on the next scheduled read.");
                        if row.headline {
                            headline_error = Some(error.message.clone());
                        }
                        row.result = Err(error);
                    }
                }
                if let Some(msg) = headline_error {
                    let meter = self.meters.entry(Provider::Claude).or_default();
                    meter.error = Some(msg);
                    meter.fix = None;
                }
            }
            self.claude_context = Some(Arc::new(context));
            return true;
        }
        self.claude_selection_generation = self.claude_selection_generation.wrapping_add(1);
        self.claude_refresh_pending = true;
        self.claude_desktop_unlinked = context.desktop.is_some() && !context.linked();
        self.claude_desktop_setup = context.desktop.clone().filter(|_| self.claude_desktop_unlinked).map(|uuid| (uuid, None));
        if !self.claude_logins.is_empty() {
            self.claude_logins = ClaudeLogins::default();
        }
        self.claude_basis = None;
        let meter = self.meters.entry(Provider::Claude).or_default();
        meter.report = None;
        meter.updated_at = None;
        meter.error = None;
        meter.fix = None;
        meter.reset_requested_for = None;
        self.claude_context = Some(Arc::new(context));
        true
    }

    fn observe_cursor_identity(&mut self, identity: Option<QuotaIdentity>, at: f64, ticket: u64) -> bool {
        if ticket < self.cursor_context_ticket { return false; }
        self.cursor_context_ticket = ticket;
        if self.cursor_quota_identity == identity { return false; }
        self.invalidate_calibration(Provider::Cursor);
        self.cursor_quota_identity = identity;
        self.cursor_quota_generation = self.cursor_quota_generation.wrapping_add(1);
        if self.cursor_quota_identity.is_none() {
            let update = QuotaUpdate::Unavailable { provider: Provider::Cursor, identity: None, checked_at: at };
            self.apply_quota_availability(&update);
        }
        let meter = self.meters.entry(Provider::Cursor).or_default();
        meter.report = None;
        meter.updated_at = None;
        meter.error = None;
        meter.fix = None;
        meter.last_attempt = None;
        meter.reset_requested_for = None;
        true
    }

    fn apply_quota_availability(&mut self, update: &QuotaUpdate) {
        update.apply(Arc::make_mut(&mut self.quota_accounts));
        self.quota_accounts_revision = self.quota_accounts_revision.wrapping_add(1);
    }

    fn accept_quota_cache(&mut self, saved: Result<QuotaAccounts, String>, candidate: QuotaAccounts) {
        let (accounts, warning) = match saved {
            Ok(merged) => (merged, None),
            Err(warning) => (candidate, Some(warning)),
        };
        self.quota_accounts = Arc::new(accounts);
        self.quota_accounts_warning = warning;
        self.quota_accounts_revision = self.quota_accounts_revision.wrapping_add(1);
    }

    fn apply_ordered_quota_meter(&mut self, provider: Provider, result: Result<UsageReport, ReadError>,
        update: &QuotaUpdate, checked_at: f64, calibration_current: bool) {
        if let Ok(report) = &result {
            let conflict = match update {
                QuotaUpdate::Observed(observation) => self.quota_accounts.live_conflict(observation),
                QuotaUpdate::Unavailable { .. } => self.quota_accounts.unidentified_conflict(provider, report.observed_at),
            };
            if let Some(message) = conflict {
                // A validated earlier sample is still historical evidence. Only the accepted
                // cache row can authorize a current headline or a seat for routing.
                Arc::make_mut(&mut self.burn).record(provider, report, checked_at);
                let meter = self.meters.entry(provider).or_default();
                meter.refreshing = false;
                let live_confirmed = meter.report.as_ref().and_then(|report| Observation::from_report(provider, report))
                    .is_some_and(|live| self.quota_accounts.live_conflict(&live).is_none());
                if !live_confirmed {
                    meter.report = None;
                    meter.updated_at = None;
                    meter.error = Some(message.into());
                    meter.fix = None;
                }
                return;
            }
        }
        self.apply_quota_meter(provider, result, checked_at, calibration_current);
    }

    fn apply_quota_meter(&mut self, provider: Provider, result: Result<UsageReport, ReadError>, checked_at: f64, calibration_current: bool) {
        let meter = self.meters.entry(provider).or_default();
        meter.refreshing = false;
        match result {
            Ok(report) => {
                meter.updated_at = report.observed_at;
                meter.error = None;
                meter.fix = None;
                Arc::make_mut(&mut self.burn).record(provider, &report, checked_at);
                meter.report = Some(report.clone());
                if calibration_current { self.record_calibration(provider, Some(&report), now_secs()); }
            }
            Err(error) => {
                // A delayed failure cannot invalidate newer live evidence.
                if meter.updated_at.is_some_and(|at| at > checked_at) { return; }
                if provider == Provider::Antigravity || error.login_expired {
                    meter.report = None;
                    meter.updated_at = None;
                }
                meter.error = Some(error.message);
                meter.fix = error.fix;
                if calibration_current { self.record_calibration(provider, None, checked_at); }
            }
        }
    }

    fn begin_claude_read(&mut self, context: crate::claude::AccountContext, now: f64) -> u64 {
        self.observe_claude_context(context);
        self.claude_refresh_pending = false;
        let meter = self.meters.entry(Provider::Claude).or_default();
        meter.refreshing = true;
        meter.last_attempt = Some(now);
        self.claude_selection_generation
    }

    #[cfg(test)]
    fn claude_headline_login(&self) -> Option<crate::claude::Login> {
        self.claude_logins.iter().find(|entry| entry.headline).map(|entry| entry.login.clone())
    }

    pub(crate) fn claude_action_generation(&self) -> String { self.claude_generation.to_string() }

    pub(crate) fn claude_headline_sign_in(&self) -> Option<String> {
        self.claude_logins.iter().find(|entry| entry.headline && entry.can_sign_in()).map(|entry| entry.login.key())
    }

    fn claude_renewal_target(&self, dir: Option<&str>, generation: &str) -> Option<ClaudeRenewalTarget> {
        if generation.parse::<u64>().ok()? != self.claude_generation { return None; }
        let entry = self.claude_logins.iter().find(|entry| entry.can_sign_in() && match dir {
            Some(dir) => entry.login.key() == dir,
            None => entry.headline,
        })?;
        Some(ClaudeRenewalTarget { login: entry.login.clone(), identity: entry.identity.clone(),
            context: self.claude_context.clone()?, generation: self.claude_generation })
    }

    fn claude_renewal_target_current(&self, target: &ClaudeRenewalTarget) -> bool {
        self.claude_generation == target.generation && self.claude_context.as_ref() == Some(&target.context)
            && self.claude_logins.iter().any(|row| row.login == target.login && row.identity == target.identity && row.can_sign_in())
    }

    fn apply_claude_renewal_error(&mut self, target: &ClaudeRenewalTarget, error: ReadError) -> bool {
        if !self.claude_renewal_target_current(target) { return false; }
        let Some(entry) = self.claude_logins.make_mut().iter_mut().find(|entry| entry.login == target.login && entry.identity == target.identity) else { return false };
        let Err(read) = &mut entry.result else { return false };
        read.message = error.message.clone();
        if entry.headline {
            if let Some(meter) = self.meters.get_mut(&Provider::Claude) {
                meter.error = Some(error.message);
            }
        }
        true
    }

    pub fn enabled(&self) -> Vec<Provider> {
        self.settings.enabled_providers()
    }

    pub fn cursor_reported_cost(&self) -> Value {
        let account=self.cursor_activity_accounts.last_selected_subject.as_ref().and_then(|key|self.cursor_activity_accounts.accounts.get(key));
        let mut reported=0i64; let mut missing=0i64; let mut cents=0.0;
        if let Some(account)=account {
            for models in account.reported_cost.qualified().days.values() {
                if let Some(c)=models.get("reported") {reported+=c.requests;cents+=c.cents;}
                if let Some(c)=models.get("missing") {missing+=c.requests;}
            }
        }
        json!({"basis":"provider-reported-charged-cents","cents":if reported>0 {Some(cents)} else {None},
            "reported_events":reported,"missing_events":missing,"coverage":if reported==0 {"unknown"} else if missing>0 {"partial"} else {"complete"}})
    }
    pub fn cursor_owner_state(&self) -> &'static str {
        if self.cursor_activity_accounts.last_selected_subject.is_some() {"last-verified-account"} else {"unowned"}
    }

    pub fn cursor_read(&self) -> bool {
        self.cursor_fetched_through.is_some()
    }

    pub fn cursor_coverage(&self) -> Value {
        match self.cursor_covered_since.zip(self.cursor_fetched_through) {
            Some((since, through)) => {
                let hourly = self.cursor_activity_accounts.last_selected_subject.as_ref()
                    .and_then(|key| self.cursor_activity_accounts.accounts.get(key))
                    .and_then(crate::cursor::ActivityAccount::hourly_covered_since)
                    .unwrap_or_else(|| since.max(through - 8.0 * 86400.0));
                json!({"status": "complete",
                    "hourly": {"since": crate::util::iso(hourly.max(through - crate::activity::HOUR_DAYS as f64 * 86400.0)), "through": crate::util::iso(through)},
                    "fine": {"since": crate::util::iso(since.max(through - crate::activity::FINE_HOURS * 3600.0)), "through": crate::util::iso(through)}})
            },
            None => json!({"status": "unknown"}),
        }
    }

    /// Own readings for the enabled providers.
    pub fn own_readings(&self, now: f64) -> Vec<Reading> {
        self.enabled().into_iter().map(|p| Reading::from_meter(p, self.meters.get(&p).unwrap_or(&Meter::default()), now)).collect()
    }

    /// Own readings, each replaced by a peer's when this PC cannot read the provider, or when the
    /// peer's reading of the same account is fresher.
    pub fn readings(&self, now: f64) -> Vec<Reading> {
        let mut readings = self.own_readings(now);
        for reading in readings.iter_mut() {
            // A selected local sign-in that failed ownership verification cannot authorize
            // a peer substitution. Keep its sign-in instruction on the unavailable headline.
            if reading.provider == Provider::Claude && self.claude_logins.iter().any(|row| row.headline
                && row.result.as_ref().err().is_some_and(|error| error.owner_unverified)) {
                continue;
            }
            // Peer quota cannot prove which local Cursor/Antigravity account is signed in.
            if crate::model::uses_typed_quota(reading.provider) && (self.quota_accounts.last(reading.provider).is_some()
                || reading.quota_identity.is_some() || (reading.provider == Provider::Cursor && self.cursor_quota_identity.is_some())) {
                continue;
            }
            let mut best: Option<Reading> = None;
            for peer in self.peers.values() {
                for value in peer.doc.get("providers").and_then(Value::as_array).into_iter().flatten() {
                    if crate::model::uses_typed_quota(reading.provider)
                        && value.get("account_identity").is_some_and(|identity| !identity.is_null()) { continue; }
                    // A reading that peer itself relayed from another device (possibly this PC) is not its own.
                    if value.get("source_device").is_some_and(|d| !d.is_null()) {
                        continue;
                    }
                    let Some(candidate) = Reading::from_peer(value, peer, &self.universal_resets, now) else { continue };
                    if reading.provider == Provider::Claude && self.claude_context.as_ref().and_then(|context| context.desktop.as_deref())
                        .is_some_and(|desktop| !value.get("account_uuid").and_then(Value::as_str).is_some_and(|id| id.eq_ignore_ascii_case(desktop))) {
                        continue;
                    }
                    if candidate.provider != reading.provider || !(candidate.status == "ok" || candidate.status == "stale") {
                        continue;
                    }
                    if candidate.headline_entry().is_none() {
                        continue;
                    }
                    if reading.claude_owner().is_some() && !same_account(&candidate, reading) {
                        continue;
                    }
                    let own_usable = reading.status == "ok";
                    let fresher = candidate.updated_at.unwrap_or(0.0) > reading.updated_at.unwrap_or(0.0);
                    let replace = if own_usable {
                        fresher && candidate.status == "ok" && same_account(&candidate, reading)
                    } else {
                        reading.headline_entry().is_none() || fresher
                    };
                    let better_than_best = best.as_ref().map(|b| candidate.updated_at > b.updated_at).unwrap_or(true);
                    if replace && better_than_best {
                        best = Some(candidate);
                    }
                }
            }
            if let Some(mut best) = best {
                // Keep this PC's own error visible when the fresher reading comes from elsewhere.
                if reading.error.is_some() {
                    best.error = reading.error.clone();
                    best.fix = reading.fix.clone();
                }
                best.refreshing = reading.refreshing;
                *reading = best;
            }
        }
        readings
    }

    /// Supply the UI a historical observation after normal live/peer selection. The meter and
    /// the readings used by routing, calibration and sync never receive this fallback.
    pub(crate) fn with_saved_quota(&self, reading: Reading, now: f64) -> Reading {
        let provider = reading.provider;
        if !crate::model::uses_typed_quota(provider) || reading.status == "ok" || reading.via.is_some() {
            return reading;
        }
        let owner = if provider == Provider::Cursor {
            self.cursor_quota_identity.as_ref().or(reading.quota_identity.as_ref())
        } else {
            reading.quota_identity.as_ref()
        };
        let saved = self.quota_accounts.rows().filter(|row| row.identity.provider() == provider
            && row.observed_at <= now && owner.map_or(true, |owner| owner == &row.identity))
            .max_by(|a, b| a.observed_at.total_cmp(&b.observed_at));
        let Some(saved) = saved else { return reading };

        let report = UsageReport { entries: saved.entries(), ..Default::default() };
        let main = crate::model::main_bucket(&report.entries);
        let preferred = report.preferred_entry();
        let windows: Vec<_> = report.entries.iter().map(|entry|
            (entry.clone(), snapshot::window_label(entry, main, preferred))).collect();
        let headline = display_headline(provider, &windows, &BTreeMap::new(), preferred.map(|entry| entry.id.clone()), saved.observed_at);
        Reading {
            provider,
            plan: saved.plan.clone(),
            updated_at: Some(saved.observed_at),
            status: "stale".into(),
            error: reading.error,
            fix: reading.fix,
            refreshing: reading.refreshing,
            windows,
            headline,
            quota_identity: Some(saved.identity.clone()),
            quota_unconfirmed: true,
            saved_quota: true,
            ..Reading::default()
        }
    }

    fn claude_saved_owner_unverified(&self, account: &CachedAccount) -> bool {
        self.claude_logins.iter().any(|login| {
            if !login.result.as_ref().err().is_some_and(|error| error.owner_unverified) { return false; }
            let Some(identity) = login.identity.as_ref() else { return false };
            // Legacy observations carry no organization UUID. With a matching account UUID,
            // quarantine them even after an email or workspace rename and on peer relays.
            match identity.account_uuid.as_deref().zip(account.account_uuid.as_deref()) {
                Some((expected, saved)) => same_provider_uuid(Some(expected), Some(saved))
                    && (identity.organization_uuid.is_none() || account.organization_uuid.is_none()
                        || same_provider_uuid(identity.organization_uuid.as_deref(), account.organization_uuid.as_deref())),
                None => identity.account_id() == account.id(),
            }
        })
    }

    /// Match native identity and timestamps before snapshot ISO strings lose subsecond precision.
    fn cached_source_unavailable(&self, provider: Provider, account: &CachedAccount) -> bool {
        if account.source_unavailable || (provider == Provider::Claude && self.claude_saved_owner_unverified(account)) {
            return true;
        }
        let failed_headline = self.meters.get(&provider).is_some_and(|meter| {
            let Some(report) = &meter.report else { return false };
            let owner = ClaudeOwner::new(report.account_uuid.as_deref(), report.organization_uuid.as_deref());
            (meter.error.is_some() || report.source_unavailable) && meter.updated_at == Some(account.updated_at)
                && ClaudeOwner::matches_or_legacy(owner, account.claude_owner(), || {
                    report.account.as_deref().is_some_and(|email| account_id(email, report.account_type.as_deref(), report.workspace.as_deref()) == account.id())
                })
        });
        let failed_login = provider == Provider::Claude && account.device.is_none() && self.claude_logins.iter().any(|login| {
            login.result.as_ref().err().is_some_and(|error| !error.owner_unverified)
                && login.matches_saved_account(account) && login.read_at >= account.updated_at
        });
        failed_headline || failed_login
    }

    /// The real sync acceptance boundary, shared by polling and synthetic offline regressions.
    fn accept_peer(&mut self, peer: Peer, now: f64) -> bool {
        self.accept_peer_checked(peer, now).0
    }

    /// Returns `(invalidation_changed, snapshot_changed)`. Skips `retaining_history` re-parse
    /// when `generated_at` and incoming wire `snapshot_hash` are identical to the retained peer.
    fn accept_peer_checked(&mut self, peer: Peer, now: f64) -> (bool, bool) {
        if let Some(existing) = self.peers.get(&peer.device_id) {
            if existing.generated_at == peer.generated_at
                && peer.snapshot_hash != (0, 0)
                && existing.snapshot_hash == peer.snapshot_hash
            {
                if existing.fetched_at != peer.fetched_at {
                    let mut refreshed = (**existing).clone();
                    refreshed.fetched_at = peer.fetched_at;
                    self.peers.insert(refreshed.device_id.clone(), Arc::new(refreshed));
                }
                return (self.adopt_peer_invalidations(now), false);
            }
            if existing.generated_at <= existing.fetched_at.min(peer.fetched_at) + 1.0
                && peer.generated_at < existing.generated_at
            {
                return (false, false);
            }
        }
        let peer = match self.peers.get(&peer.device_id) {
            Some(existing) => peer.retaining_history(existing),
            None => peer,
        };
        self.peers.insert(peer.device_id.clone(), Arc::new(peer));
        (self.adopt_peer_invalidations(now), true)
    }

    /// Sync carries only invalidation metadata into this PC's observations. Persist it before
    /// publishing or recording another sample so live meters cannot bypass a peer's later cutoff.
    fn adopt_peer_invalidations(&mut self, now: f64) -> bool {
        let mut changed = false;
        for provider in [Provider::Claude, Provider::Codex] {
            let cache_arc = if provider == Provider::Claude { &mut self.claude_accounts } else { &mut self.accounts };
            let cache = Arc::make_mut(cache_arc);
            let mut cache_changed = false;
            for (kind, peer_account) in self.peers.values().flat_map(|peer| peer.accounts.iter()) {
                if *kind == provider { cache_changed |= cache.adopt_peer_invalidation(peer_account, now); }
            }
            if cache_changed { cache.save(); changed = true; }
            if let Some(meter) = self.meters.get_mut(&provider) {
                if let Some(report) = meter.report.take() {
                    let report = cache.qualify_report(report);
                    if report.quota_unconfirmed {
                        meter.error = Some("Quota is unconfirmed after conflicting reset evidence. Waiting for a newer API reading.".into());
                    }
                    meter.report = Some(report);
                }
            }
        }
        if !self.claude_logins.is_empty() {
            let claude_accounts = self.claude_accounts.clone();
            for login in self.claude_logins.make_mut() {
                if let Ok(report) = &mut login.result { *report = claude_accounts.qualify_report(report.clone()); }
            }
        }
        changed
    }

    /// Planning uses this PC's verified successful observations, independently of
    /// any newer readings selected from peers for the visible quota cards.
    pub(crate) fn local_planning_accounts(&self, provider: Provider, now: f64) -> Vec<CachedAccount> {
        let own = if provider == Provider::Claude { &self.claude_accounts } else { &self.accounts };
        let mut cache = if provider == Provider::Codex {
            AccountCache::default().classify_codex_plans()
        } else {
            AccountCache::default()
        };
        cache.accounts = own.accounts.iter().filter(|account| account.device.is_none())
            .map(clone_account_without_usage).collect();
        cache.apply_announced_reset(latest_universal_reset(&self.universal_resets, provider).cloned(), now);
        for account in &mut cache.accounts {
            account.source_unavailable = self.cached_source_unavailable(provider, account);
        }
        if provider == Provider::Claude {
            current_claude_accounts(&cache.accounts).cloned().collect()
        } else { cache.accounts }
    }

    /// This PC's cached logins for a provider plus those read on peers (tagged with the peer's
    /// name); the newest reading per login wins. Pass `include_token_usage = false` for quota/routing
    /// views so multi-hundred-day Codex token histories are not cloned on every tick.
    pub fn merged_accounts_for(&self, provider: Provider, include_token_usage: bool) -> Vec<CachedAccount> {
        let own = if provider == Provider::Claude { &self.claude_accounts } else { &self.accounts };
        let mut cache = if include_token_usage {
            own.as_ref().clone()
        } else {
            let mut stripped = if provider == Provider::Codex {
                AccountCache::default().classify_codex_plans()
            } else {
                AccountCache::default()
            };
            stripped.accounts = own.accounts.iter().map(clone_account_without_usage).collect();
            stripped
        };
        for account in &mut cache.accounts {
            account.source_unavailable = self.cached_source_unavailable(provider, account);
            if account.source_unavailable {
                if let Some(credits) = account.codex_credits.as_mut() { credits.stale = true; }
            }
        }
        let mut peers: Vec<&Arc<Peer>> = self.peers.values().collect();
        peers.sort_by(|a, b| a.generated_at.partial_cmp(&b.generated_at).unwrap_or(std::cmp::Ordering::Equal));
        for peer in peers {
            for (kind, account) in &peer.accounts {
                if *kind != provider {
                    continue;
                }
                let report = UsageReport { entries: account.entries.clone(), plan: account.plan.clone(),
                    account_type: account.account_type.clone(), workspace: account.workspace.clone(),
                    account: Some(account.email.clone()), available_reset_count: account.available_reset_count,
                    codex_credits: account.codex_credits.clone(), account_uuid: account.account_uuid.clone(),
                    organization_uuid: account.organization_uuid.clone(),
                    source_unavailable: account.source_unavailable,
                    quota_source: account.quota_source.clone(), quota_unconfirmed: account.quota_unconfirmed, quota_unconfirmed_at: account.quota_unconfirmed_at, announced_reset_at: account.announced_reset_at,
                    observed_at: Some(account.updated_at),
                    ..Default::default() };
                cache.record(&report, now_secs(), account.device.as_deref());
                if include_token_usage && provider == Provider::Codex {
                    if let Some(usage) = &account.token_usage {
                        cache.merge_peer_usage(usage, &account.email, account.account_type.as_deref(), account.updated_at);
                    }
                }
            }
        }
        cache.apply_announced_reset(latest_universal_reset(&self.universal_resets, provider).cloned(), now_secs());
        if provider == Provider::Claude {
            for account in &mut cache.accounts {
                account.source_unavailable |= self.claude_saved_owner_unverified(account);
            }
        }
        let mut list = if provider == Provider::Claude {
            current_claude_accounts(&cache.accounts).cloned().collect()
        } else { cache.accounts };
        list.sort_by(|a, b| b.updated_at.partial_cmp(&a.updated_at).unwrap_or(std::cmp::Ordering::Equal));
        list
    }

    /// Codex logins (own and peers'), including token usage history.
    pub fn merged_accounts(&self) -> Vec<CachedAccount> {
        self.merged_accounts_for(Provider::Codex, true)
    }

    /// Credits, banked resets and bonuses from the readings plus reset news: claimable first, newest next.
    pub fn promotions(&self, readings: &[Reading], include_peers: bool) -> Vec<Promotion> {
        self.promotions_at(readings, include_peers, now_secs())
    }

    fn promotions_at(&self, readings: &[Reading], include_peers: bool, now: f64) -> Vec<Promotion> {
        let enabled = self.enabled();
        let mut all: Vec<Promotion> = readings.iter().flat_map(|r| r.promotions.iter()
            .map(move |p| qualify_promotion(p, Some(r), self.promotion_source_healthy(r, now), now))).collect();
        all.extend(self.feed.iter().filter(|p| enabled.contains(&p.provider))
            .map(|p| { let mut p = p.clone(); p.actionable = false; p }));
        if include_peers {
            for peer in self.peers.values() {
                let sources: Vec<Reading> = peer.doc.get("providers").and_then(Value::as_array).into_iter().flatten()
                    .filter(|p| !p.get("source_device").is_some_and(|d| !d.is_null()))
                    .filter_map(|p| Reading::from_peer(p, peer, &self.universal_resets, now)).collect();
                for p in peer.doc.get("promotions").and_then(Value::as_array).into_iter().flatten()
                    .filter_map(promotion_from_json).filter(|p| enabled.contains(&p.provider)) {
                    // A top-level benefit carries no account/read time. Only that peer's own
                    // provider report can establish it; a fresh relay cannot refresh old evidence.
                    let source = sources.iter().find(|r| r.provider == p.provider && r.promotions.iter().any(|item| item.id == p.id));
                    let benefit = source.and_then(|r| r.promotions.iter().find(|item| item.id == p.id)).unwrap_or(&p);
                    all.push(qualify_promotion(benefit, source, self.promotion_peer_healthy(peer, now), now));
                }
            }
        }
        let mut seen = BTreeSet::new();
        all.retain(|p| seen.insert(p.id.clone()));
        all.sort_by(|a, b| {
            b.actionable.cmp(&a.actionable).then_with(|| {
                let key = |p: &Promotion| p.date.or(p.expires).unwrap_or(0.0);
                key(b).partial_cmp(&key(a)).unwrap_or(std::cmp::Ordering::Equal)
            })
        });
        all
    }

    fn promotion_peer_healthy(&self, peer: &Peer, now: f64) -> bool {
        !peer.stale(now) && self.sync.contacts.get(&peer.device_id).map_or(true, |contact| contact.error.is_none())
    }

    fn promotion_source_healthy(&self, reading: &Reading, now: f64) -> bool {
        let Some(via) = &reading.via else { return true };
        self.peers.values().filter(|peer| &peer.name == via && self.promotion_peer_healthy(peer, now)).any(|peer| {
            peer.doc.get("providers").and_then(Value::as_array).into_iter().flatten()
                .filter(|p| !p.get("source_device").is_some_and(|d| !d.is_null()))
                .filter_map(|p| Reading::from_peer(p, peer, &self.universal_resets, now))
                .any(|source| source.provider == reading.provider
                    && ClaudeOwner::matches_or_legacy(source.claude_owner(), reading.claude_owner(), || source.account_id() == reading.account_id())
                    && source.updated_at == reading.updated_at && source.status == "ok")
        })
    }

    /// Every place work can run: each provider's signed-in account plus fresh saved Codex/Claude logins.
    pub fn seats(&self, readings: &[Reading], accounts: &[CachedAccount], claude_accounts: &[CachedAccount], now: f64) -> BTreeMap<Provider, Vec<Seat>> {
        self.seats_with_sources(readings, accounts, claude_accounts, now).into_iter()
            .map(|(provider, seats)| (provider, seats.into_iter().map(|(seat, _)| seat).collect())).collect()
    }

    fn seats_with_sources<'a>(&self, readings: &'a [Reading], accounts: &'a [CachedAccount],
        claude_accounts: &'a [CachedAccount], now: f64,
    ) -> BTreeMap<Provider, Vec<(Seat, SeatSource<'a>)>> {
        let mut seats: BTreeMap<Provider, Vec<(Seat, SeatSource<'a>)>> = BTreeMap::new();
        for reading in readings {
            if reading.legacy_claude_superseded(claude_accounts) { continue; }
            // A failed or old read keeps its last good windows, marked stale, only while it names its
            // account. Every main-bucket window bounds the seat (Router.liveSeat), so each needs its
            // reset still ahead: a passed or unknown reset may have refilled it. Antigravity's windows
            // are per-model quotas, gated in routing::model_limits, so only its headline bounds the seat.
            if reading.quota_unconfirmed || reading.assumed_resets.values().any(|reset| matches!(reset, AssumedReset::Announced(_))) { continue; }
            let stale = reading.status != "ok";
            if crate::model::uses_typed_quota(reading.provider) && (stale || reading.via.is_some()) { continue; }
            if stale && reading.account.as_deref().map_or(true, |a| a.trim().is_empty()) {
                continue;
            }
            let Some((entry, _)) = reading.headline_entry() else { continue };
            let bounds = |e: &Entry| if reading.provider == Provider::Antigravity { e.id == entry.id } else { e.bucket_id == entry.bucket_id };
            let raw_bounding: Vec<&Window> = if !reading.raw_entries.is_empty() {
                reading.raw_entries.iter().filter(|e| bounds(e)).map(|e| &e.window).collect()
            } else {
                reading.windows.iter().filter(|(e, _)| bounds(e)).map(|(e, _)| &e.window).collect()
            };
            let Some((remaining, state)) = routing::bounded_capacity(
                raw_bounding, now, stale
            ) else { continue };
            seats.entry(reading.provider).or_default().push((Seat {
                provider: reading.provider,
                account: reading.account.clone(),
                account_type: reading.account_type.clone(),
                workspace: reading.workspace.clone(),
                remaining,
                state,
                live: true,
                bonus: reading.has_bonus(),
                stale,
                variant: None,
            }, SeatSource::Live(reading)));
        }
        let codex: Vec<_> = accounts.iter().collect();
        let claude: Vec<_> = current_claude_accounts(claude_accounts).collect();
        for (provider, accounts) in [(Provider::Codex, codex), (Provider::Claude, claude)] {
            if !self.enabled().contains(&provider) { continue; }
            let live = readings.iter().find(|r| r.provider == provider);
            for account in accounts.into_iter().filter(|a| !a.entries.is_empty()) {
                if live.is_some_and(|reading| reading.matches_saved_account(account)
                    || reading.supersedes_legacy_claude_account(account)) { continue; }
                if !(0.0..=600.0).contains(&(now - account.updated_at)) { continue; }
                let Some(main) = crate::model::main_bucket(&account.entries) else { continue };
                if account.quota_unconfirmed || account.awaits_announced_reset(now) { continue; }
                if provider == Provider::Claude && self.claude_saved_owner_unverified(account) { continue; }
                let stale = self.cached_source_unavailable(provider, account);
                let Some((remaining, state)) = routing::bounded_capacity(
                    account.entries.iter().filter(|e| e.bucket_id == main).map(|e| &e.window), now, stale
                ) else { continue };
                seats.entry(provider).or_default().push((Seat {
                    provider,
                    account: Some(account.email.clone()),
                    account_type: account.account_type.clone(),
                    workspace: account.workspace.clone(),
                    remaining,
                    state,
                    live: false,
                    bonus: false,
                    stale,
                    variant: None,
                }, SeatSource::Saved(account)));
            }
        }
        seats
    }

    pub fn recommendations(&self, work: &str, readings: &[Reading], accounts: &[CachedAccount], claude_accounts: &[CachedAccount], now: f64, limit: usize) -> Vec<Recommendation> {
        let Some(table) = &self.capabilities else { return vec![] };
        let seats = self.seats_with_sources(readings, accounts, claude_accounts, now);
        let mut picks = Vec::new();
        for (seat, source) in seats.values().flatten() {
            let windows = source.windows();
            let limits = routing::model_limits(table, &[(seat.provider, windows, seat.stale)], now);
            picks.extend(routing::recommend(work, table, &[(seat.provider, vec![seat.clone()])].into(), &limits, limit));
        }
        picks.sort_by(|a, b| b.fit.partial_cmp(&a.fit).unwrap_or(std::cmp::Ordering::Equal));
        picks.truncate(limit);
        picks
    }

    pub fn routing_json(&self, readings: &[Reading], accounts: &[CachedAccount], claude_accounts: &[CachedAccount], now: f64) -> Option<Value> {
        let table = self.capabilities.as_ref()?;
        let mut recommendations = serde_json::Map::new();
        for (work, _) in routing::WORK_TYPES {
            let picks: Vec<Value> = self
                .recommendations(work, readings, accounts, claude_accounts, now, 5)
                .into_iter()
                .map(|r| json!({
                    "provider": r.seat.provider.id(), "account_id": r.seat.account_id(), "account": r.seat.account,
                    "account_type": r.seat.account_type, "workspace": r.seat.workspace, "model": r.model, "display": r.display,
                    "score": r.score.round() as i64, "fit": r.fit.round() as i64, "headroom_pct": r.seat.remaining.round() as i64,
                    "live": r.seat.live, "stale": r.seat.stale, "reason": r.reason, "confidence": r.confidence,
                }))
                .collect();
            recommendations.insert(work.to_string(), Value::Array(picks));
        }
        Some(json!({"capabilities_version": table.version, "capabilities_as_of": table.as_of,
            "catalog": table.catalog_json(), "recommendations": recommendations}))
    }

    /// The document this PC publishes (its own readings only), without `generated_at`.
    /// Call on a cloned State: building it never needs the engine lock.
    pub fn snapshot_body(&self, now: f64) -> Value {
        let readings = self.own_readings(now);
        let providers: Vec<Value> = self
            .enabled()
            .into_iter()
            .map(|p| {
                let meter = self.meters.get(&p).cloned().unwrap_or_default();
                let mut report = meter.report.clone();
                if let Some(report) = &mut report {
                    if let Some(reset) = latest_universal_reset(&self.universal_resets, p)
                        .filter(|reset| reset.date <= now && meter.updated_at.is_some_and(|at| reset.date > at)) {
                        report.announced_reset_at = Some(report.announced_reset_at.map_or(reset.date, |old| old.max(reset.date)));
                    }
                }
                let mut value = snapshot::provider_json(&MeterReading { provider: p, report: report.as_ref(), updated_at: meter.updated_at, error: meter.error.as_deref() }, now);
                value["plan_yield"] = json!(self.plan_yield(p, now).iter().map(|estimate| {
                    let mut row = serde_json::to_value(estimate).unwrap_or(Value::Null);
                    if let Some(fields) = row.as_object_mut() {
                        if let Some(id) = fields.remove("id") { fields.insert("window".into(), id); }
                    }
                    row
                }).collect::<Vec<_>>());
                if let Some(reading) = readings.iter().find(|r| r.provider == p) {
                    value["promotions"] = json!(reading.promotions.iter().map(|benefit|
                        snapshot::promotion_json(&qualify_promotion(benefit, Some(reading), self.promotion_source_healthy(reading, now), now))).collect::<Vec<_>>());
                }
                value
            })
            .collect();
        let promotions: Vec<Value> = self.promotions_at(&readings, false, now).iter().map(snapshot::promotion_json).collect();
        let enabled = self.enabled();
        let claude = (enabled.contains(&Provider::Claude) && self.scanned.contains("claude")).then_some(self.claude_log.as_ref());
        let codex = (enabled.contains(&Provider::Codex) && self.scanned.contains("codex")).then_some(self.codex_log.as_ref());
        let mut hour_ledgers: Vec<(&str, &Ledger)> = Vec::new();
        if let Some(ledger) = claude {
            hour_ledgers.push(("claude", ledger));
        }
        if let Some(ledger) = codex {
            hour_ledgers.push(("codex", ledger));
        }
        let mut account_activity = serde_json::Map::new();
        if enabled.contains(&Provider::Cursor) && self.cursor_read() { account_activity.insert("cursor".into(), json!({})); }
        let device_day_history: serde_json::Map<String,Value> = [("claude",claude),("codex",codex)].into_iter()
            .filter_map(|(p,l)| l.map(|l| (p.to_string(), snapshot::day_history(l)))).collect();
        let account_day_history: serde_json::Map<String,Value> = if enabled.contains(&Provider::Cursor) && self.cursor_read() {
            serde_json::Map::from_iter([("cursor".into(),snapshot::day_history(&self.cursor))])
        } else { serde_json::Map::new() };
        let cached_json = |provider: Provider, account: &CachedAccount, with_history| {
            let mut value = snapshot::account_json(account, with_history);
            let failed = self.cached_source_unavailable(provider, account) || readings.iter().any(|r| {
                r.provider == provider && r.status != "ok" && r.updated_at == Some(account.updated_at)
                    && r.matches_saved_account(account)
            });
            value["source_unavailable"] = json!(failed);
            if provider == Provider::Claude && self.claude_saved_owner_unverified(account) {
                // Keep local history intact. Peers receive the account's unavailable state
                // without quota previously attributed to an unverified sign-in.
                for window in value["windows"].as_array_mut().into_iter().flatten() {
                    window["used_pct"] = Value::Null;
                }
                value.as_object_mut().unwrap().remove("reported_windows");
            }
            if failed {
                if let Some(credits) = value.get_mut("codex_credits").and_then(Value::as_object_mut) {
                    credits.insert("stale".into(), json!(true));
                }
            }
            value
        };
        let claude_accounts: Vec<_> = current_claude_accounts(&self.claude_accounts.accounts).cloned().collect();
        let mut document = json!({
            "schema": snapshot::SCHEMA,
            "device": snapshot::device(&self.device_id, &self.device_name),
            "providers": providers,
            "promotions": promotions,
            // A superseded email-only login stays in the cache as history but is not exported as a login.
            "codex_accounts": visible_accounts(&self.accounts.accounts).iter().map(|a| cached_json(Provider::Codex, a, true)).collect::<Vec<_>>(),
            "claude_accounts": visible_accounts(&claude_accounts).iter().map(|a| cached_json(Provider::Claude, a, false)).collect::<Vec<_>>(),
            "cursor_accounts": if enabled.contains(&Provider::Cursor) { crate::typed_peer::saved_json(&self.quota_accounts, Provider::Cursor) } else { vec![] },
            "antigravity_accounts": if enabled.contains(&Provider::Antigravity) { crate::typed_peer::saved_json(&self.quota_accounts, Provider::Antigravity) } else { vec![] },
            "activity": {
                "device": {},
                "day_history_version": 1,
                "device_day_history": device_day_history,
                "account_day_history": account_day_history,
                "device_day_coverage": { "claude": self.device_day_coverage("claude"), "codex": self.device_day_coverage("codex") },
                "cursor_event_ownership":{"status":self.cursor_owner_state(),"identity_exported":false,"paying_plan":"unknown",
                    "read_at":self.cursor_fetched_through,"read_error":self.activity_errors.get("cursor")},
                "cursor_reported_cost":self.cursor_reported_cost(),
                "history_state": { "cursor": if self.cursor_read() { "ready" } else if self.activity_errors.contains_key("cursor") || self.activity_errors.contains_key("cursor-storage") { "unavailable" } else { "loading" } },
                "device_hours": snapshot::device_hours(&hour_ledgers, now),
                "device_fine": snapshot::device_fine(&hour_ledgers, now),
                "device_projects": {},
                "device_coverage": {
                    "claude": self.device_coverage("claude"),
                    "codex": self.device_coverage("codex"),
                },
                "account": account_activity,
            },
        });
        let coverage = document["activity"]["device_coverage"].clone();
        snapshot::verified_empty_buckets(&mut document["activity"], &hour_ledgers, &coverage, now);
        if let Some(routing) = self.routing_json(&readings, &self.accounts.accounts, &self.claude_accounts.accounts, now) {
            document["routing"] = routing;
        }
        snapshot::mark_failed_codex_credits(&mut document);
        document
    }

    /// Only publish a replacement after its cache was saved, or while the scanner holds one that is
    /// too large to save; unreadable empty scans
    /// must not erase previously retained totals either.
    fn apply_log_scan(&mut self, source: Source, ledger: Ledger, stats: ScanStats) {
        let key = if source == Source::Claude { "claude" } else { "codex" };
        let prior = if source == Source::Claude { &mut self.claude_log } else { &mut self.codex_log };
        if (!stats.persistence_failed || stats.held_in_memory) && !(stats.error.is_some() && ledger.is_empty()) {
            *prior = Arc::new(ledger);
        }
        if let Some(error) = &stats.error {
            self.activity_errors.insert(key, error.clone());
            if !prior.is_empty() { self.scanned.insert(key); } else { self.scanned.remove(key); }
        } else {
            self.activity_errors.remove(key);
            self.scanned.insert(key);
        }
        self.scan_stats.insert(key, stats);
        self.activity_version += 1;
    }

    /// Readings from other Codex sign-in folders update their saved accounts only. The headline
    /// meter keeps showing the default folder's login, as a Claude sign-in folder does.
    fn apply_extra_codex(&mut self, reports: Vec<UsageReport>, at: f64) -> bool {
        let mut changed = false;
        for mut report in reports {
            if report.account.as_deref().map_or(true, |email| email.trim().is_empty()) { continue; }
            report.observed_at.get_or_insert(at);
            Arc::make_mut(&mut self.accounts).record(&report, at, None);
            changed = true;
        }
        changed
    }

    /// Account history has independent health; a failed read cannot replace saved totals
    /// or turn healthy local-log coverage into an account-wide guarantee.
    fn apply_codex_history(&mut self, result: Result<(CodexTokenUsage, Option<String>, Option<String>), ReadError>, at: f64) -> bool {
        match result {
            Ok((usage, Some(email), kind)) if !email.trim().is_empty() => {
                Arc::make_mut(&mut self.accounts).record_token_usage(usage, &email, kind.as_deref(), at);
                self.activity_errors.remove("codex-history");
                self.activity_version += 1;
                true
            }
            result => {
                let reason = match result {
                    Err(error) => error.message,
                    _ => "Account identity unavailable".into(),
                };
                self.activity_errors.insert("codex-history", format!("Codex account history unavailable: {reason}. Keeping saved totals."));
                self.activity_version += 1;
                false
            }
        }
    }

    pub fn cursor_day_coverage(&self) -> Value {
        match &self.cursor_day_coverage {
            Some(proof) if !self.activity_errors.contains_key("cursor") && !self.activity_errors.contains_key("cursor-storage")
                => json!({"status":"complete","context":proof.context,"daily":{"since":iso(proof.since),"through":iso(proof.through)}}),
            _ => json!({"status":"unknown"}),
        }
    }

    pub fn device_day_coverage(&self, provider: &str) -> Value {
        let ledger = if provider == "claude" { &self.claude_log } else { &self.codex_log };
        let proof = self.scan_stats.get(provider).and_then(|s| s.day_coverage.as_ref());
        let mut contexts: Vec<_> = ledger.day_buckets.values().map(|b| b.context.clone()).collect();
        if let Some(proof) = proof { contexts.push(proof.context.clone()); }
        contexts.sort_by(|a,b| (&a.time_zone,a.reconstruction).cmp(&(&b.time_zone,b.reconstruction))); contexts.dedup();
        let unresolved = ledger.unresolved();
        let unknown = !unresolved.is_empty() || !unresolved.projects.is_empty() || !ledger.overlapping_day_buckets.is_empty()
            || !ledger.overlapping_legacy_days.is_empty() || !ledger.overlapping_legacy_projects.is_empty() || contexts.len() != 1;
        if unknown { return json!({"status":"unknown","reason":"Civil-day context or retained observations are unresolved","contexts":contexts}); }
        match proof {
            Some(proof) if !self.activity_errors.contains_key(provider) => json!({"status":"complete","context":proof.context,"daily":{"since":iso(proof.since),"through":iso(proof.through)}}),
            _ => json!({"status":"unknown","contexts":contexts}),
        }
    }

    pub fn device_coverage(&self, provider: &str) -> Value {
        let issue = self.activity_errors.get(provider)
            .or_else(|| self.scan_stats.get(provider).and_then(|stats| stats.error.as_ref()));
        if let Some(reason) = issue {
            json!({"status": "partial", "reason": reason})
        } else if let Some((since, through)) = self.scan_stats.get(provider)
            .and_then(|stats| stats.coverage_since.zip(stats.coverage_through)) {
            // The first trusted scan is independent of preexisting token history. Retention
            // further bounds each resolution without inferring it from a nonzero event.
            json!({"status": "complete",
                "hourly": {"since": crate::util::iso(since.max(through - crate::activity::HOUR_DAYS as f64 * 86400.0)), "through": crate::util::iso(through)},
                "fine": {"since": crate::util::iso(since.max(through - crate::activity::FINE_HOURS * 3600.0)), "through": crate::util::iso(through)}})
        } else {
            json!({"status": "unknown"})
        }
    }
}

struct CursorPublication {
    attempt: u64,
    generation: u64,
    session: Option<crate::cursor::Session>,
}

impl CursorPublication {
    fn accepts(&self, current: &Result<crate::cursor::Session, ReadError>) -> bool {
        match (&self.session, current) {
            (Some(captured), Ok(current)) => captured == current && current.expires_at.map_or(true, |expiry| expiry > now_secs()),
            (None, Err(_)) => true, // Only a failure can have been produced without a captured session.
            _ => false,
        }
    }
}

fn clone_account_without_usage(account: &CachedAccount) -> CachedAccount {
    CachedAccount {
        email: account.email.clone(),
        plan: account.plan.clone(),
        account_type: account.account_type.clone(),
        workspace: account.workspace.clone(),
        entries: account.entries.clone(),
        available_reset_count: account.available_reset_count,
        codex_credits: account.codex_credits.clone(),
        updated_at: account.updated_at,
        token_usage: None,
        device: account.device.clone(),
        account_uuid: account.account_uuid.clone(),
        organization_uuid: account.organization_uuid.clone(),
        source_unavailable: account.source_unavailable,
        quota_source: account.quota_source.clone(),
        quota_unconfirmed: account.quota_unconfirmed,
        quota_unconfirmed_at: account.quota_unconfirmed_at,
        announced_reset_at: account.announced_reset_at,
    }
}

fn validate_owned_report(provider: Provider, result: Result<UsageReport, ReadError>) -> Result<UsageReport, ReadError> {
    result.and_then(|report| {
        if report.quota_identity.is_some() && Observation::from_report(provider, &report).is_none() {
            Err(ReadError::invalid(provider.name()))
        } else {
            Ok(report)
        }
    })
}

impl Engine {
    pub fn new() -> Arc<Engine> {
        let mut settings = Settings::load();
        let (mut cursor, mut cursor_storage_error) = match load_cursor_cache() { Ok(cache) => (cache,None), Err(error) => (CursorCache::default(),Some(error)) };
        // Original global observations stay separately readable, with no inferred owner.
        let cursor_unowned=Arc::new(cursor.ledger.clone());
        cursor=CursorCache::default();
        let cursor_accounts=match load_cursor_accounts_at(&cursor_accounts_path()) {
            Ok(accounts)=>accounts, Err(error)=>{ cursor_storage_error=Some(error); Default::default() }
        };
        if let Some(owned)=cursor_accounts.last_selected_subject.as_ref().and_then(|key|cursor_accounts.accounts.get(key)) {
            cursor.ledger=owned.ledger.clone(); cursor.fetched_through=owned.fetched_through;
            cursor.covered_since=owned.covered_since; cursor.day_coverage=owned.day_coverage.clone();
        }
        let claude_context = crate::claude::AccountContext::load(&settings.claude_config_dirs, settings.claude_primary.as_deref());
        let claude_desktop_unlinked = claude_context.desktop.is_some() && !claude_context.linked();
        let claude_desktop_setup = claude_context.desktop.clone().filter(|_| claude_desktop_unlinked).map(|uuid| (uuid, None));
        let now = now_secs();
        let universal_resets = crate::universal_reset::load_cached_resets(now);
        let mut meters = BTreeMap::new();
        for &provider in &[Provider::Claude, Provider::Codex] {
            let latest = latest_universal_reset(&universal_resets, provider).cloned();
            if latest.is_some() {
                let mut meter = Meter::default();
                meter.universal_reset = latest;
                meters.insert(provider, meter);
            }
        }
        let (usage_reports, usage_tracking_warning) = match crate::usage_tracking::load_at(&crate::usage_tracking::cache_path()) {
            Ok(reports) => (reports, None), Err(error) => (Default::default(), Some(error)),
        };
        let (quota_accounts, quota_accounts_warning) = match QuotaAccounts::load(&crate::quota_accounts::path()) {
            Ok(accounts) => (accounts, None), Err(warning) => (QuotaAccounts::default(), Some(warning)),
        };
        if settings.enabled.is_none() {
            settings.enabled = Some(initial_providers(Settings::detected(), &quota_accounts, now));
            settings.save();
        }
        let cursor_accounts = Arc::new(cursor_accounts);
        let mut state = State {
            settings,
            device_id: snapshot::device_id(),
            device_name: snapshot::device_name(),
            meters,
            accounts: Arc::new(AccountCache::load("codex-accounts.json").classify_codex_plans()),
            claude_accounts: Arc::new(AccountCache::load("claude-accounts.json")),
            quota_accounts: Arc::new(quota_accounts),
            quota_accounts_warning,
            quota_accounts_revision: 0,
            cursor_quota_identity: None,
            cursor_quota_generation: 0,
            cursor_context_ticket: 0,
            cursor_attempt: 0,
            claude_log: Arc::new(Ledger::default()),
            codex_log: Arc::new(Ledger::default()),
            cursor: Arc::new(cursor.ledger),
            cursor_unowned,
            cursor_persistence_baseline: cursor_accounts.clone(),
            cursor_activity_accounts: cursor_accounts,
            cursor_fetched_through: cursor.fetched_through,
            cursor_covered_since: cursor.covered_since,
            cursor_day_coverage: cursor.day_coverage,
            burn: Arc::new(BurnHistory::load()),
            calibration: Arc::new(Default::default()), calibration_epochs: BTreeMap::new(), calibration_revision: 0, calibration_storage_error: None, telemetry_error: None,
            scan_stats: BTreeMap::new(),
            activity_errors: cursor_storage_error.map(|error| BTreeMap::from([("cursor-storage",error)])).unwrap_or_default(),
            running: BTreeSet::new(),
            last_run: BTreeMap::new(),
            feed: vec![],
            universal_resets,
            official_updates: Arc::new(crate::official_updates::Updates::load(now)),
            alerts_sent: crate::universal_reset::load_alerts_sent(),
            pending_alerts: vec![],
            peers: sync::load_history(),
            sync: SyncStatus::default(),
            peer_polls: PeerPollSchedule::default(),
            peer_resume_pending: false,
            renewing: None,
            claude_logins: ClaudeLogins::default(),
            claude_basis: None,
            claude_desktop_unlinked,
            claude_desktop_setup,
            claude_context: Some(Arc::new(claude_context)),
            claude_generation: 1,
            claude_selection_generation: 1,
            claude_context_ticket: 0,
            claude_refresh_pending: true,
            capabilities: Capabilities::load().map(Arc::new),
            activity_version: 1,
            usage_reports: Arc::new(usage_reports),
            usage_tracking_warning,
            scanned: BTreeSet::new(),
        };
        state.adopt_peer_invalidations(now);
        state.load_calibration(now);
        Arc::new(Engine { sync_enabled: AtomicBool::new(state.settings.sync_enabled), state: Mutex::new(state), listeners: Mutex::new(vec![]), snapshot: Mutex::new(SnapshotCache::default()), usage_import: Mutex::new(()), claude_reader: Mutex::new(()), claude_ticket: AtomicU64::new(1), quota_writer: Mutex::new(()), burn_writer: Mutex::new(BurnSaveState::default()), cursor_ticket: AtomicU64::new(1), cursor_db_cache: Mutex::new(None), last_state_minute: Mutex::new(None), calibration_runtime: Default::default() })
    }

    /// Explicit local import only. The renderer never supplies arbitrary paths or raw exports.
    pub fn import_usage_report_path(&self, path: &std::path::Path) -> Result<(), String> {
        let _serial = self.usage_import.lock().unwrap_or_else(|p|p.into_inner());
        let result = crate::usage_tracking::import_at(path, &crate::usage_tracking::cache_path());
        {
            let mut state = self.lock();
            match &result {
                Ok(reports) => { state.usage_reports=Arc::new(reports.clone()); state.usage_tracking_warning=None; },
                Err(error) => { state.usage_tracking_warning=Some(error.clone()); },
            }
            state.activity_version += 1;
        }
        self.notify(Change::Activity);
        result.map(|_| ())
    }

    pub fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    /// A consistent copy of the state for building views and documents without the lock.
    pub fn state_copy(&self) -> State {
        self.lock().clone()
    }

    pub fn subscribe(&self, listener: impl Fn(Change) + Send + Sync + 'static) {
        self.listeners.lock().unwrap_or_else(|p| p.into_inner()).push(Arc::new(listener));
    }

    pub fn notify(&self, change: Change) {
        let listeners: Vec<Listener> = self.listeners.lock().unwrap_or_else(|p| p.into_inner()).clone();
        for listener in listeners {
            let _ = catch_unwind(AssertUnwindSafe(|| listener(change)));
        }
    }

    // Use wall time so a scheduler pause during suspend is visible regardless of the OS sleep timer.
    fn peer_resume_due(last_tick: Option<f64>, now: f64) -> bool {
        last_tick.is_some_and(|last| now - last >= 30.0 || now < last)
    }

    /// Starts the scheduler and the sync listener.
    pub fn start(self: &Arc<Self>) {
        self.start_calibration_receiver();
        let engine = self.clone();
        std::thread::Builder::new()
            .name("scheduler".into())
            .spawn(move || {
                let mut last_tick = None;
                loop {
                    let now = now_secs();
                    let resume_peers = Self::peer_resume_due(last_tick, now);
                    last_tick = Some(now);
                    let _ = catch_unwind(AssertUnwindSafe(|| engine.tick_with_peer_resume(false, resume_peers)));
                    std::thread::sleep(std::time::Duration::from_secs(15));
                }
            })
            .expect("scheduler thread");
        let engine = self.clone();
        std::thread::Builder::new()
            .name("sync-server".into())
            .spawn(move || loop {
                let inner = engine.clone();
                let _ = catch_unwind(AssertUnwindSafe(move || inner.serve_forever()));
                std::thread::sleep(std::time::Duration::from_secs(10));
            })
            .expect("sync thread");
    }

    /// One scheduler step: starts whatever is due. `force` refreshes everything now.
    pub fn tick(self: &Arc<Self>, force: bool) {
        self.tick_with_peer_resume(force, false);
    }

    fn tick_with_peer_resume(self: &Arc<Self>, force: bool, resume_peers: bool) {
        if resume_peers { self.invalidate_calibration_on_resume(); }
        let capture = self.capture_claude_context(|| self.claude_context());
        let claude_changed = self.lock().observe_claude_capture(capture);
        let cursor_enabled = self.lock().enabled().contains(&Provider::Cursor);
        let cursor_changed = if cursor_enabled { self.poll_cursor_db_context() } else { false };
        if force {
            let previous = self.lock().capabilities.clone();
            // File I/O and validation stay outside the state mutex. Failed edits keep the last valid table.
            let next = Capabilities::reload(previous.as_deref()).map(Arc::new);
            self.lock().capabilities = next;
        }
        let now = now_secs();
        let mut reset_changed = false;
        let (providers, jobs) = {
            let mut state = self.lock();
            let enabled = state.enabled();
            let claude_pending = state.claude_refresh_pending;
            let mut providers = Vec::new();
            for provider in &enabled {
                let meter = state.meters.entry(*provider).or_default();
                if meter.refreshing {
                    continue;
                }
                let due = limit_read_due(meter, *provider, now, force, claude_pending);
                // Any window whose reset time has passed (the week or its five-hour sub-bar) is re-read once.
                let reset = meter.report.as_ref().and_then(|r| r.entries.iter().filter_map(|e| e.window.resets_at).filter(|r| *r <= now).reduce(f64::max));
                let reset_due = reset.is_some() && reset != meter.reset_requested_for;
                if reset_due {
                    meter.reset_requested_for = reset;
                    reset_changed = true;
                }
                if due || reset_due {
                    providers.push(*provider);
                }
            }
            let mut jobs = Vec::new();
            let mut plan = |name: &'static str, interval: f64, wanted: bool| {
                if wanted && !state.running.contains(name) && (force || state.last_run.get(name).map(|t| now - t >= interval).unwrap_or(true)) {
                    jobs.push(name);
                }
            };
            let has = |p: Provider| enabled.contains(&p);
            let sync_enabled = state.settings.sync_enabled;
            plan("scan-claude", 300.0, has(Provider::Claude));
            plan("scan-codex", 300.0, has(Provider::Codex));
            plan("cursor-events", 900.0, has(Provider::Cursor));
            plan("codex-history", 1_800.0, has(Provider::Codex));
            // Other Codex sign-in folders (`.codex-*`), read on the same 3-minute cadence as the headline.
            plan("codex-homes", 180.0, has(Provider::Codex));
            plan("feed", 600.0, true);
            // Each changelog keeps its own 6-hour (30 minutes after a failure) schedule.
            plan("official-updates", 0.0, state.official_updates.any_due(&enabled, now));
            for job in jobs.iter().copied() {
                state.running.insert(job);
                state.last_run.insert(job, now);
            }
            state.peer_resume_pending = sync_enabled && (resume_peers || state.peer_resume_pending);
            if sync_enabled && state.plan_peer_poll(now, force) { jobs.push("peers"); }
            (providers, jobs)
        };
        let had_providers = !providers.is_empty();
        let had_jobs = !jobs.is_empty();
        for provider in providers {
            self.refresh_provider(provider);
        }
        for job in jobs {
            let engine = self.clone();
            let spawned = std::thread::Builder::new().name(job.into()).spawn(move || engine.run_job(job));
            if spawned.is_err() && job == "peers" {
                let mut state = self.lock();
                state.running.remove(job);
                state.peer_polls = PeerPollSchedule::default();
            }
        }
        self.write_snapshot_if_changed(false);
        let minute_bucket = (now / 60.0).floor() as i64;
        let minute_crossed = {
            let mut last = self.last_state_minute.lock().unwrap_or_else(|p| p.into_inner());
            if *last != Some(minute_bucket) {
                *last = Some(minute_bucket);
                true
            } else {
                false
            }
        };
        if force || resume_peers || claude_changed || cursor_changed || reset_changed || had_providers || had_jobs || minute_crossed {
            self.notify(Change::State);
        }
    }

    /// Stores a read's result: meter, account caches and burn history.
    fn apply_read(&self, provider: Provider, result: Result<UsageReport, ReadError>, epoch: Option<u64>) {
        let now = now_secs();
        let result = result.map(|mut report| { self.attach_native_calibration(provider, &mut report, epoch); report });
        Self::apply_read_to_state(&mut self.lock(), provider, result, now, epoch);
        self.save_burn(now);
    }

    fn save_burn(&self, now: f64) { self.save_histories(now, false); }

    /// Saves what the timed saves have not written yet. Called once, when the app quits.
    pub fn save_on_exit(&self) { self.save_histories(now_secs(), true); }

    fn save_histories(&self, now: f64, exiting: bool) {
        self.save_calibration();
        let mut writer = self.burn_writer.lock().unwrap_or_else(|p| p.into_inner());
        if !exiting && now - writer.last_attempt < 60.0 { return; }
        let history = self.lock().burn.clone();
        // The first save of a run also imports older persisted readings before the forecasting
        // cache prunes them.
        let archive_due = writer.archive_revision != Some(history.revision) && (exiting
            || writer.archive_attempt.map_or(true, |at| !(0.0..ARCHIVE_EVERY).contains(&(now - at))));
        if writer.revision == history.revision && !archive_due { return; }
        writer.last_attempt = now;
        if archive_due {
            writer.archive_attempt = Some(now);
            if crate::quota_archive::capture(&history, now_secs()).is_ok() { writer.archive_revision = Some(history.revision); }
        }
        if writer.revision != history.revision && history.save().is_ok() {
            writer.revision = history.revision;
        }
    }

    fn apply_read_to_state(state: &mut State, provider: Provider, result: Result<UsageReport, ReadError>, now: f64, epoch: Option<u64>) {
        let (result, calibration_current) = state.calibration_publication(provider, result, epoch);
        // Record the whole batch first: another sign-in's reset evidence can qualify the
        // headline as well. Receipt and observation times remain separate.
        let result = result.map(|mut report| {
            report.observed_at.get_or_insert(now);
            if provider == Provider::Codex { Arc::make_mut(&mut state.accounts).record(&report, now, None); }
            if provider == Provider::Claude && report.source_device.is_none() { Arc::make_mut(&mut state.claude_accounts).record(&report, now, None); }
            report
        });
        if provider == Provider::Claude && state.claude_logins.iter().any(|login| !login.headline && login.result.is_ok()) {
            let claude_accounts = Arc::make_mut(&mut state.claude_accounts);
            for login in state.claude_logins.make_mut().iter_mut().filter(|login| !login.headline) {
                if let Ok(report) = &mut login.result {
                    report.observed_at.get_or_insert(login.read_at);
                    claude_accounts.record(report, now, None);
                }
            }
        }
        state.adopt_peer_invalidations(now);
        let meter = state.meters.entry(provider).or_default();
        meter.refreshing = false;
        match result {
            Ok(report) => {
                let report = match provider {
                    Provider::Codex => state.accounts.qualify_report(report),
                    Provider::Claude => state.claude_accounts.qualify_report(report),
                    _ => report,
                };
                meter.report = Some(report.clone());
                meter.updated_at = report.observed_at;
                meter.error = if report.quota_unconfirmed {
                    Some("Quota is unconfirmed after conflicting reset evidence. Waiting for a newer API reading.".into())
                } else { report.source_unavailable.then(|| "The source device could not refresh this account. Showing its last known reading.".into()) };
                meter.fix = None;
                // Burn history independently refuses retained, remote and unconfirmed evidence.
                if report.source_device.is_none() && !report.source_unavailable && report.quota_source.is_none() && !report.quota_unconfirmed {
                    Arc::make_mut(&mut state.burn).record(provider, &report, now);
                }
                if calibration_current { state.record_calibration(provider, Some(&report), now); }
            }
            Err(error) => {
                if provider == Provider::Claude && error.owner_unverified {
                    meter.report = None;
                    meter.updated_at = None;
                }
                meter.error = Some(error.message);
                meter.fix = error.fix;
                if calibration_current { state.record_calibration(provider, None, now); }
            }
        }
        if provider == Provider::Codex { state.accounts.save(); }
        if provider == Provider::Claude {
            if state.claude_logins.iter().any(|login| !login.headline && login.result.is_ok()) {
                let claude_accounts = state.claude_accounts.clone();
                let mut burn_entries = Vec::new();
                for login in state.claude_logins.make_mut().iter_mut().filter(|login| !login.headline) {
                    if let Ok(report) = &mut login.result {
                        *report = claude_accounts.qualify_report(report.clone());
                        if report.source_device.is_none() && !report.source_unavailable && report.quota_source.is_none() && !report.quota_unconfirmed {
                            burn_entries.push(report.clone());
                        }
                    }
                }
                if !burn_entries.is_empty() {
                    let burn = Arc::make_mut(&mut state.burn);
                    for report in &burn_entries {
                        burn.record(Provider::Claude, report, now);
                    }
                }
            }
            state.claude_accounts.save();
        }
    }

    pub fn refresh_provider(self: &Arc<Self>, provider: Provider) {
        {
            let mut state = self.lock();
            let meter = state.meters.entry(provider).or_default();
            if meter.refreshing {
                return;
            }
            meter.refreshing = true;
            meter.last_attempt = Some(now_secs());
        }
        self.notify(Change::State);
        let engine = self.clone();
        std::thread::spawn(move || {
            engine.refresh_read(provider);
            engine.notify(Change::State);
            engine.write_snapshot_if_changed(false);
        });
    }

    /// GUI and --snapshot publish through the same account guard. --check has no cache side effects.
    fn refresh_read(&self, provider: Provider) {
        let started = now_secs();
        if provider == Provider::Cursor { return self.refresh_cursor(started); }
        if provider == Provider::Antigravity { return self.refresh_antigravity(started); }
        let epoch = self.lock().calibration_epoch(provider);
        let result = catch_unwind(AssertUnwindSafe(|| self.read_provider(provider)));
        match result {
            Ok(result) if provider != Provider::Claude => self.apply_read(provider, result, Some(epoch)),
            Ok(_) => {}, // Claude publishes its whole account batch under its generation guard.
            Err(_) => self.apply_read(provider, Err(ReadError::failed(provider.name())), Some(epoch)),
        }
    }

    fn poll_cursor_db_context(&self) -> bool {
        let now = now_secs();
        let files = stat_cursor_db_files();
        if let Some(files) = &files {
            let state_has_identity = self.lock().cursor_quota_identity.is_some();
            let cache = self.cursor_db_cache.lock().unwrap_or_else(|p| p.into_inner());
            if let Some(stamp) = cache.as_ref() {
                let unexpired = !stamp.has_identity || stamp.expires_at.map_or(true, |exp| exp > now);
                if &stamp.files == files && stamp.has_identity == state_has_identity && unexpired {
                    return false;
                }
            }
        }
        let ticket = self.cursor_ticket.fetch_add(1, Ordering::Relaxed);
        let at = now_secs();
        let session = crate::cursor::Session::load();
        let expires_at = session.as_ref().ok().and_then(|s| s.expires_at);
        let identity = session.as_ref().ok().map(|s| s.quota_identity());
        let has_identity = identity.is_some();
        let cacheable = match &session {
            Ok(_) => true,
            Err(err) => err.login_expired || err.message.contains("not signed in")
                || files.as_ref().is_some_and(|f| f[0] == DbFileStamp::Missing),
        };
        drop(session);
        let changed = self.lock().observe_cursor_identity(identity, at, ticket);
        if let Some(files) = files {
            let mut cache = self.cursor_db_cache.lock().unwrap_or_else(|p| p.into_inner());
            *cache = cacheable.then_some(CursorDbStamp { files, has_identity, expires_at });
        }
        changed
    }

    #[cfg(test)]
    fn poll_cursor_context(&self, load: impl FnOnce() -> Result<crate::cursor::Session, ReadError>) -> bool {
        let ticket = self.cursor_ticket.fetch_add(1, Ordering::Relaxed);
        let at = now_secs();
        let identity = load().ok().map(|session| session.quota_identity());
        self.lock().observe_cursor_identity(identity, at, ticket)
    }

    fn refresh_cursor(&self, started: f64) {
        let attempt = self.cursor_ticket.fetch_add(1, Ordering::Relaxed);
        let session = crate::cursor::Session::load();
        let (generation, epoch) = {
            let mut state = self.lock();
            if state.cursor_attempt > attempt { return; }
            let identity = session.as_ref().ok().map(|s| s.quota_identity());
            state.observe_cursor_identity(identity.clone(), started, attempt);
            if state.cursor_quota_identity != identity {
                state.meters.entry(Provider::Cursor).or_default().refreshing = false;
                return;
            }
            state.cursor_attempt = attempt;
            let meter = state.meters.entry(Provider::Cursor).or_default();
            meter.refreshing = true;
            meter.last_attempt = Some(started);
            (state.cursor_quota_generation, state.calibration_epoch(Provider::Cursor))
        };
        self.notify(Change::State);
        let mut collector = self.calibration_runtime.cursor.lock().unwrap_or_else(|p| p.into_inner());
        let mut candidate = if collector.0 == epoch { collector.1.clone() } else { Default::default() };
        let paused = !self.calibration_runtime.live.load(Ordering::Relaxed)
            || self.lock().settings.calibration_paused.contains(&Provider::Cursor);
        let result = match &session {
            Ok(session) => catch_unwind(AssertUnwindSafe(|| if paused { crate::cursor::read_owned_usage(session) }
                else { crate::cursor::read_owned_calibration(session, &mut candidate) }))
                .unwrap_or_else(|_| Err(ReadError::failed("Cursor"))),
            Err(error) => Err(error.clone()),
        };
        let context = CursorPublication { attempt, generation, session: session.ok() };
        let accepted = self.publish_local_quota(Provider::Cursor, result, started, Some(epoch), Some(&context),
            |base, update| base.prepare(&crate::quota_accounts::path(), Some(update)),
            crate::cursor::Session::load_for_publication);
        if accepted && !paused { *collector = (epoch, candidate); } else { collector.1.invalidate(); }
        drop(collector);
        self.save_burn(now_secs());
    }

    fn refresh_antigravity(&self, started: f64) {
        let mut collector = self.calibration_runtime.antigravity.lock().unwrap_or_else(|p| p.into_inner());
        let (epoch, paused) = {
            let state = self.lock();
            (state.calibration_epoch(Provider::Antigravity), !self.calibration_runtime.live.load(Ordering::Relaxed)
                || state.settings.calibration_paused.contains(&Provider::Antigravity))
        };
        let mut candidate = if collector.0 == epoch { collector.1.clone() } else { Default::default() };
        let mut result = catch_unwind(AssertUnwindSafe(|| if paused { crate::antigravity::read_usage() }
            else { crate::antigravity::read_calibration(&mut candidate) }))
            .unwrap_or_else(|_| Err(ReadError::failed("Antigravity")));
        if let Ok(report) = &mut result { report.observed_at.get_or_insert(now_secs()); }
        let accepted = self.publish_local_quota(Provider::Antigravity, result, started, Some(epoch), None,
            |base, update| base.prepare(&crate::quota_accounts::path(), Some(update)), || unreachable!());
        if accepted && !paused { *collector = (epoch, candidate); } else { collector.1.invalidate(); }
        drop(collector);
        self.save_burn(now_secs());
    }

    /// Serialize same-process writers without blocking view or HTTP state access. Prepare
    /// under the OS file lock, then compare the cursor context and cache revision before
    /// the final fail-fast credential check and atomic replacement.
    fn publish_local_quota(&self, provider: Provider, result: Result<UsageReport, ReadError>, checked_at: f64,
        epoch: Option<u64>, mut cursor: Option<&CursorPublication>,
        prepare: impl Fn(&QuotaAccounts, &QuotaUpdate) -> Result<PreparedQuotaAccounts, String>,
        load_cursor: impl Fn() -> Result<crate::cursor::Session, ReadError>) -> bool {
        let _writer = self.quota_writer.lock().unwrap_or_else(|p| p.into_inner());
        let mut result = Some(validate_owned_report(provider, result));
        let attempted = cursor.and_then(|context| context.session.as_ref()).map(|session| session.quota_identity());
        let mut update = result.as_ref().and_then(|value| value.as_ref().ok())
            .and_then(|report| Observation::from_report(provider, report)).map(QuotaUpdate::Observed)
            .unwrap_or(QuotaUpdate::Unavailable { provider, identity: attempted.clone(), checked_at });
        loop {
            let (base, revision) = {
                let state = self.lock();
                (state.quota_accounts.clone(), state.quota_accounts_revision)
            };
            let mut candidate = base.as_ref().clone();
            update.apply(&mut candidate);
            let mut prepared = prepare(&base, &update);
            let mut state = self.lock();
            if let Some(context) = cursor {
                if state.cursor_attempt != context.attempt { return false; }
                if state.cursor_quota_generation != context.generation {
                    state.meters.entry(provider).or_default().refreshing = false;
                    return false;
                }
            }
            if state.quota_accounts_revision != revision { continue; }
            if let Some(context) = cursor {
                let ticket = self.cursor_ticket.fetch_add(1, Ordering::Relaxed);
                let current = load_cursor();
                if !context.accepts(&current) {
                    let current = current.ok().map(|session| session.quota_identity());
                    let identity = current.as_ref().and(attempted.clone());
                    state.observe_cursor_identity(current, checked_at, ticket);
                    state.invalidate_calibration(provider);
                    state.apply_quota_meter(provider, Err(crate::cursor::login_changed()), checked_at, false);
                    state.meters.entry(provider).or_default().last_attempt = None;
                    update = QuotaUpdate::Unavailable { provider, identity, checked_at };
                    state.apply_quota_availability(&update);
                    // Only availability may be saved after rejection. The prepared success is dropped.
                    cursor = None;
                    result = None;
                    continue;
                }
                state.cursor_context_ticket = ticket;
            }
            let saved = match &mut prepared {
                Ok(prepared) => prepared.commit(),
                Err(warning) => Err(warning.clone()),
            };
            state.accept_quota_cache(saved, candidate);
            let Some(result) = result else { return false; };
            let (result, calibration_current) = state.calibration_publication(provider, result, epoch);
            let expected = result.as_ref().ok().cloned();
            state.apply_ordered_quota_meter(provider, result, &update, checked_at, calibration_current);
            return calibration_current && expected.is_some()
                && state.meters.get(&provider).is_some_and(|meter| meter.error.is_none() && meter.report == expected);
        }
    }

    /// Reads one provider using its existing sign-in.
    pub fn read_provider(&self, provider: Provider) -> Result<UsageReport, ReadError> {
        match provider {
            Provider::Codex => crate::codex::read_limits(),
            Provider::Cursor => crate::cursor::read_usage(),
            Provider::Antigravity => crate::antigravity::read_usage(),
            Provider::Claude => self.read_claude(),
        }
    }

    fn claude_context(&self) -> crate::claude::AccountContext {
        let (extra, pinned) = {
            let state = self.lock();
            (state.settings.claude_config_dirs.clone(), state.settings.claude_primary.clone())
        };
        crate::claude::AccountContext::load(&extra, pinned.as_deref())
    }

    fn capture_claude_context(&self, load: impl FnOnce() -> crate::claude::AccountContext) -> (u64, crate::claude::AccountContext) {
        // Assign before reading files so a slow capture cannot overwrite a newer observation.
        let ticket = self.claude_ticket.fetch_add(1, Ordering::Relaxed);
        (ticket, load())
    }

    /// Every caller shares one reader. Selection changes queue one retry rather than allowing an
    /// old request to publish quota under the new account or launch concurrent provider reads.
    fn read_claude(&self) -> Result<UsageReport, ReadError> {
        self.read_claude_with(|| self.claude_context(), |context| self.read_claude_batch(context))
    }

    fn read_claude_with(&self, load: impl Fn() -> crate::claude::AccountContext,
                        read: impl Fn(&crate::claude::AccountContext) -> ClaudeRead) -> Result<UsageReport, ReadError> {
        let _reader = self.claude_reader.lock().unwrap_or_else(|p| p.into_inner());
        for _ in 0..2 {
            let capture = self.capture_claude_context(&load);
            let (context, generation, epoch) = {
                let mut state = self.lock();
                state.observe_claude_capture(capture);
                let context = state.claude_context.clone().expect("Claude capture observed");
                let generation = state.begin_claude_read(context.as_ref().clone(), now_secs());
                (context, generation, state.calibration_epoch(Provider::Claude))
            };
            self.notify(Change::State);
            let mut batch = catch_unwind(AssertUnwindSafe(|| read(&context))).unwrap_or_else(|_| ClaudeRead {
                result: Err(ReadError::failed("Claude")), logins: vec![], basis: "Claude usage read failed".into(),
                setup: context.desktop.clone().filter(|_| !context.linked()).map(|uuid| (uuid, None)),
            });
            if let Ok(report) = &mut batch.result { self.attach_native_calibration(Provider::Claude, report, Some(epoch)); }
            let capture = self.capture_claude_context(&load);
            let (committed, result) = {
                let mut state = self.lock();
                state.observe_claude_capture(capture);
                if let Some(current) = state.claude_context.as_deref() { batch.discard_revised_profiles(&context, current); }
                let (result, _) = state.calibration_publication(Provider::Claude, batch.result.clone(), Some(epoch));
                (Self::commit_claude_read(&mut state, &context, generation, batch, now_secs(), Some(epoch)), result)
            };
            if committed {
                self.save_burn(now_secs());
                return result;
            }
            self.notify(Change::State);
        }
        self.lock().meters.entry(Provider::Claude).or_default().refreshing = false;
        self.notify(Change::State);
        Err(ReadError::new("Claude Code's selected account changed while reading usage."))
    }

    fn read_claude_batch(&self, context: &crate::claude::AccountContext) -> ClaudeRead {
        let results = crate::claude::read_profiles(context, |index| crate::claude::read_profile(context, index));
        let now = now_secs();
        let rows = results.into_iter().map(|(index, result)| {
            let (login, expected) = context.logins[index].clone();
            let (identity, result) = match result {
                Ok((report, identity)) => (Some(identity), Ok(report)),
                Err(error) => (expected, Err(error)),
            };
            let read_at = result.as_ref().ok().and_then(|report| report.observed_at).unwrap_or(now);
            ClaudeLogin { login, identity, read_at, result, headline: false }
        }).collect();
        let peer = context.desktop.as_deref().and_then(|uuid| self.lock().claude_accounts.peer_reading(uuid));
        ClaudeRead::assemble(context, rows, peer)
    }

    fn commit_claude_read(state: &mut State, context: &crate::claude::AccountContext, generation: u64, batch: ClaudeRead, now: f64, epoch: Option<u64>) -> bool {
        if state.claude_selection_generation != generation || !state.claude_context.as_ref().is_some_and(|current| current.same_selection(context))
            || !batch.identities_match(context) { return false; }
        state.claude_basis = Some(batch.basis);
        state.claude_desktop_setup = batch.setup;
        state.claude_logins = batch.logins.into();
        Self::apply_read_to_state(state, Provider::Claude, batch.result, now, epoch);
        true
    }

    /// Opens Claude Code for the Desktop account identified when the setup button was rendered.
    pub fn set_up_desktop_login(self: &Arc<Self>, generation: &str) {
        let capture = self.capture_claude_context(|| self.claude_context());
        let Some(generation) = generation.parse::<u64>().ok() else { return };
        let setup = {
            let mut state = self.lock();
            state.observe_claude_capture(capture);
            if state.claude_generation != generation { return; }
            state.claude_desktop_setup.clone()
        };
        let Some((uuid, email)) = setup else { return };
        let folder = crate::claude::setup_folder(&crate::util::home(), email.as_deref(), &uuid, |p| p.exists());
        let login = crate::claude::Login { dir: folder, custom: true };
        let engine = self.clone();
        std::thread::spawn(move || {
            let selected = |state: &State| state.claude_generation == generation
                && state.claude_desktop_setup.as_ref().is_some_and(|(current, _)| *current == uuid);
            let current = || {
                let capture = engine.capture_claude_context(|| engine.claude_context());
                let mut state = engine.lock();
                state.observe_claude_capture(capture);
                selected(&state)
            };
            if let Some(Err(error)) = engine.run_claude_sign_in(&login, || current() && !login.dir.exists()) {
                let capture = engine.capture_claude_context(|| engine.claude_context());
                {
                    let mut state = engine.lock();
                    state.observe_claude_capture(capture);
                    if selected(&state) {
                        state.meters.entry(Provider::Claude).or_default().error = Some(error.message);
                    }
                }
                engine.notify(Change::State);
            }
        });
    }

    fn run_claude_sign_in(&self, login: &crate::claude::Login, current: impl Fn() -> bool) -> Option<Result<(), ReadError>> {
        if !current() { return None; }
        {
            let mut state = self.lock();
            if state.renewing.is_some() { return None; }
            state.renewing = Some(login.dir.clone());
        }
        self.notify(Change::State);
        let result = catch_unwind(AssertUnwindSafe(|| crate::claude::open_sign_in(login, current)))
            .unwrap_or_else(|_| Err(ReadError::new("Could not open Claude Code sign-in.")));
        self.lock().renewing = None;
        self.notify(Change::State);
        Some(result)
    }

    /// Opens the exact profile shown by the button. Its generation travels with the rendered row.
    pub fn renew_login(self: &Arc<Self>, dir: &str, generation: &str) {
        let capture = self.capture_claude_context(|| self.claude_context());
        let target = {
            let mut state = self.lock();
            state.observe_claude_capture(capture);
            state.claude_renewal_target(Some(dir), generation)
        };
        let Some(target) = target else { return };
        let engine = self.clone();
        std::thread::spawn(move || {
            let load = || engine.claude_context();
            let result = engine.renew_target_with(&target, load, |target| {
                engine.run_claude_sign_in(&target.login, || engine.renewal_target_current(target, &load))
            });
            if matches!(result, Some(Err(_))) { engine.notify(Change::State); }
            // Opening the console says nothing about credentials. The normal observer reads
            // again only when the profile files change or its next scheduled refresh is due.
        });
    }

    fn renewal_target_current(&self, target: &ClaudeRenewalTarget, load: impl FnOnce() -> crate::claude::AccountContext) -> bool {
        let capture = self.capture_claude_context(load);
        let mut state = self.lock();
        state.observe_claude_capture(capture);
        state.claude_renewal_target_current(target)
    }

    fn renew_target_with(&self, target: &ClaudeRenewalTarget, load: impl Fn() -> crate::claude::AccountContext,
        renew: impl FnOnce(&ClaudeRenewalTarget) -> Option<Result<(), ReadError>>,
    ) -> Option<Result<(), ReadError>> {
        if !self.renewal_target_current(target, &load) { return None; }
        let result = renew(target)?;
        let capture = self.capture_claude_context(&load);
        let mut state = self.lock();
        state.observe_claude_capture(capture);
        if !state.claude_renewal_target_current(target) { return None; }
        if let Err(error) = &result { state.apply_claude_renewal_error(target, error.clone()); }
        Some(result)
    }

    /// The panel can check every enabled changelog ahead of the usual schedule.
    pub fn refresh_updates(self: &Arc<Self>) {
        Arc::make_mut(&mut self.lock().official_updates).forced = true;
        self.tick(false);
    }

    /// The one-click remedy shown with a provider's error.
    pub fn perform_fix(self: &Arc<Self>, provider: Provider) {
        let fix = self.lock().meters.get(&provider).and_then(|m| m.fix.clone());
        let engine = self.clone();
        match fix {
            // Claude needs the folder and generation captured by the rendered sign-in action.
            Some(Fix::RenewClaude) => {}
            Some(Fix::OpenApp(name)) => {
                let base = crate::util::local_app_data().join("Programs");
                let exe = match name.as_str() {
                    "Cursor" => base.join("cursor").join("Cursor.exe"),
                    _ => base.join("Antigravity").join("Antigravity.exe"),
                };
                if exe.is_file() {
                    crate::win::shell_open(&exe.to_string_lossy());
                }
                std::thread::spawn(move || {
                    // Give the app time to start its services before reading again.
                    std::thread::sleep(std::time::Duration::from_secs(8));
                    engine.refresh_provider(provider);
                });
            }
            None => self.refresh_provider(provider),
        }
    }

    fn run_job(self: Arc<Self>, job: &'static str) {
        let before_activity = self.lock().activity_version;
        {
            let _running = RunningGuard { engine: &self, job };
            if catch_unwind(AssertUnwindSafe(|| self.job_body(job))).is_err() {
                crate::util::log(&format!("job {job} panicked"));
            }
        }
        if self.lock().activity_version != before_activity {
            self.notify(Change::Activity);
        }
        self.notify(Change::State);
        self.write_snapshot_if_changed(false);
    }

    fn job_body(&self, job: &'static str) {
        match job {
            "scan-claude" | "scan-codex" => {
                let source = if job == "scan-claude" { Source::Claude } else { Source::Codex };
                self.notify(Change::State);
                let claude_dirs = self.lock().settings.claude_config_dirs.clone();
                let (ledger, stats) = Scanner::new(source, true, &claude_dirs).scan();
                self.lock().apply_log_scan(source, ledger, stats);
            }
            "cursor-events" => {
                if self.lock().activity_errors.contains_key("cursor-storage") { return; }
                let session=match crate::cursor::Session::load() {
                    Ok(session)=>session,Err(error)=>{self.lock().activity_errors.insert("cursor",error.message);return;}
                };
                let prior_accounts=self.lock().cursor_activity_accounts.clone();
                let baseline=self.lock().cursor_persistence_baseline.clone();
                let since=prior_accounts.refresh_start(&session.subject,now_secs());
                let keyer=crate::util::DayKeyer::default(); let context=keyer.context();
                let read=match crate::cursor::read_owned_activity(session,since,CURSOR_PAGES,keyer) {
                    Ok(read)=>read,Err(error)=>{self.lock().activity_errors.insert("cursor",error.message);return;}
                };
                if let Err(error)=read.validate_publication() {self.lock().activity_errors.insert("cursor",error.message);return;}
                let mut candidate=prior_accounts.applying(&read,context);
                if !candidate.valid() {self.lock().activity_errors.insert("cursor","Invalid Cursor account history; previous totals kept".into());return;}
                let saved=match commit_cursor_accounts_at(&cursor_accounts_path(),&candidate,&baseline,||read.validate_publication()) {
                    Ok(saved)=>saved,Err(error)=>{self.lock().activity_errors.insert("cursor",error.message);return;}
                };
                let mut state=self.lock();
                match saved {
                    Ok(mut merged) => {
                        merged.last_selected_subject = Some(read.subject.clone());
                        let shared = Arc::new(merged);
                        let account = &shared.accounts[&read.subject];
                        state.cursor = Arc::new(account.ledger.clone());
                        state.cursor_fetched_through = account.fetched_through;
                        state.cursor_covered_since = account.covered_since;
                        state.cursor_day_coverage = account.day_coverage.clone();
                        state.cursor_persistence_baseline = shared.clone();
                        state.cursor_activity_accounts = shared;
                        state.activity_version += 1;
                        state.activity_errors.remove("cursor");
                    }
                    Err(error) => {
                        // Preserve divergence from `cursor_persistence_baseline` when save fails.
                        candidate.last_selected_subject = Some(read.subject.clone());
                        let account = candidate.accounts[&read.subject].clone();
                        state.cursor = Arc::new(account.ledger);
                        state.cursor_fetched_through = account.fetched_through;
                        state.cursor_covered_since = account.covered_since;
                        state.cursor_day_coverage = account.day_coverage;
                        state.cursor_activity_accounts = Arc::new(candidate);
                        state.activity_version += 1;
                        state.activity_errors.insert("cursor", error);
                    }
                }
            }
            "codex-history" => {
                let result = crate::codex::read_token_usage();
                let extra = crate::codex::read_extra_token_usage();
                let mut state = self.lock();
                let mut changed = state.apply_codex_history(result, now_secs());
                if !extra.is_empty() {
                    let accounts = Arc::make_mut(&mut state.accounts);
                    for (usage, email, kind) in extra {
                        accounts.record_token_usage(usage, &email, kind.as_deref(), now_secs());
                        changed = true;
                    }
                }
                if changed { state.accounts.save(); }
            }
            "codex-homes" => {
                let reports = crate::codex::read_extra_limits();
                if reports.is_empty() { return; }
                let mut state = self.lock();
                if state.apply_extra_codex(reports, now_secs()) { state.accounts.save(); }
            }
            "feed" => {
                let now = now_secs();
                match crate::promo::fetch_feed(now) {
                    Ok(result) => {
                        crate::universal_reset::save_cached_resets(&result.universal_resets);
                        self.lock().feed = result.promotions;
                        self.apply_universal_resets(result.universal_resets);
                    }
                    Err(_) => {
                        let cached = crate::universal_reset::load_cached_resets(now);
                        self.apply_universal_resets(cached);
                    }
                }
            }
            "official-updates" => {
                let due = {
                    let mut state = self.lock();
                    let enabled = state.enabled();
                    Arc::make_mut(&mut state.official_updates).begin(&enabled, now_secs())
                };
                if due.is_empty() { return; }
                self.notify(Change::State);
                for source in due {
                    let result = crate::official_updates::fetch(source, now_secs());
                    Arc::make_mut(&mut self.lock().official_updates).finish(source, result, now_secs());
                }
                let updates = self.lock().official_updates.clone();
                updates.save();
            }
            "peers" => self.poll_peers(),
            _ => {}
        }
    }

    /// Gives each meter its provider's newest universal reset. A reset newer than a visible
    /// meter's last read re-reads it now; until a read lands the meter shows the reset.
    /// A fresh announcement for a visible provider also queues one notification (`take_alerts`).
    pub fn apply_universal_resets(&self, resets: Vec<UniversalReset>) {
        let mut to_refresh = Vec::new();
        {
            let mut state = self.lock();
            state.universal_resets = resets.clone();
            let enabled = state.enabled();
            let mut sent = std::mem::take(&mut state.alerts_sent);
            let alerts = ResetAlert::due(&resets, &enabled, &mut sent, now_secs());
            if !alerts.is_empty() {
                crate::universal_reset::save_alerts_sent(&sent);
                if state.settings.reset_alerts {
                    state.pending_alerts.extend(alerts);
                }
            }
            state.alerts_sent = sent;
            for provider in [Provider::Claude, Provider::Codex] {
                let latest = latest_universal_reset(&resets, provider).cloned();
                // Saved logins read before it refilled too, not only the signed-in one.
                let now = now_secs();
                let cache_arc = if provider == Provider::Codex { &mut state.accounts } else { &mut state.claude_accounts };
                let cache = Arc::make_mut(cache_arc);
                if cache.apply_announced_reset(latest.clone(), now) {
                    cache.save();
                }
                let meter = state.meters.entry(provider).or_default();
                if latest != meter.universal_reset {
                    meter.universal_reset = latest;
                    if enabled.contains(&provider) && meter.awaits_universal_reset() {
                        to_refresh.push(provider);
                    }
                    state.invalidate_calibration(provider);
                }
            }
        }
        for provider in to_refresh {
            let _ = self.read_provider(provider);
        }
        self.write_snapshot_if_changed(false);
        self.notify(Change::State);
    }

    /// Notifications queued since the last call, for the shell to show.
    pub fn take_alerts(&self) -> Vec<ResetAlert> {
        std::mem::take(&mut self.lock().pending_alerts)
    }

    /// Accept an authenticated poll result and expire published capacity immediately when its
    /// ordered metadata invalidates an owned reading. No provider request or raw quota is copied.
    /// Returns `(snapshot_changed, status_changed)`.
    fn accept_polled_peer(&self, address: std::net::Ipv4Addr, peer: Peer, now: f64) -> (bool, bool) {
        let (invalidation_changed, snapshot_changed, status_changed) = {
            let mut state = self.lock();
            let prev_addr = state.sync.address_devices.insert(address, peer.device_id.clone());
            let addr_changed = prev_addr.as_deref() != Some(peer.device_id.as_str());
            let replay = state.peers.get(&peer.device_id).is_some_and(|old|
                old.generated_at <= old.fetched_at.min(peer.fetched_at) + 1.0 && peer.generated_at < old.generated_at);
            let error: Option<String> = replay.then(|| "Peer returned an older snapshot".into());
            let contact_changed = match state.sync.contacts.get(&peer.device_id) {
                None => true,
                Some(prev) => prev.error != error || now - prev.received_at > sync::STALE_AFTER,
            };
            state.sync.contacts.insert(peer.device_id.clone(), SessionContact { received_at: now, error });
            let (invalidation_changed, snapshot_changed) = state.accept_peer_checked(peer, now);
            (invalidation_changed, snapshot_changed, addr_changed || contact_changed || invalidation_changed)
        };
        if invalidation_changed {
            let mut cache = self.snapshot.lock().unwrap_or_else(|p| p.into_inner());
            cache.built_at = 0.0;
            cache.last_write = 0.0;
            cache.document = None;
        }
        (snapshot_changed, status_changed)
    }

    fn poll_peers(&self) {
        let Some(token) = sync::read_token() else {
            self.lock().peer_token_unavailable();
            return;
        };
        let (own, own_id) = {
            let state = self.lock();
            (state.sync.address.as_ref().and_then(|a| a.parse().ok()), state.device_id.clone())
        };
        let own = own.or_else(sync::local_address);
        let (addresses, discovered) = sync::peer_addresses(own);
        let due = self.lock().peer_polls.select(&addresses, discovered);
        let peers = sync::poll(&due, &token, &own_id);
        let now = now_secs();
        let mut any_snapshot_changed = false;
        let mut any_status_changed = false;
        for (address, result) in peers {
            match result {
                sync::PeerResult::Ok(peer) => {
                    let (snap_changed, status_changed) = self.accept_polled_peer(address, peer, now);
                    self.lock().peer_polls.finish(address, None);
                    any_snapshot_changed |= snap_changed;
                    any_status_changed |= status_changed;
                }
                failure => {
                    let message = match failure {
                        sync::PeerResult::Refused => "Peer refused the snapshot or returned an invalid document",
                        _ => "Peer unreachable",
                    };
                    let mut state = self.lock();
                    state.peer_polls.finish(address, Some(message));
                    if let Some(id) = state.sync.address_devices.get(&address).cloned() {
                        if let Some(contact) = state.sync.contacts.get_mut(&id) {
                            if contact.error.as_deref() != Some(message) {
                                contact.error = Some(message.into());
                                any_status_changed = true;
                            }
                        }
                    }
                }
            }
        }
        let retained = {
            let mut state = self.lock();
            let next_missing = addresses.iter().filter(|address| !state.sync.address_devices.contains_key(address)).count();
            if state.sync.missing_sources != next_missing {
                state.sync.missing_sources = next_missing;
                any_status_changed = true;
            }
            state.sync.last_poll = Some(now);
            let next_error = state.peer_polls.error();
            if state.sync.poll_error != next_error {
                state.sync.poll_error = next_error;
                any_status_changed = true;
            }
            let to_save = any_snapshot_changed.then(|| state.peers.values().cloned().collect::<Vec<_>>());
            if !any_snapshot_changed && any_status_changed {
                state.activity_version += 1;
            }
            to_save
        };
        // Skip disk write when polled peer snapshots are unchanged; retry-only failures also skip rewriting.
        if let Some(retained) = retained {
            let result = sync::save_history(retained.iter().map(|peer| peer.as_ref()));
            let mut state = self.lock();
            state.peer_polls.record_archive(result);
            state.sync.poll_error = state.peer_polls.error();
            state.activity_version += 1;
        }
    }

    /// Serialized publication shared by HTTP responses, rebuilt at most every 30 seconds.
    pub fn snapshot_document(&self) -> Arc<[u8]> {
        let now = now_secs();
        {
            let cache = self.snapshot.lock().unwrap_or_else(|p| p.into_inner());
            if let Some(document) = &cache.document {
                if now - cache.built_at < SNAPSHOT_TTL {
                    return document.clone();
                }
            }
        }
        let body = self.state_copy().snapshot_body(now);
        let document: Arc<[u8]> = serde_json::to_vec(&snapshot::Document { body }.with_timestamp(now))
            .expect("snapshot values serialize to JSON").into();
        let mut cache = self.snapshot.lock().unwrap_or_else(|p| p.into_inner());
        cache.built_at = now;
        cache.document = Some(document.clone());
        document
    }

    fn serve_forever(self: Arc<Self>) {
        let mut confirmed_address = None;
        loop {
            let enabled = self.lock().settings.sync_enabled;
            if !enabled {
                confirmed_address = None;
                std::thread::sleep(std::time::Duration::from_secs(30));
                continue;
            }
            let address = confirmed_address.take().or_else(sync::local_address);
            {
                let mut state = self.lock();
                state.sync.address = address.map(|a| a.to_string());
                state.sync.listening = false;
                state.sync.error = match (&address, sync::read_token()) {
                    (None, _) => Some("Tailscale is not connected.".into()),
                    (_, None) => Some("Missing or invalid 32-byte hex sync token in %USERPROFILE%\\.ai-meter\\sync-token.".into()),
                    _ => None,
                };
            }
            let (Some(address), Some(_)) = (address, sync::read_token()) else {
                self.notify(Change::State);
                std::thread::sleep(std::time::Duration::from_secs(60));
                continue;
            };
            self.lock().sync.listening = true;
            self.notify(Change::State);
            let engine = self.clone();
            let snapshot = move || engine.snapshot_document();
            let identity = {
                let state = self.lock();
                snapshot::device(&state.device_id, &state.device_name)
            };
            let device = move || identity.clone();
            let engine = self.clone();
            let keep_going = move || engine.sync_enabled.load(Ordering::Acquire);
            let result = sync::serve(address, &snapshot, &device, &keep_going);
            {
                let mut state = self.lock();
                state.sync.listening = false;
                match result {
                    Ok(sync::ServeExit::AddressChanged(next)) => confirmed_address = Some(next),
                    Ok(sync::ServeExit::Disabled) => {},
                    Err(error) => state.sync.error = Some(error),
                }
            }
            self.notify(Change::State);
            if confirmed_address.is_none() {
                std::thread::sleep(std::time::Duration::from_secs(5));
            }
        }
    }

    /// Writes `ai-meter.json` at most every 30 seconds, and only when something other than the
    /// timestamp changed. Nothing read yet: the previous file is kept.
    pub fn write_snapshot_if_changed(&self, force: bool) {
        let now = now_secs();
        {
            let cache = self.snapshot.lock().unwrap_or_else(|p| p.into_inner());
            if !force && now - cache.last_write < SNAPSHOT_TTL {
                return;
            }
        }
        let state = self.state_copy();
        if !force && state.meters.values().all(|m| m.updated_at.is_none() && m.error.is_none()) {
            return;
        }
        let body = state.snapshot_body(now);
        let body_hash = sync::value_fingerprint(&body);
        {
            let mut cache = self.snapshot.lock().unwrap_or_else(|p| p.into_inner());
            if !force && cache.last_written_hash == Some(body_hash) {
                cache.last_write = now;
                return;
            }
            cache.last_written_hash = Some(body_hash);
            cache.last_write = now;
        }
        let _ = snapshot::write(&snapshot::Document { body }.with_timestamp(now));
    }

    pub fn update_settings(&self, change: impl FnOnce(&mut Settings)) {
        {
            let mut state = self.lock();
            change(&mut state.settings);
            self.sync_enabled.store(state.settings.sync_enabled, Ordering::Release);
            state.settings.save();
        }
        self.notify(Change::State);
    }

    /// Resolve opaque action tokens against the current local account rows while
    /// holding the same lock used to update preferences. Never accept a caller's identity.
    pub fn set_account_category(&self, token: &str, category: crate::settings::AccountCategory) -> Result<(), String> {
        let mut state = self.lock();
        let key = crate::view::resolve_planning_token(&state, token, now_secs())
            .ok_or("This account is no longer available for category changes.")?;
        let mut settings = state.settings.clone();
        settings.account_categories.insert(key, category);
        settings.save_checked().map_err(|_| "Could not save the account category.")?;
        state.settings = settings;
        drop(state);
        self.notify(Change::State);
        Ok(())
    }

    /// Synchronous refresh of everything (CLI `--snapshot`): limits, logs, history, feed, peers.
    pub fn refresh_blocking(self: &Arc<Self>, include_peers: bool) {
        let enabled = self.lock().enabled();
        std::thread::scope(|scope| {
            for provider in enabled.iter().copied() {
                let engine = self.clone();
                scope.spawn(move || {
                    engine.refresh_read(provider);
                });
            }
            let mut jobs = vec!["feed"];
            if enabled.contains(&Provider::Claude) {
                jobs.push("scan-claude");
            }
            if enabled.contains(&Provider::Codex) {
                jobs.push("scan-codex");
                jobs.push("codex-history");
            }
            if enabled.contains(&Provider::Cursor) {
                jobs.push("cursor-events");
            }
            if include_peers && self.lock().plan_peer_poll(now_secs(), true) {
                jobs.push("peers");
            }
            for job in jobs {
                let engine = self.clone();
                scope.spawn(move || engine.run_job(job));
            }
        });
        self.save_burn(now_secs() + 3_600.0);
    }
}

#[cfg(test)]
pub fn test_state() -> State {
    let mut settings = Settings::default();
    settings.enabled = Some(vec![Provider::Claude]);
    let cursor_accounts: Arc<crate::cursor::ActivityAccounts> = Arc::new(Default::default());
    State {
        settings,
        device_id: "SELF".into(),
        device_name: "pc".into(),
        meters: BTreeMap::new(),
        accounts: Arc::new(AccountCache::default()),
        claude_accounts: Arc::new(AccountCache::default()),
        quota_accounts: Arc::new(QuotaAccounts::default()),
        quota_accounts_warning: None,
        quota_accounts_revision: 0,
        cursor_quota_identity: None,
        cursor_quota_generation: 0,
        cursor_context_ticket: 0,
        cursor_attempt: 0,
        claude_log: Arc::new(Ledger::default()),
        codex_log: Arc::new(Ledger::default()),
        cursor: Arc::new(Ledger::default()),
        cursor_unowned:Arc::new(Ledger::default()),
        cursor_persistence_baseline: cursor_accounts.clone(),
        cursor_activity_accounts: cursor_accounts,
        cursor_fetched_through: None,
        cursor_covered_since: None,
        cursor_day_coverage: None,
        burn: Arc::new(BurnHistory::default()),
        calibration: Arc::new(Default::default()), calibration_epochs: BTreeMap::new(), calibration_revision: 0, calibration_storage_error: None, telemetry_error: None,
        scan_stats: BTreeMap::new(),
        activity_errors: BTreeMap::new(),
        running: BTreeSet::new(),
        last_run: BTreeMap::new(),
        feed: vec![],
        universal_resets: vec![],
        official_updates: Arc::new(Default::default()),
        alerts_sent: BTreeMap::new(),
        pending_alerts: vec![],
        peers: BTreeMap::new(),
        sync: SyncStatus::default(),
        peer_polls: PeerPollSchedule::default(),
        peer_resume_pending: false,
        renewing: None,
        claude_logins: ClaudeLogins::default(),
        claude_basis: None,
        claude_desktop_unlinked: false,
        claude_desktop_setup: None,
        claude_context: None,
        claude_generation: 0,
        claude_selection_generation: 0,
        claude_context_ticket: 0,
        claude_refresh_pending: true,
        capabilities: None,
        activity_version: 0,
        usage_reports: Arc::new(Default::default()),
        usage_tracking_warning: None,
        scanned: BTreeSet::new(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn peer_resume_bypasses_cadence_without_duplicating_a_running_poll() {
        let mut state = test_state();
        assert!(!Engine::peer_resume_due(None, 100.0));
        assert!(!Engine::peer_resume_due(Some(100.0), 115.0));
        assert!(Engine::peer_resume_due(Some(100.0), 130.0));
        assert!(Engine::peer_resume_due(Some(100.0), 99.0));
        assert!(state.plan_peer_poll(100.0, false));
        state.peer_resume_pending = true;
        assert!(!state.plan_peer_poll(130.0, true));
        assert!(state.peer_resume_pending);
        state.running.remove("peers");
        assert!(state.plan_peer_poll(145.0, false), "resume survives an in-flight job");
        assert!(!state.peer_resume_pending);
        state.running.remove("peers");
        assert!(!state.plan_peer_poll(160.0, false));
        assert!(state.plan_peer_poll(160.0, true), "manual refresh can force an idle poll");
    }

    #[test]
    fn typed_peer_cannot_bypass_validation_or_reset_health_through_legacy_headline() {
        let mut state = test_state();
        state.settings.enabled = Some(vec![Provider::Cursor]);
        let peer = Peer::from_doc(json!({"schema":snapshot::SCHEMA,"device":{"id":"peer"},"generated_at":iso(1000.0),
            "providers":[{"provider":"cursor","status":"ok","updated_at":iso(990.0),
                "account_identity":{"provider":"cursor","kind":"cursor_jwt_subject","value":"exact|owner"},
                "windows":[{"id":"cursor/plan","bucket":"cursor","label":"Month","used_pct":70,
                    "duration_min":43200,"resets_at":iso(995.0)}]}]}),1000.0).unwrap();
        assert_eq!(peer.typed_quota_accounts.len(),1);
        state.peers.insert(peer.device_id.clone(),Arc::new(peer));
        let readings=state.readings(1000.0);
        assert!(readings[0].via.is_none());
        assert!(readings[0].headline_entry().is_none(),"a passed typed reset cannot become a legacy assumed refill");
    }

    #[test]
    fn replayed_peer_response_does_not_restore_contact_health() {
        let peer = |generated, received| Peer::from_doc(json!({"schema":snapshot::SCHEMA,
            "device":{"id":"peer"},"generated_at":iso(generated)}),received).unwrap();
        let address=std::net::Ipv4Addr::new(100,64,0,1);
        let engine=Engine::new_for_test(test_state());
        engine.accept_polled_peer(address,peer(1000.0,1001.0),1001.0);
        engine.lock().peer_token_unavailable();
        engine.accept_polled_peer(address,peer(990.0,1002.0),1002.0);
        assert!(engine.lock().sync.contacts["peer"].error.is_some());
        engine.accept_polled_peer(address,peer(1003.0,1004.0),1004.0);
        assert!(engine.lock().sync.contacts["peer"].error.is_none());
        let future=peer(1200.0,1000.0);
        let current=peer(1001.0,1002.0).retaining_history(&future);
        assert_eq!(current.generated_at,1001.0,"a prior future generation cannot pin later valid evidence");
    }

    #[test]
    fn unavailable_sync_token_marks_each_contact_without_changing_retained_snapshots() {
        let peer = |id: &str, at| Peer::from_doc(json!({
            "schema": snapshot::SCHEMA, "generated_at": iso(at), "device": {"id": id}
        }), at).unwrap();
        let first = std::net::Ipv4Addr::new(100, 64, 0, 1);
        let second = std::net::Ipv4Addr::new(100, 64, 0, 2);
        let engine = Engine::new_for_test(test_state());
        engine.accept_polled_peer(first, peer("first", 100.0), 100.0);
        engine.accept_polled_peer(second, peer("second", 100.0), 100.0);

        {
            let mut state = engine.lock();
            state.sync.last_poll = Some(100.0);
            let version = state.activity_version;
            let retained = state.peers.clone();
            state.peer_token_unavailable();
            assert_eq!(state.activity_version, version + 1);
            assert_eq!(state.sync.last_poll, Some(100.0));
            assert_eq!(state.sync.poll_error.as_deref(), Some("Device sync token unavailable"));
            assert_eq!(state.sync.contacts.len(), 2);
            for (id, snapshot) in &retained {
                assert!(Arc::ptr_eq(snapshot, &state.peers[id]));
                let contact = &state.sync.contacts[id];
                assert_eq!(contact.received_at, 100.0);
                assert_eq!(contact.error, state.sync.poll_error);
            }
        }

        engine.accept_polled_peer(first, peer("first", 120.0), 120.0);
        let state = engine.lock();
        assert_eq!(state.sync.contacts["first"].received_at, 120.0);
        assert!(state.sync.contacts["first"].error.is_none());
        assert_eq!(state.sync.contacts["second"].received_at, 100.0);
        assert_eq!(state.sync.contacts["second"].error.as_deref(), Some("Device sync token unavailable"));
    }

    fn cursor_usage(session: &crate::cursor::Session, time: f64, used: f64) -> UsageReport {
        UsageReport {
            quota_identity: Some(session.quota_identity()), observed_at: Some(time), plan: Some("Fixture".into()),
            entries: vec![Entry { id: "cursor/plan".into(), bucket_id: "cursor".into(), bucket_name: "Included".into(),
                window: Window::new(Some(used), Some(43200), Some(200_000.0), Some("Billing cycle".into())) }],
            ..Default::default()
        }
    }

    fn synthetic_cursor(suffix: &str) -> crate::cursor::Session {
        crate::cursor::Session::from_token(&format!("x.eyJzdWIiOiJpc3N1ZXJ8c3ViamVjdCJ9.{suffix}")).unwrap()
    }

    #[test]
    fn cursor_rotation_and_signout_discard_captured_success_and_clear_the_old_headline() {
        let root = std::env::temp_dir().join(format!("meter-quota-publish-{}", uuid::Uuid::new_v4()));
        let path = root.join("quota-accounts-v1.json");
        let session = synthetic_cursor("original");
        for current in [Ok(synthetic_cursor("rotated")), Err(ReadError::new("Synthetic sign-out"))] {
            let mut state = test_state();
            state.settings.enabled = Some(vec![Provider::Cursor]);
            state.observe_cursor_identity(Some(session.quota_identity()), 1.0, 0);
            let context = CursorPublication { attempt: 0, generation: state.cursor_quota_generation, session: Some(session.clone()) };
            let engine = Engine::new_for_test(state);
            engine.publish_local_quota(Provider::Cursor, Ok(cursor_usage(&session, 2.0, 20.0)), 1.0, None, Some(&context),
                |base, update| base.prepare(&path, Some(update)), || Ok(session.clone()));
            let history = engine.lock().burn.samples.clone();
            engine.publish_local_quota(Provider::Cursor, Ok(cursor_usage(&session, 4.0, 90.0)), 3.0, None, Some(&context),
                |base, update| base.prepare(&path, Some(update)), || current.clone());
            let state = engine.lock();
            assert_eq!(state.burn.samples, history);
            assert!(state.meters[&Provider::Cursor].report.is_none());
            assert!(state.meters[&Provider::Cursor].updated_at.is_none());
            assert!(!state.seats(&state.own_readings(4.0), &[], &[], 4.0).contains_key(&Provider::Cursor));
            let stored = QuotaAccounts::load(&path).unwrap();
            let retained = stored.last(Provider::Cursor).unwrap();
            assert_eq!(retained.observed_at, 2.0);
            assert_eq!(retained.entries()[0].window.used, Some(20.0));
            assert!(!retained.available);
            std::fs::remove_file(&path).unwrap();
        }
        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn cursor_auth_failure_clears_existing_headline_even_with_an_unchanged_local_session() {
        let root = std::env::temp_dir().join(format!("meter-quota-expired-{}", uuid::Uuid::new_v4()));
        let path = root.join("quota-accounts-v1.json");
        let session = synthetic_cursor("old");
        let mut state = test_state();
        state.observe_cursor_identity(Some(session.quota_identity()), 1.0, 0);
        let context = CursorPublication { attempt: 0, generation: state.cursor_quota_generation, session: Some(session.clone()) };
        let engine = Engine::new_for_test(state);
        let publish = |result, at| engine.publish_local_quota(Provider::Cursor, result, at, None, Some(&context),
            |base, update| base.prepare(&path, Some(update)), || Ok(session.clone()));
        publish(Ok(cursor_usage(&session, 2.0, 20.0)), 1.0);
        publish(Err(ReadError { login_expired: true, ..ReadError::new("Synthetic HTTP 401") }), 3.0);
        let state = engine.lock();
        assert!(state.meters[&Provider::Cursor].report.is_none());
        let saved = state.quota_accounts.last(Provider::Cursor).unwrap();
        assert_eq!(saved.observed_at, 2.0);
        assert!(!saved.available);
        let reading = Reading::from_meter(Provider::Cursor, &state.meters[&Provider::Cursor], 3.0);
        let displayed = state.with_saved_quota(reading, 3.0);
        assert!(displayed.saved_quota);
        assert_eq!(displayed.error.as_deref(), Some("Synthetic HTTP 401"));
        assert_eq!(displayed.headline_entry().unwrap().0.window.used, Some(20.0));
        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn saved_quota_survives_restart_is_display_only_and_respects_known_identity() {
        let root = std::env::temp_dir().join(format!("meter-saved-headline-{}", uuid::Uuid::new_v4()));
        let path = root.join("quota-accounts-v1.json");
        let cursor = Provider::Cursor;
        let ag = Provider::Antigravity;
        let session = synthetic_cursor("original");
        let mut first = cursor_usage(&session, 10_000.25, 37.0);
        first.entries[0].window.resets_at = Some(10_100.0);
        let mut future = cursor_usage(&session, 30_000.0, 88.0);
        let other_owner = QuotaIdentity::Cursor("another|owner".into());
        future.quota_identity = Some(other_owner.clone());
        let antigravity = antigravity_usage("fixture@example.test", 10_000.75, 0.72);
        let mut cache = QuotaAccounts::default();
        for (provider, report) in [(cursor, &first), (cursor, &future), (ag, &antigravity)] {
            cache.record(Observation::from_report(provider, report).unwrap());
        }
        cache.prepare(&path, None).unwrap().commit().unwrap();

        let now = 10_200.0;
        let mut restarted = test_state();
        restarted.quota_accounts = Arc::new(QuotaAccounts::load(&path).unwrap());
        restarted.settings.enabled = Some(initial_providers(vec![], &restarted.quota_accounts, now));
        assert_eq!(restarted.enabled(), vec![cursor, ag], "saved providers survive missing local apps during initial detection");
        assert!(restarted.burn.samples.is_empty());
        let readings = restarted.readings(now);
        assert!(readings.iter().all(|reading| reading.headline_entry().is_none()));
        let displayed: Vec<_> = readings.into_iter().map(|reading| restarted.with_saved_quota(reading, now)).collect();
        let shown_cursor = displayed.iter().find(|reading| reading.provider == cursor).unwrap();
        assert_eq!(shown_cursor.quota_identity, first.quota_identity, "ignore records ahead of the clock");
        assert_eq!(shown_cursor.updated_at, first.observed_at);
        assert_eq!(shown_cursor.headline_entry().unwrap().0.window.used, Some(37.0));
        assert!(shown_cursor.reset_pending(now));
        let shown_ag = displayed.iter().find(|reading| reading.provider == ag).unwrap();
        assert_eq!(shown_ag.updated_at, antigravity.observed_at);
        assert!(shown_ag.headline_entry().is_some());
        assert!(displayed.iter().all(|reading| reading.saved_quota && reading.uncertain(now)
            && reading.runway(now).is_none() && reading.assumed_resets.is_empty()));
        assert!(restarted.seats(&displayed, &[], &[], now).is_empty());
        let snapshot = restarted.snapshot_body(now);
        assert!(snapshot["providers"].as_array().unwrap().iter().all(|provider| provider["status"] == "pending"
            && provider["windows"].as_array().is_some_and(Vec::is_empty)));

        restarted.observe_cursor_identity(Some(other_owner.clone()), now, 1);
        let pending = Reading { provider: cursor, ..Default::default() };
        assert!(!restarted.with_saved_quota(pending.clone(), now).saved_quota, "a different sign-in cannot use the first account's quota");
        assert!(!restarted.with_saved_quota(Reading { via: Some("Peer fixture".into()), ..pending.clone() }, now).saved_quota);
        let mut fresh = UsageReport { quota_identity: Some(other_owner), observed_at: Some(now), ..first.clone() };
        fresh.entries[0].window.resets_at = Some(now + 100.0);
        let meter = Meter { report: Some(fresh), updated_at: Some(now), ..Default::default() };
        let live = Reading::from_meter(cursor, &meter, now);
        assert!(!restarted.with_saved_quota(live, now).saved_quota, "a fresh local reading wins");
        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn cursor_context_and_quota_file_preparation_leave_state_accessible() {
        let engine = Engine::new_for_test(test_state());
        engine.poll_cursor_context(|| {
            assert!(engine.state.try_lock().is_ok(), "normal SQLite read must run outside State");
            Ok(synthetic_cursor("original"))
        });

        let root = std::env::temp_dir().join(format!("meter-quota-unlocked-{}", uuid::Uuid::new_v4()));
        let path = root.join("quota-accounts-v1.json");
        let generation = engine.lock().cursor_quota_generation;
        let session = synthetic_cursor("original");
        let context = CursorPublication { attempt: 0, generation, session: Some(session.clone()) };
        let preparations = std::cell::Cell::new(0);
        engine.publish_local_quota(Provider::Cursor, Ok(cursor_usage(&session, 4.0, 20.0)), 3.0, None, Some(&context),
            |base, update| {
                let mut state = engine.state.try_lock().expect("disk preparation must not hold State");
                if preparations.get() == 0 {
                    state.apply_quota_availability(&QuotaUpdate::Unavailable {
                        provider: Provider::Antigravity, identity: None, checked_at: 2.0,
                    });
                }
                drop(state);
                preparations.set(preparations.get() + 1);
                base.prepare(&path, Some(update))
            }, || Ok(session.clone()));
        assert_eq!(preparations.get(), 2, "a changed in-memory revision requires a new prepared file");
        assert_eq!(engine.lock().meters[&Provider::Cursor].updated_at, Some(4.0));
        let _ = std::fs::remove_dir_all(root);
    }

    fn antigravity_usage(email: &str, time: f64, remaining: f64) -> UsageReport {
        let body = json!({"userStatus": {"email": email, "planStatus": {"planInfo": {"planName": "Fixture"}},
            "models": [{"label": "Model (High)", "quotaInfo": {"remainingFraction": remaining, "resetTime": 10_000}}]}});
        let mut report = crate::antigravity::report(&serde_json::to_vec(&body).unwrap()).unwrap();
        report.observed_at = Some(time);
        report
    }

    #[test]
    fn quota_publication_uses_newer_disk_availability_and_success_ordering() {
        let root = std::env::temp_dir().join(format!("meter-quota-order-{}", uuid::Uuid::new_v4()));
        let provider = Provider::Antigravity;
        let email = "sample@example.com";
        let initial = antigravity_usage(email, 900.0, 0.8);
        let delayed = antigravity_usage(email, 1000.0, 0.6);
        let identity = delayed.quota_identity.as_ref().unwrap();
        let newer = |email| {
            QuotaUpdate::Observed(Observation::from_report(provider, &antigravity_usage(email, 1100.0, 0.3)).unwrap())
        };
        for (case, competing) in [
            QuotaUpdate::Unavailable { provider, identity: None, checked_at: 1100.0 },
            newer(email),
            newer("other@example.com"),
        ].into_iter().enumerate() {
            let path = root.join(format!("case-{case}.json"));
            let mut state = test_state();
            state.settings.enabled = Some(vec![provider]);
            let engine = Engine::new_for_test(state);
            let publish = |report, at| engine.publish_local_quota(provider, Ok(report), at, None, None,
                |base, update| base.prepare(&path, Some(update)), || unreachable!());
            publish(initial.clone(), 850.0);
            assert_eq!(engine.lock().meters[&provider].updated_at, Some(900.0));
            engine.publish_local_quota(provider, Ok(delayed.clone()), 950.0, None, None,
                |base, update| {
                    // A second process commits after the network read and before preparation.
                    QuotaAccounts::default().prepare(&path, Some(&competing)).unwrap().commit().unwrap();
                    base.prepare(&path, Some(update))
                }, || unreachable!());
            {
                let state = engine.lock();
                assert!(state.meters[&provider].report.is_none());
                assert!(!state.seats(&state.own_readings(1110.0), &[], &[], 1110.0).contains_key(&provider));
                let saved = state.quota_accounts.rows().find(|row| &row.identity == identity).unwrap();
                assert_eq!(saved.observed_at, if case == 1 { 1100.0 } else { 1000.0 });
                assert_eq!(saved.available, case != 0);
                let history = state.burn.verified(provider, &delayed.entries[0], Some(&identity.key()), delayed.plan.as_deref());
                assert!(history.iter().any(|sample| sample.time == 1000.0));
            }
            publish(antigravity_usage(email, 1200.0, 0.2), 1150.0);
            assert_eq!(engine.lock().meters[&provider].updated_at, Some(1200.0));
        }
        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn unidentified_quota_cannot_replace_newer_cross_process_evidence() {
        let root = std::env::temp_dir().join(format!("meter-anonymous-order-{}", uuid::Uuid::new_v4()));
        let provider = Provider::Antigravity;
        let mut anonymous = antigravity_usage("old@example.test", 1000.0, 0.6);
        anonymous.quota_identity = None;
        anonymous.account = None;
        let newer_report = antigravity_usage("new@example.test", 1100.0, 0.3);
        let newer = QuotaUpdate::Observed(Observation::from_report(provider, &newer_report).unwrap());
        let tied = QuotaUpdate::Observed(Observation::from_report(provider,
            &antigravity_usage("new@example.test", 1000.0, 0.3)).unwrap());
        for (case, competing) in [None, Some(newer), Some(QuotaUpdate::Unavailable {
            provider, identity: None, checked_at: 1100.0,
        }), Some(tied)].into_iter().enumerate() {
            let path = root.join(format!("case-{case}.json"));
            let mut state = test_state();
            state.settings.enabled = Some(vec![provider]);
            let engine = Engine::new_for_test(state);
            engine.publish_local_quota(provider, Ok(anonymous.clone()), 950.0, None, None,
                |base, update| {
                    if let Some(competing) = &competing {
                        QuotaAccounts::default().prepare(&path, Some(competing)).unwrap().commit().unwrap();
                    }
                    base.prepare(&path, Some(update))
                }, || unreachable!());
            let state = engine.lock();
            assert_eq!(state.meters[&provider].report.is_some(), case == 0,
                "An uncontested anonymous reading remains displayable; newer evidence blocks stale publication");
            if case != 0 {
                assert!(!state.seats(&state.own_readings(1110.0), &[], &[], 1110.0).contains_key(&provider));
            }
            if case == 1 {
                assert_eq!(state.quota_accounts.last(provider).unwrap().observed_at, 1100.0);
                assert!(state.quota_accounts.last(provider).unwrap().available);
            }
        }
        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn failed_scan_does_not_replace_retained_totals() {
        let mut state = engine_state();
        let ledger = |count| {
            let mut value = Ledger::default();
            value.add("2026-10-08", "test", &crate::activity::Counts { input:count, ..Default::default() });
            value
        };
        state.apply_log_scan(Source::Codex, ledger(100), ScanStats::default());
        let before = serde_json::to_value(state.codex_log.as_ref()).unwrap();
        state.apply_log_scan(Source::Codex, ledger(200), ScanStats { persistence_failed:true,
            error:Some("Cache write failed".into()), ..Default::default() });
        assert_eq!(serde_json::to_value(state.codex_log.as_ref()).unwrap(), before);
        assert!(state.scanned.contains("codex"));
        assert_eq!(state.device_coverage("codex")["status"], "partial");
        state.apply_log_scan(Source::Codex, Ledger::default(), ScanStats { error:Some("Cache unreadable".into()), ..Default::default() });
        assert_eq!(serde_json::to_value(state.codex_log.as_ref()).unwrap(), before);
        state.apply_log_scan(Source::Codex, ledger(200), ScanStats::default());
        assert_ne!(serde_json::to_value(state.codex_log.as_ref()).unwrap(), before);
        assert!(!state.activity_errors.contains_key("codex"));
        let mut initial = engine_state();
        initial.apply_log_scan(Source::Codex, ledger(200), ScanStats { persistence_failed:true,
            error:Some("Cache write failed".into()), ..Default::default() });
        assert!(!initial.scanned.contains("codex"), "unsaved first observations remain unavailable");
        initial.apply_log_scan(Source::Codex, ledger(300), ScanStats { persistence_failed:true, held_in_memory:true,
            error:Some("Cache too large".into()), ..Default::default() });
        assert_eq!(initial.codex_log.days["2026-10-08"]["test"].input, 300, "totals too large to save stay visible");
        assert_eq!(initial.device_coverage("codex")["status"], "partial");
    }

    #[test]
    fn failed_account_history_is_visible_without_erasing_saved_totals() {
        let mut state = engine_state();
        let usage = CodexTokenUsage { daily:[("2026-10-08".into(), 100)].into(), ..Default::default() };
        assert!(state.apply_codex_history(Ok((usage, Some("fixture@example.test".into()), None)), 1.0));
        let before = state.accounts.history_daily();
        assert!(!state.apply_codex_history(Err(ReadError::invalid("Codex")), 2.0));
        assert_eq!(state.accounts.history_daily(), before);
        assert!(state.activity_errors["codex-history"].contains("Keeping saved totals"));
        assert!(!state.activity_errors.contains_key("codex"), "account failure is not a local scan failure");
        assert!(!state.apply_codex_history(Ok((CodexTokenUsage::default(), None, None)), 3.0));
        assert_eq!(state.accounts.history_daily(), before);
        assert!(state.apply_codex_history(Ok((CodexTokenUsage::default(), Some("fixture@example.test".into()), None)), 4.0));
        assert!(state.accounts.history_daily().is_empty(), "valid empty retains replacement semantics");
        assert!(!state.activity_errors.contains_key("codex-history"));
    }

    pub(super) fn peer_with(provider: Value, generated_at: f64) -> Peer {
        let doc = json!({"schema": snapshot::SCHEMA, "device": {"id": "PEER", "name": "mac"}, "providers": [provider], "codex_accounts": [], "promotions": []});
        Peer::from_doc(doc, generated_at).unwrap()
    }

    pub(crate) fn engine_state() -> State {
        test_state()
    }

    #[test]
    fn merged_peer_conflicts_only_invalidate_api_samples_before_the_discovery_cutoff() {
        let mut state = engine_state();
        let api = UsageReport { account: Some("ordered@example.com".into()), entries: vec![Entry {
            id: "claude/weekly_all".into(), bucket_id: "claude".into(), bucket_name: "Claude".into(),
            window: crate::model::Window::new(Some(75.0), Some(10_080), Some(10_000.0), None) }], ..Default::default() };
        Arc::make_mut(&mut state.claude_accounts).record(&api, 200.0, None);
        let mut peer_cache = AccountCache::default();
        let conflict = UsageReport { observed_at: Some(100.0), quota_unconfirmed: true,
            quota_unconfirmed_at: Some(150.0), source_unavailable: true, ..api.clone() };
        peer_cache.record(&conflict, 150.0, None);
        let peer = |account: &CachedAccount| Peer::from_doc(json!({"schema": snapshot::SCHEMA,
            "device": {"id": "peer", "name": "Synthetic"}, "claude_accounts": [snapshot::account_json(account, false)]}), 300.0).unwrap();
        state.peers.insert("peer".into(), Arc::new(peer(&peer_cache.accounts[0])));
        let merged = state.merged_accounts_for(Provider::Claude, false);
        assert!(!merged[0].quota_unconfirmed);
        assert_eq!(merged[0].updated_at, 200.0);
        assert_eq!(merged[0].remaining(300.0), Some(25.0));
        peer_cache.record(&UsageReport { quota_unconfirmed_at: Some(250.0), ..conflict }, 250.0, None);
        state.peers.insert("peer".into(), Arc::new(peer(&peer_cache.accounts[0])));
        let merged = state.merged_accounts_for(Provider::Claude, false);
        assert!(merged[0].quota_unconfirmed);
        assert_eq!(merged[0].quota_unconfirmed_at, Some(250.0));
        assert_eq!(merged[0].updated_at, 200.0);
        assert_eq!(merged[0].remaining(300.0), None);
    }

    fn peer_conflict_for(report: &UsageReport, raw_at: f64, cutoff: f64, fetched: f64) -> Peer {
        let mut cache = AccountCache::default();
        let mut raw = report.clone(); raw.observed_at = Some(raw_at);
        raw.entries[0].window.used = Some(99.0);
        raw.quota_unconfirmed = true; raw.quota_unconfirmed_at = Some(cutoff); raw.source_unavailable = true;
        cache.record(&raw, cutoff, None);
        Peer::from_doc(json!({"schema": snapshot::SCHEMA, "generated_at": iso(fetched),
            "device": {"id": "source", "name": "Synthetic remote"},
            "claude_accounts": [snapshot::account_json(&cache.accounts[0], false)]}), fetched).unwrap()
    }

    #[test]
    fn sync_adopts_peer_cutoff_into_owned_live_quota_and_blocks_the_next_delayed_api() {
        let api = UsageReport { account: Some("owned@example.com".into()), account_uuid: Some("owned-uuid".into()),
            plan: Some("Pro".into()), observed_at: Some(400.0), entries: vec![Entry {
                id: "claude/weekly_all".into(), bucket_id: "claude".into(), bucket_name: "Claude".into(),
                window: crate::model::Window::new(Some(75.0), Some(10_080), Some(10_000.0), None) }], ..Default::default() };
        let mut state = engine_state();
        Arc::make_mut(&mut state.claude_accounts).record(&api, 400.0, None);
        state.meters.insert(Provider::Claude, Meter { report: Some(api.clone()), updated_at: Some(400.0), ..Default::default() });
        let engine = Engine::new_for_test(state);
        let before: Value = serde_json::from_slice(&engine.snapshot_document()).unwrap();
        assert_eq!(before["providers"][0]["windows"][0]["used_pct"], 75.0);
        let address = std::net::Ipv4Addr::new(100, 64, 0, 2);
        let mut wrong_identity = api.clone(); wrong_identity.account_uuid = Some("different-uuid".into());
        engine.accept_polled_peer(address, peer_conflict_for(&wrong_identity, 100.0, 450.0, 460.0), 460.0);
        assert!(!engine.lock().meters[&Provider::Claude].report.as_ref().unwrap().quota_unconfirmed, "peer UUID cannot cross account ownership");
        engine.accept_polled_peer(address, peer_conflict_for(&api, 100.0, 450.0, 461.0), 461.0);
        let after: Value = serde_json::from_slice(&engine.snapshot_document()).unwrap();
        assert!(after["providers"][0]["windows"][0]["used_pct"].is_null(), "the HTTP snapshot cache expires as soon as invalidation arrives");
        let mut state = engine.lock();
        let owned = &state.claude_accounts.accounts[0];
        assert_eq!(owned.entries, api.entries, "sync never replaces own raw percentages or reported deadlines");
        assert_eq!(owned.updated_at, 400.0);
        assert_eq!(owned.device, None);
        assert_eq!(owned.plan, api.plan);
        assert!(owned.quota_unconfirmed);
        assert_eq!(owned.quota_unconfirmed_at, Some(450.0));
        let live = state.meters[&Provider::Claude].report.as_ref().unwrap();
        assert_eq!(live.entries, api.entries);
        assert_eq!(live.observed_at, Some(400.0));
        assert_eq!(live.source_device, None);
        assert!(live.quota_unconfirmed);
        let readings = state.own_readings(461.0);
        assert!(state.seats(&readings, &[], &state.claude_accounts.accounts, 461.0).get(&Provider::Claude).is_none());
        let wire = state.snapshot_body(461.0);
        assert_eq!(wire["providers"][0]["quota_unconfirmed_at"], 450.0);
        assert!(wire["providers"][0]["windows"][0]["used_pct"].is_null());
        assert_eq!(wire["providers"][0]["reported_windows"][0]["used_pct"], 75.0);
        Engine::apply_read_to_state(&mut state, Provider::Claude, Ok(UsageReport { observed_at: Some(430.0), ..api }), 470.0, None);
        assert!(state.meters[&Provider::Claude].report.as_ref().unwrap().quota_unconfirmed);
        assert_eq!(state.meters[&Provider::Claude].updated_at, Some(430.0));
        assert!(state.burn.samples.is_empty());
    }

    #[test]
    fn loaded_peer_cutoff_precedes_first_read_and_old_replays_cannot_undo_postcutoff_recovery() {
        // A sub-minute synthetic clock keeps the accepted recovery sample away from real cache I/O.
        let api = UsageReport { account: Some("recovered-peer@example.com".into()), account_uuid: Some("uuid".into()),
            observed_at: Some(40.0), entries: vec![Entry { id: "claude/weekly_all".into(), bucket_id: "claude".into(),
                bucket_name: "Claude".into(), window: crate::model::Window::new(Some(75.0), Some(10_080), Some(10_000.0), None) }], ..Default::default() };
        let mut state = engine_state();
        // Startup can load a warning before this PC has any owned quota record.
        let peer = peer_conflict_for(&api, 10.0, 45.0, 46.0);
        state.peers.insert(peer.device_id.clone(), Arc::new(peer));
        Engine::apply_read_to_state(&mut state, Provider::Claude, Ok(api.clone()), 46.0, None);
        assert!(state.meters[&Provider::Claude].report.as_ref().unwrap().quota_unconfirmed);
        assert!(state.burn.samples.is_empty());
        Engine::apply_read_to_state(&mut state, Provider::Claude, Ok(UsageReport { observed_at: Some(45.5), ..api.clone() }), 47.0, None);
        assert!(!state.meters[&Provider::Claude].report.as_ref().unwrap().quota_unconfirmed);
        state.accept_peer(peer_conflict_for(&api, 10.0, 45.0, 48.0), 48.0);
        assert!(!state.claude_accounts.accounts[0].quota_unconfirmed);
        assert!(!state.meters[&Provider::Claude].report.as_ref().unwrap().quota_unconfirmed);
        assert_eq!(state.meters[&Provider::Claude].updated_at, Some(45.5));
        let readings = state.own_readings(48.0);
        assert_eq!(state.seats(&readings, &[], &state.claude_accounts.accounts, 48.0)[&Provider::Claude][0].remaining, 25.0);
        assert_eq!(state.burn.samples["claude"]["claude/weekly_all"].len(), 1);
        assert_eq!(state.burn.samples["claude"]["claude/weekly_all"][0].time, 45.5);
        let wire = state.snapshot_body(48.0);
        assert_eq!(wire["providers"][0]["windows"][0]["used_pct"], 75.0);
        assert!(wire["providers"][0].get("quota_unconfirmed").is_none());
    }

    #[test]
    fn delayed_api_is_unconfirmed_in_live_meter_secondary_rows_snapshot_routing_and_burn() {
        let api = |email: &str, observed: f64| UsageReport { account: Some(email.into()), observed_at: Some(observed), entries: vec![Entry {
            id: "claude/weekly_all".into(), bucket_id: "claude".into(), bucket_name: "Claude".into(),
            window: crate::model::Window::new(Some(75.0), Some(10_080), Some(10_000.0), None) }], ..Default::default() };
        let mut state = engine_state();
        for email in ["live@example.com", "secondary@example.com"] {
            Arc::make_mut(&mut state.claude_accounts).record(&UsageReport { quota_unconfirmed: true, quota_unconfirmed_at: Some(350.0),
                ..api(email, 200.0) }, 350.0, None);
        }
        state.claude_logins = vec![ClaudeLogin { login: crate::claude::Login::default_login(), identity: None,
            result: Ok(api("secondary@example.com", 320.0)), read_at: 320.0, headline: false }].into();
        let delayed = api("live@example.com", 320.0);
        Engine::apply_read_to_state(&mut state, Provider::Claude, Ok(delayed.clone()), 360.0, None);
        let meter = &state.meters[&Provider::Claude];
        let report = meter.report.as_ref().unwrap();
        assert_eq!(report.entries, delayed.entries);
        assert_eq!(meter.updated_at, Some(320.0));
        assert!(report.quota_unconfirmed && report.source_unavailable);
        assert_eq!(report.quota_unconfirmed_at, Some(350.0));
        assert!(state.claude_logins[0].result.as_ref().unwrap().quota_unconfirmed);
        assert!(state.burn.samples.is_empty(), "neither headline nor secondary delayed read is API burn evidence");
        let readings = state.own_readings(360.0);
        assert!(state.seats(&readings, &[], &state.claude_accounts.accounts, 360.0).get(&Provider::Claude).is_none());
        let wire = state.snapshot_body(360.0);
        let live = &wire["providers"][0];
        assert_eq!(live["observed_at"], 320.0);
        assert_eq!(live["quota_unconfirmed_at"], 350.0);
        assert!(live["windows"][0]["used_pct"].is_null());
        assert_eq!(live["reported_windows"][0]["used_pct"], 75.0);
    }

    #[test]
    fn actual_api_after_conflict_cutoff_restores_live_capacity_and_uses_observation_time_in_burn() {
        let api = |observed| UsageReport { account: Some("recovered@example.com".into()), observed_at: Some(observed), entries: vec![Entry {
            id: "claude/weekly_all".into(), bucket_id: "claude".into(), bucket_name: "Claude".into(),
            window: crate::model::Window::new(Some(75.0), Some(10_080), Some(10_000.0), None) }], ..Default::default() };
        let mut state = engine_state();
        Arc::make_mut(&mut state.claude_accounts).record(&UsageReport { quota_unconfirmed: true, quota_unconfirmed_at: Some(35.0), ..api(20.0) }, 35.0, None);
        Engine::apply_read_to_state(&mut state, Provider::Claude, Ok(api(32.0)), 36.0, None);
        assert!(state.meters[&Provider::Claude].report.as_ref().unwrap().quota_unconfirmed);
        assert!(state.burn.samples.is_empty());
        Engine::apply_read_to_state(&mut state, Provider::Claude, Ok(api(36.0)), 37.0, None);
        assert!(!state.meters[&Provider::Claude].report.as_ref().unwrap().quota_unconfirmed);
        assert_eq!(state.meters[&Provider::Claude].updated_at, Some(36.0));
        assert_eq!(state.burn.samples["claude"]["claude/weekly_all"][0].time, 36.0);
        let readings = state.own_readings(37.0);
        assert_eq!(state.seats(&readings, &[], &state.claude_accounts.accounts, 37.0)[&Provider::Claude][0].remaining, 25.0);
    }

    #[test]
    fn newer_api_cache_conflicting_with_stale_desktop_cannot_supply_saved_account_capacity() {
        let mut state = engine_state();
        let api = UsageReport { account: Some("secondary@example.com".into()), entries: vec![Entry {
            id: "claude/weekly_all".into(), bucket_id: "claude".into(), bucket_name: "Claude".into(),
            window: crate::model::Window::new(Some(90.0), Some(10_080), Some(20_000.0), None) }], ..Default::default() };
        Arc::make_mut(&mut state.claude_accounts).record(&api, 9_990.0, None);
        let mut desktop = api.clone(); desktop.quota_source = Some("claude_desktop".into());
        desktop.observed_at = Some(6_400.0); desktop.entries[0].window.resets_at = None;
        desktop.entries[0].window.used = Some(5.0);
        state.claude_logins = vec![ClaudeLogin { login: crate::claude::Login::default_login(), identity: None,
            result: Ok(desktop), read_at: 6_400.0, headline: false }].into();
        Engine::apply_read_to_state(&mut state, Provider::Claude, Err(ReadError::new("Synthetic headline unavailable")), 10_000.0, None);
        assert!(state.claude_accounts.accounts[0].quota_unconfirmed);
        assert_eq!(state.claude_accounts.accounts[0].quota_unconfirmed_at, Some(10_000.0));
        assert_eq!(state.claude_accounts.accounts[0].updated_at, 9_990.0);
        assert_eq!(state.claude_accounts.accounts[0].entries, api.entries);
        assert!(state.seats(&[], &[], &state.claude_accounts.accounts, 10_000.0).get(&Provider::Claude).is_none());
        assert!(state.burn.samples.is_empty());
    }

    #[test]
    fn desktop_repolling_keeps_sample_age_for_headline_secondary_accounts_and_snapshot() {
        let mut state = engine_state();
        let mut report = crate::claude::report(include_bytes!("../fixtures/claude-usage.json"), None).unwrap();
        report.account = Some("desktop@example.com".into());
        report.observed_at = Some(1_000.125);
        report.quota_source = Some("claude_desktop".into());
        for entry in &mut report.entries { entry.window.resets_at = None; }
        let mut second = report.clone(); second.account = Some("secondary@example.com".into());
        state.claude_logins.make_mut().push(ClaudeLogin { login: crate::claude::Login::default_login(), identity: None,
            result: Ok(second), read_at: 2_000.0, headline: false });
        Engine::apply_read_to_state(&mut state, Provider::Claude, Ok(report.clone()), 2_000.0, None);
        Engine::apply_read_to_state(&mut state, Provider::Claude, Ok(report), 3_000.0, None);
        assert_eq!(state.meters[&Provider::Claude].updated_at, Some(1_000.125));
        assert!(state.claude_accounts.accounts.iter().all(|account| account.updated_at == 1_000.125));
        assert!(state.burn.samples.is_empty());
        let readings = state.own_readings(3_000.0);
        assert_eq!(readings.iter().find(|r| r.provider == Provider::Claude).unwrap().status, "stale");
        assert!(state.seats(&readings, &[], &state.claude_accounts.accounts, 3_000.0).get(&Provider::Claude).is_none());
        let wire = state.snapshot_body(3_000.0);
        let claude = wire["providers"].as_array().unwrap().iter().find(|p| p["provider"] == "claude").unwrap();
        assert_eq!(claude["observed_at"], 1_000.125);
        assert_eq!(claude["quota_source"], "claude_desktop");
    }

    #[test]
    fn reset_invalidation_covers_peer_only_and_newer_pre_reset_merges_without_changing_deadlines() {
        let now = now_secs().floor();
        let mut state = engine_state();
        state.universal_resets = vec![UniversalReset { id: "synthetic-reset".into(), provider: Provider::Claude,
            date: now - 30.0, note: String::new(), url: None }];
        let provider = claude_provider(now, Some("peer-only@example.com"), 80.0, 60.0);
        state.peers.insert("PEER".into(), Arc::new(peer_with(provider, now)));
        let first = state.merged_accounts_for(Provider::Claude, false);
        assert_eq!(first.len(), 1);
        assert!(first[0].remaining(now).is_none());
        assert_eq!(first[0].entries[0].window.resets_at, Some((now + 86_400.0).floor()), "peer deadline survives serialization");
        assert!(state.seats(&[], &[], &first, now).get(&Provider::Claude).is_none());
        state.claude_accounts = Arc::new(AccountCache::from_accounts(first));
        let newer = claude_provider(now, Some("peer-only@example.com"), 81.0, 45.0);
        state.peers.insert("PEER".into(), Arc::new(peer_with(newer, now)));
        let second = state.merged_accounts_for(Provider::Claude, false);
        assert!(second[0].remaining(now).is_none());
        let fresh = claude_provider(now, Some("peer-only@example.com"), 5.0, 5.0);
        state.peers.insert("PEER".into(), Arc::new(peer_with(fresh, now)));
        let recovered = state.merged_accounts_for(Provider::Claude, false);
        assert_eq!(recovered[0].announced_reset_at, None);
        assert_eq!(recovered[0].remaining(now), Some(95.0));
    }

    #[test]
    fn serialized_snapshot_cache_reuses_bytes_and_refreshes_after_expiry() {
        let engine = Engine::new_for_test(engine_state());
        engine.lock().device_name = "first-synthetic-device".into();
        let first = engine.snapshot_document();
        let again = engine.snapshot_document();
        assert!(Arc::ptr_eq(&first, &again));
        let old: Value = serde_json::from_slice(&first).unwrap();
        assert_eq!(old["schema"], snapshot::SCHEMA);
        assert_eq!(old["device"]["name"], "first-synthetic-device");
        engine.lock().device_name = "second-synthetic-device".into();
        engine.snapshot.lock().unwrap().built_at = 0.0;
        let next = engine.snapshot_document();
        assert!(!Arc::ptr_eq(&first, &next));
        assert_eq!(serde_json::from_slice::<Value>(&next).unwrap()["device"]["name"], "second-synthetic-device");
        assert_eq!(serde_json::from_slice::<Value>(&first).unwrap(), old, "in-flight responses keep their immutable generation");
    }

    pub(super) fn claude_provider(now: f64, account: Option<&str>, used: f64, age: f64) -> Value {
        json!({"provider": "claude", "status": "ok", "account": account, "updated_at": crate::util::iso(now - age), "headline": "claude/weekly_all",
            "windows": [{"id": "claude/weekly_all", "bucket": "claude", "label": "Week", "used_pct": used, "duration_min": 10080, "resets_at": crate::util::iso(now + 86_400.0)}],
            "promotions": [], "details": []})
    }

    #[test]
    fn extra_codex_folders_update_saved_accounts_without_replacing_the_headline() {
        let at = 1_768_478_400.0;
        let mut state = engine_state();
        let entry = |used| Entry { id:"codex/primary".into(),bucket_id:"codex".into(),bucket_name:"Codex".into(),
            window:crate::model::Window::new(Some(used),Some(300),None,None) };
        let headline = UsageReport { account:Some("me@example.com".into()), entries:vec![entry(10.0)], ..Default::default() };
        Engine::apply_read_to_state(&mut state, Provider::Codex, Ok(headline), at, None);
        let team = UsageReport { account:Some("me@example.com".into()), account_type:Some("workspace".into()), entries:vec![entry(40.0)], ..Default::default() };
        let unidentified = UsageReport { entries:vec![entry(90.0)], ..Default::default() };
        assert!(state.apply_extra_codex(vec![team, unidentified], at + 5.0));
        assert_eq!(state.accounts.accounts.len(), 2, "personal and workspace logins stay separate; no-identity readings are dropped");
        assert_eq!(state.meters[&Provider::Codex].report.as_ref().unwrap().account_type, None, "the headline keeps the default folder's login");
        assert!(!state.apply_extra_codex(vec![], at + 10.0));
    }

    #[test]
    fn failed_codex_export_matches_native_time_and_success_restores_credit_freshness() {
        let at = 1_768_478_400.1;
        let mut state = engine_state();
        state.settings.enabled = Some(vec![Provider::Codex]);
        let promo = promotion_from_json(&json!({"id":"codex/credits","provider":"codex","kind":"credit",
            "title":"Credits","value":"125.5","actionable":true})).unwrap();
        let report = UsageReport { account:Some("user@example.com".into()),
            codex_credits:crate::model::CodexCredits::from_json(&json!({"hasCredits":true,"unlimited":false,"balance":"125.5"})),
            entries:vec![Entry { id:"codex/primary".into(),bucket_id:"codex".into(),bucket_name:"Codex".into(),
                window:crate::model::Window::new(Some(25.0),Some(300),None,None) }], promotions:vec![promo], ..Default::default() };
        Arc::make_mut(&mut state.accounts).record(&report, at, None);
        let mut same = state.accounts.accounts[0].clone(); same.email = "USER@example.com".into();
        let mut newer = same.clone(); newer.updated_at = at + 0.1;
        let mut other = same.clone(); other.email = "other@example.com".into();
        state.accounts = Arc::new(AccountCache::from_accounts(vec![same, newer, other]));
        state.meters.insert(Provider::Codex, Meter { report:Some(report),updated_at:Some(at),error:Some("failed".into()),..Default::default() });
        let merged = state.merged_accounts();
        assert!(merged.iter().find(|a| a.updated_at == at && a.email == "USER@example.com").unwrap().codex_credits.as_ref().unwrap().stale);
        assert!(!merged.iter().find(|a| a.updated_at == at + 0.1).unwrap().codex_credits.as_ref().unwrap().stale);
        let body = state.snapshot_body(at + 1.0);
        assert_eq!(body["providers"][0]["codex_credits"]["stale"], true);
        assert_eq!(body["codex_accounts"][0]["codex_credits"]["stale"], true);
        assert_eq!(body["codex_accounts"][0]["source_unavailable"], true);
        assert_eq!(body["codex_accounts"][1]["updated_at"], body["codex_accounts"][0]["updated_at"], "fixture must collide after ISO rounding");
        assert_eq!(body["codex_accounts"][1]["codex_credits"]["stale"], false);
        assert_eq!(body["codex_accounts"][1]["source_unavailable"], false, "ISO rounding cannot taint the newer native read");
        assert_eq!(body["codex_accounts"][2]["codex_credits"]["stale"], false);
        assert!(!state.promotions_at(&state.own_readings(at + 1.0), false, at + 1.0)[0].actionable);
        assert_eq!(body["promotions"][0]["actionable"], false);
        let peer = Peer::from_doc(body, at + 1.0).unwrap();
        assert!(!peer.accounts[2].1.codex_credits.as_ref().unwrap().stale, "explicit newer freshness survives peer parsing");
        state.meters.get_mut(&Provider::Codex).unwrap().error = None;
        let fresh = state.snapshot_body(at + 1.0);
        assert_eq!(fresh["providers"][0]["codex_credits"]["stale"], false);
        assert_eq!(fresh["codex_accounts"][0]["codex_credits"]["stale"], false);
        assert_eq!(fresh["promotions"][0]["actionable"], true);
        state.meters.get_mut(&Provider::Codex).unwrap().report.as_mut().unwrap().codex_credits.as_mut().unwrap().stale = true;
        assert!(!state.promotions_at(&state.own_readings(at + 1.0), false, at + 1.0)[0].actionable);
        let credits = state.meters.get_mut(&Provider::Codex).unwrap().report.as_mut().unwrap().codex_credits.as_mut().unwrap();
        credits.stale = false; credits.balance = None;
        assert!(!state.promotions_at(&state.own_readings(at + 1.0), false, at + 1.0)[0].actionable, "legacy unknown credit promotions stay non-actionable");
    }

    #[test]
    fn account_benefits_require_recent_successful_unexpired_evidence() {
        let now = now_secs();
        for (provider, id, kind) in [(Provider::Claude, "claude/credit/example", "credit"), (Provider::Codex, "codex/banked-resets", "reset")] {
            for (age, failed, expires, actionable) in [(60.0, false, now + 3_600.0, true),
                (601.0, false, now + 3_600.0, false), (60.0, true, now + 3_600.0, false),
                (60.0, false, now - 1.0, false)] {
                let mut state = engine_state();
                state.settings.enabled = Some(vec![provider]);
                let promo = promotion_from_json(&json!({"id":id,"provider":provider.id(),"kind":kind,"title":"Benefit",
                    "value":"Reported benefit","expires":crate::util::iso(expires),"actionable":true})).unwrap();
                state.meters.insert(provider, Meter { updated_at:Some(now - age), error:failed.then(|| "read failed".into()),
                    report:Some(UsageReport { promotions:vec![promo], ..Default::default() }), ..Default::default() });
                let promotions = state.promotions(&state.own_readings(now), false);
                assert_eq!(promotions.len(), 1, "keep the saved benefit visible");
                assert_eq!(promotions[0].actionable, actionable, "{id}, age={age}, failed={failed}, expiry={expires}");
                assert!(promotions[0].value.starts_with("Reported benefit"));
                if !actionable { assert!(promotions[0].value.contains(if expires <= now { "Expired" } else { "Out of date" })); }
                assert!(state.meters[&provider].report.as_ref().unwrap().promotions[0].actionable, "qualification must not rewrite saved evidence");
                let snapshot = state.snapshot_body(now);
                assert_eq!(snapshot["promotions"][0]["actionable"], actionable);
                assert_eq!(snapshot["providers"][0]["promotions"][0]["actionable"], actionable);
            }
        }
    }

    #[test]
    fn peer_benefits_use_the_origin_read_and_health() {
        let now = now_secs();
        let promo = json!({"id":"claude/credit/example","provider":"claude","kind":"credit","title":"Benefit",
            "value":"$250 unused","expires":crate::util::iso(now + 3_600.0),"actionable":true});
        for case in ["healthy", "old_read", "missing_time", "failed_source", "provider_error", "relay", "unmatched",
            "old_snapshot", "poll_failed", "expired"] {
            let mut state = engine_state();
            let mut provider = claude_provider(now, Some("peer@example.com"), 20.0, if case == "old_read" { 601.0 } else { 60.0 });
            let mut benefit = promo.clone();
            if case == "expired" { benefit["expires"] = json!(crate::util::iso(now - 1.0)); }
            provider["promotions"] = json!([benefit.clone()]);
            match case {
                "missing_time" => provider["updated_at"] = Value::Null,
                "failed_source" => provider["source_unavailable"] = json!(true),
                "provider_error" => provider["error"] = json!("failed"),
                "relay" => provider["source_device"] = json!("another device"),
                "unmatched" => provider["promotions"] = json!([]),
                _ => {}
            }
            let generated = if case == "old_snapshot" { now - 3_601.0 } else { now };
            let doc = json!({"schema":snapshot::SCHEMA,"device":{"id":"PEER","name":"mac"},"generated_at":crate::util::iso(generated),
                "providers":[provider],"promotions":[benefit]});
            state.peers.insert("PEER".into(), Arc::new(Peer::from_doc(doc, now).unwrap()));
            if case == "poll_failed" { state.sync.contacts.insert("PEER".into(), SessionContact { received_at:now, error:Some("offline".into()) }); }
            let promotions = state.promotions(&[], true);
            assert_eq!(promotions.len(), 1);
            assert_eq!(promotions[0].actionable, case == "healthy", "{case}");
            // Displayed peer readings follow the same origin checks, even when the local
            // error is retained for a Renew Sign-in button.
            state.meters.insert(Provider::Claude, Meter { error:Some("local sign-in failed".into()), ..Default::default() });
            let readings = state.readings(now);
            if case == "healthy" {
                assert!(readings[0].error.is_some());
                assert!(state.promotions(&readings, true)[0].actionable);
            } else {
                assert!(state.promotions(&readings, true).iter().all(|p| !p.actionable), "{case}");
            }
        }
    }

    #[test]
    fn a_relayed_reading_is_stale_once_its_own_read_is_older_than_ten_minutes() {
        let now = 2_000_000.0;
        let mut state = engine_state();
        state.meters.insert(Provider::Claude, Meter { error: Some("expired".into()), fix: Some(Fix::RenewClaude), ..Default::default() });
        for (age, status) in [(60.0, "ok"), (600.0, "ok"), (840.0, "stale"), (-600.0, "stale")] {
            // The snapshot is two minutes old; only the reading inside it has aged.
            state.peers.insert("PEER".into(), Arc::new(peer_with(claude_provider(now, Some("peer@example.com"), 30.0, age), now - 120.0)));
            let readings = state.readings(now);
            assert_eq!(readings[0].via.as_deref(), Some("mac"));
            assert_eq!(readings[0].status, status, "read {age} s ago");
            assert_eq!(readings[0].uncertain(now), status != "ok");
            let seats = state.seats(&readings, &[], &[], now);
            assert_eq!(seats[&Provider::Claude][0].stale, status != "ok", "routing treats it as stale too");
        }
        let mut missing = claude_provider(now, Some("peer@example.com"), 30.0, 60.0);
        missing["updated_at"] = Value::Null;
        state.peers.insert("PEER".into(), Arc::new(peer_with(missing, now - 120.0)));
        assert_eq!(state.readings(now)[0].status, "stale", "a reading without a time is never current");
    }

    #[test]
    fn a_relayed_reading_rolls_with_a_reset_announced_after_its_read() {
        let now = 2_000_000.0;
        let mut state = engine_state();
        state.meters.insert(Provider::Claude, Meter { error: Some("expired".into()), fix: Some(Fix::RenewClaude), ..Default::default() });
        // The peer read 90% two minutes ago, so its reading is still current.
        state.peers.insert("PEER".into(), Arc::new(peer_with(claude_provider(now, Some("peer@example.com"), 90.0, 120.0), now - 60.0)));
        assert_eq!(state.readings(now)[0].headline_entry().unwrap().0.window.used, Some(90.0), "no announcement: the peer's figure");
        let announced = UniversalReset { id: "r".into(), provider: Provider::Claude, date: now - 60.0, note: "Reset for everyone".into(), url: None };
        // Codex's announcement never rolls a Claude reading.
        state.universal_resets = vec![UniversalReset { provider: Provider::Codex, ..announced.clone() }];
        assert_eq!(state.readings(now)[0].headline_entry().unwrap().0.window.used, Some(90.0));
        state.universal_resets = vec![announced.clone()];
        let reading = &state.readings(now)[0];
        assert_eq!(reading.via.as_deref(), Some("mac"));
        assert_eq!(reading.headline_entry().unwrap().0.window.used, Some(0.0), "the announcement postdates the peer's read");
        assert_eq!(reading.headline_assumed_reset(), Some(&AssumedReset::Announced(announced.clone())));
        assert_eq!(reading.raw_entries[0].window.used, Some(90.0), "routing keeps the peer's own read");
        // A peer read taken after the announcement is shown as read.
        state.peers.insert("PEER".into(), Arc::new(peer_with(claude_provider(now, Some("peer@example.com"), 12.0, 30.0), now - 10.0)));
        let reading = &state.readings(now)[0];
        assert_eq!(reading.headline_entry().unwrap().0.window.used, Some(12.0));
        assert!(reading.headline_assumed_reset().is_none());
    }

    #[test]
    fn a_relayed_reading_leads_with_this_devices_main_limit() {
        let now = 2_000_000.0;
        let mut provider = claude_provider(now, Some("peer@example.com"), 30.0, 60.0);
        // The sender leads with its model cap and lists the five hours first, with that reset just passed.
        provider["headline"] = json!("fable/weekly_scoped");
        let windows = provider["windows"].as_array_mut().unwrap();
        windows.insert(0, json!({"id": "claude/session", "bucket": "claude", "label": "5 hours", "used_pct": 80.0, "duration_min": 300, "resets_at": crate::util::iso(now - 90.0)}));
        windows.push(json!({"id": "fable/weekly_scoped", "bucket": "fable", "label": "Fable", "used_pct": 100.0, "duration_min": 10080, "resets_at": crate::util::iso(now + 86_400.0)}));
        let peer = peer_with(provider.clone(), now);
        let reading = Reading::from_peer(&provider, &peer, &[], now).unwrap();
        assert_eq!(reading.headline.as_deref(), Some("claude/weekly_all"));
        assert_eq!(reading.headline_entry().unwrap().0.window.used, Some(30.0));
        assert!(!reading.uncertain(now), "another window's passed reset does not make the week uncertain");
    }

    #[test]
    fn a_reading_time_ahead_of_the_clock_is_stale_and_due_at_once() {
        let now = 1_790_445_600.0;
        let state = codex_state(Some("live@example.com"), Some(now + 3.0 * 3_600.0), None);
        assert_eq!(state.readings(now)[0].status, "stale");
        let skewed = codex_state(Some("live@example.com"), Some(now + 200.0), None);
        assert_eq!(skewed.readings(now)[0].status, "ok", "a few minutes of clock skew stay current");

        let attempted = |at: f64| Meter { last_attempt: Some(at), ..Default::default() };
        let due = |at: f64| limit_read_due(&attempted(at), Provider::Codex, now, false, false);
        assert!(due(now + 3.0 * 3_600.0), "the clock moved back: read again now, not when it catches up");
        assert!(!due(now + 1.0) && !due(now - 60.0));
        assert!(due(now - 180.0));
    }

    #[test]
    fn a_missing_main_limit_is_unknown_and_never_routes() {
        let now = 1_790_445_600.0;
        let mut state = codex_state(Some("live@example.com"), Some(now - 60.0), None);
        let report = state.meters.get_mut(&Provider::Codex).unwrap().report.as_mut().unwrap();
        report.entries = vec![Entry { id: "codex_spark/primary".into(), bucket_id: "codex_spark".into(), bucket_name: "Spark".into(),
            window: Window::new(Some(3.0), Some(10_080), Some(now + 86_400.0), None) }];
        let saved = report.clone();
        let readings = state.readings(now);
        assert_eq!(readings[0].headline, None, "a model limit is not Codex's main limit");
        assert!(state.seats(&readings, &[], &[], now).is_empty());
        Arc::make_mut(&mut state.accounts).record(&saved, now - 60.0, None);
        let accounts = state.accounts.accounts.clone();
        assert!(!accounts.is_empty() && state.seats(&[], &accounts, &[], now).is_empty(), "nor for a saved login");
        assert!(accounts[0].windows(now).is_empty());
    }

    #[test]
    fn antigravity_leads_with_the_model_that_has_room() {
        let now = crate::util::parse_timestamp_str("2026-09-26T18:00:00Z").unwrap();
        let report = crate::antigravity::report(include_bytes!("../fixtures/antigravity-status.json")).unwrap();
        assert_eq!(report.preferred_entry().unwrap().id, "antigravity/model-v2/Claude Opus 4.6 (Thinking)", "the export keeps its headline");
        assert_eq!(report.entries.len(), 4, "variant quotas stay separate");
        assert_eq!(report.entries.iter().find(|e| e.window.label() == "Gemini 3.1 Pro (High)").unwrap().window.used, Some(75.0));
        assert_eq!(report.entries.iter().find(|e| e.window.label() == "Gemini 3.1 Pro (Low)").unwrap().window.used, Some(0.0));
        let meter = Meter { report: Some(report.clone()), updated_at: Some(now - 30.0), ..Default::default() };
        let reading = Reading::from_meter(Provider::Antigravity, &meter, now);
        assert_eq!(reading.headline.as_deref(), Some("antigravity/model-v2/Gemini 3.1 Pro (Low)"), "one capped model is not the provider's state");
        assert_ne!(reading.runway(now).unwrap().state, RunwayState::Exhausted);
        let provider = json!({"provider": "antigravity", "status": "ok", "updated_at": crate::util::iso(now - 30.0),
            "headline": "antigravity/model-v2/Claude Opus 4.6 (Thinking)", "windows": report.entries.iter()
                .map(|e| snapshot::window_json(e, e.window.period_name.as_deref().unwrap_or_default())).collect::<Vec<_>>()});
        let peer = peer_with(provider.clone(), now);
        let relayed = Reading::from_peer(&provider, &peer, &[], now).unwrap();
        assert_eq!(relayed.headline.as_deref(), Some("antigravity/model-v2/Gemini 3.1 Pro (Low)"));
        // Every other provider keeps the headline its snapshot names (its main limit).
        let claude = Reading::from_peer(&claude_provider(now, None, 40.0, 30.0), &peer, &[], now).unwrap();
        assert_eq!(claude.headline.as_deref(), Some("claude/weekly_all"));
        // A model past its reset or without a value leads ahead of a capped one.
        let model = |id: &str, used: Option<f64>, reset: Option<f64>| (Entry { id: id.into(), bucket_id: "antigravity".into(),
            bucket_name: "Antigravity".into(), window: crate::model::Window::new(used, None, reset, None) }, id.to_string());
        let capped = model("antigravity/A", Some(100.0), Some(now + 3_600.0));
        let headline = |other| display_headline(Provider::Antigravity, &[capped.clone(), other], &BTreeMap::new(), Some("antigravity/A".into()), now);
        assert_eq!(headline(model("antigravity/B", Some(30.0), Some(now - 60.0))).as_deref(), Some("antigravity/B"));
        assert_eq!(headline(model("antigravity/B", None, None)).as_deref(), Some("antigravity/B"));
        assert_eq!(headline(model("antigravity/B", Some(100.0), Some(now + 7_200.0))).as_deref(), Some("antigravity/A"), "every model a current cap");
        // An unread reset of one model does not hide another model's current reading.
        let report = UsageReport { entries: vec![model("antigravity/A", Some(40.0), Some(now + 3_600.0)).0,
            model("antigravity/B", Some(90.0), Some(now - 60.0)).0], ..Default::default() };
        let meter = Meter { report: Some(report), updated_at: Some(now - 120.0), ..Default::default() };
        let reading = Reading::from_meter(Provider::Antigravity, &meter, now);
        assert!(reading.assumed_resets.contains_key("antigravity/B"));
        assert_eq!(reading.headline.as_deref(), Some("antigravity/A"));
    }

    #[test]
    fn superseded_email_only_logins_are_not_exported() {
        let now = 2_000_000.0;
        let mut state = engine_state();
        let account = |email: &str, account_type: Option<&str>, workspace: Option<&str>, at: f64| CachedAccount {
            email: email.into(), plan: Some("Max 20x".into()), account_type: account_type.map(str::to_string),
            workspace: workspace.map(str::to_string), entries: vec![Entry { id: "claude/weekly_all".into(), bucket_id: "claude".into(),
                bucket_name: "Claude".into(), window: crate::model::Window::new(Some(10.0), Some(10_080), Some(now + 86_400.0), None) }],
            available_reset_count: None, codex_credits: None, updated_at: at, token_usage: None, device: None,
            account_uuid: None, organization_uuid: None, source_unavailable: false, quota_source: None, quota_unconfirmed: false, quota_unconfirmed_at: None, announced_reset_at: None };
        state.claude_accounts = Arc::new(AccountCache::from_accounts(vec![
            account("me@example.com", Some("claude_max"), Some("Studio"), now - 60.0),
            account("ME@example.com", None, None, now - 14.0 * 86_400.0),
            account("solo@example.com", None, None, now - 86_400.0),
        ]));
        let body = state.snapshot_body(now);
        let exported: Vec<(&str, &Value)> = body["claude_accounts"].as_array().unwrap().iter()
            .map(|a| (a["email"].as_str().unwrap(), &a["workspace"])).collect();
        assert_eq!(exported, [("me@example.com", &json!("Studio")), ("solo@example.com", &Value::Null)],
            "the old email-only row of a scoped login is history, not a second login");
        assert_eq!(state.claude_accounts.accounts.len(), 3, "the cache keeps it");
    }

    #[test]
    fn superseded_email_only_login_is_not_listed_or_counted_on_the_card() {
        let now = now_secs();
        let mut state = engine_state();
        let account = |email: &str, account_type: Option<&str>, workspace: Option<&str>, at: f64| CachedAccount {
            email: email.into(), plan: Some("Max 20x".into()), account_type: account_type.map(str::to_string),
            workspace: workspace.map(str::to_string), entries: vec![Entry { id: "claude/weekly_all".into(), bucket_id: "claude".into(),
                bucket_name: "Claude".into(), window: crate::model::Window::new(Some(10.0), Some(10_080), Some(now + 86_400.0), None) }],
            available_reset_count: None, codex_credits: None, updated_at: at, token_usage: None, device: None,
            account_uuid: None, organization_uuid: None, source_unavailable: false, quota_source: None, quota_unconfirmed: false, quota_unconfirmed_at: None, announced_reset_at: None };
        state.claude_accounts = Arc::new(AccountCache::from_accounts(vec![
            account("me@example.com", Some("claude_max"), Some("Studio"), now - 60.0),
            account("ME@example.com", None, None, now - 14.0 * 86_400.0),
            account("solo@example.com", None, None, now - 86_400.0),
        ]));
        let view = crate::view::view(&state, &Value::Null);
        let card = view["cards"].as_array().unwrap().iter().find(|c| c["id"] == "claude").expect("Claude card");
        let mut rows: Vec<(&str, &Value)> = card["accounts"].as_array().unwrap().iter()
            .map(|a| (a["email"].as_str().unwrap(), &a["workspace"])).collect();
        rows.sort_by_key(|(email, _)| *email);
        assert_eq!(rows, [("me@example.com", &json!("Studio")), ("solo@example.com", &Value::Null)],
            "the old email-only row of a scoped login is history, not a second login");
        assert_eq!(card["account_pool"]["total"], 2, "Reading coverage counts logins, not superseded history");
    }

    #[test]
    fn peer_reading_fills_in_when_own_read_failed() {
        let now = 2_000_000.0;
        let mut state = engine_state();
        state.meters.insert(Provider::Claude, Meter { error: Some("expired".into()), fix: Some(Fix::RenewClaude), ..Default::default() });
        state.peers.insert("PEER".into(), Arc::new(peer_with(claude_provider(now, None, 40.0, 60.0), now - 30.0)));
        let readings = state.readings(now);
        assert_eq!(readings[0].via.as_deref(), Some("mac"));
        assert_eq!(readings[0].error.as_deref(), Some("expired"), "own error stays visible");
        assert_eq!(readings[0].headline_entry().unwrap().0.window.used, Some(40.0));
        // The snapshot this PC publishes still carries only its own reading.
        let body = state.snapshot_body(now);
        assert_eq!(body["providers"][0]["status"], "error");
        assert!(body.get("generated_at").is_none());
        assert!(body["claude_accounts"].is_array() && body["activity"]["device_hours"].is_object());
    }

    #[test]
    fn stale_or_failed_verified_claude_headline_accepts_only_its_exact_peer_owner() {
        let now = now_secs();
        for failed in [false, true] {
            let mut state = engine_state();
            let old = now - 650.0;
            let mut report = crate::claude::report(include_bytes!("../fixtures/claude-usage.json"), None).unwrap();
            report.account = Some("old@example.com".into());
            report.account_uuid = Some("acct".into());
            report.organization_uuid = Some("org-a".into());
            state.meters.insert(Provider::Claude, Meter {
                report: Some(report), updated_at: Some(old), error: failed.then(|| "Usage read failed".into()), ..Default::default()
            });
            let peer = |email, org: Option<&str>, age| {
                let mut value = claude_provider(now, Some(email), 40.0, age);
                value["account_uuid"] = json!("ACCT");
                if let Some(org) = org { value["organization_uuid"] = json!(org); }
                Arc::new(peer_with(value, now))
            };
            state.peers.insert("WRONG".into(), peer("old@example.com", Some("org-b"), 10.0));
            state.peers.insert("LEGACY".into(), peer("old@example.com", None, 20.0));
            let readings = state.readings(now);
            assert!(readings[0].via.is_none());
            assert_eq!(readings[0].organization_uuid.as_deref(), Some("org-a"));
            state.peers.insert("EXACT".into(), peer("renamed@example.com", Some("ORG-A"), 30.0));
            let readings = state.readings(now);
            assert_eq!(readings[0].via.as_deref(), Some("mac"));
            assert_eq!(readings[0].account.as_deref(), Some("renamed@example.com"));
        }
    }

    #[test]
    fn cursor_event_snapshot_omits_identity_and_keeps_charge_coverage_separate() {
        let mut state=engine_state(); let now=1_800_000_000.0;
        let subject="private-issuer|synthetic-account";
        let mut row=crate::cursor::ActivityAccount{subject:subject.into(),fetched_through:Some(now),covered_since:Some(now-86400.0),..Default::default()};
        let mut keyer=crate::util::DayKeyer::default();
        row.ledger.record(&mut keyer,now,"synthetic",&crate::activity::Counts{input:7,..Default::default()},None,0.0,0.0);
        row.reported_cost.record(&mut keyer,now,"reported",&crate::activity::Counts{requests:1,cents:0.0,..Default::default()},None,0.0,0.0);
        row.reported_cost.record(&mut keyer,now,"missing",&crate::activity::Counts{requests:1,..Default::default()},None,0.0,0.0);
        state.cursor=Arc::new(row.ledger.clone());state.cursor_fetched_through=Some(now);
        state.cursor_activity_accounts=Arc::new(crate::cursor::ActivityAccounts{version:1,accounts:[(subject.into(),row)].into(),last_selected_subject:Some(subject.into())});
        state.activity_errors.insert("cursor","Synthetic sign-out read error".into());
        let body=state.snapshot_body(now);
        assert!(!body.to_string().contains(subject));
        assert_eq!(body["activity"]["cursor_event_ownership"]["status"],"last-verified-account");
        assert_eq!(body["activity"]["cursor_event_ownership"]["read_error"],"Synthetic sign-out read error");
        assert_eq!(body["activity"]["cursor_reported_cost"]["cents"],0.0);
        assert_eq!(body["activity"]["cursor_reported_cost"]["coverage"],"partial");
        assert_eq!(body["activity"]["cursor_reported_cost"]["missing_events"],1);
    }

    #[test]
    fn snapshot_marks_local_log_coverage_without_inventing_activity() {
        let now = 2_000_000.0;
        let mut state = engine_state();
        let body = state.snapshot_body(now);
        let coverage = &body["activity"]["device_coverage"];
        assert_eq!(coverage, &json!({"claude": {"status": "unknown"}, "codex": {"status": "unknown"}}));

        state.scanned.insert("claude");
        state.scanned.insert("codex");
        assert_eq!(state.device_coverage("claude")["status"], "unknown", "a read flag alone does not certify an interval");
        for provider in ["claude", "codex"] {
            state.scan_stats.insert(provider, ScanStats { coverage_since: Some(now - 400.0 * 86400.0), coverage_through: Some(now), ..Default::default() });
        }
        let body = state.snapshot_body(now);
        assert_eq!(body["activity"]["device_coverage"]["claude"]["status"], "complete");
        assert!(body["activity"]["device_coverage"]["claude"].get("daily").is_none());
        assert_eq!(body["activity"]["device_day_coverage"]["claude"]["status"], "unknown",
            "UTC scan bounds alone cannot certify a civil day");
        assert_eq!(body["activity"]["device_coverage"]["claude"]["hourly"]["since"],
            crate::util::iso(now - crate::activity::HOUR_DAYS as f64 * 86400.0), "hourly evidence is bounded by retention");
        assert_eq!(body["activity"]["device_coverage"]["claude"]["fine"]["since"],
            crate::util::iso(now - crate::activity::FINE_HOURS * 3600.0));
        let proof = crate::scanner::DayCoverage {
            context: crate::activity::DayContext { time_zone: "America/New_York".into(), reconstruction: false },
            since: now - 600.0, through: now,
        };
        state.scan_stats.get_mut("claude").unwrap().day_coverage = Some(proof.clone());
        let body = state.snapshot_body(now);
        assert_eq!(body["activity"]["device_day_coverage"]["claude"], json!({"status":"complete",
            "context":proof.context,"daily":{"since":crate::util::iso(proof.since),"through":crate::util::iso(proof.through)}}));
        assert_eq!(body["activity"]["device"], json!({}), "down-level readers cannot infer dated zero corrections");
        assert_eq!(body["activity"]["device_projects"], json!({}));
        assert!(body["activity"]["device_day_history"]["claude"]["dayBuckets"].as_object().unwrap().is_empty());
        assert!(body["activity"]["device_day_history"].get("codex").is_none(), "disabled providers never publish corrections");

        state.activity_errors.insert("claude", "Unreadable log directory".into());
        state.scan_stats.insert("codex", ScanStats { error: Some("Unreadable log file".into()), ..Default::default() });
        let body = state.snapshot_body(now);
        let coverage = &body["activity"]["device_coverage"];
        assert_eq!(coverage["claude"], json!({"status": "partial", "reason": "Unreadable log directory"}));
        assert_eq!(coverage["codex"], json!({"status": "partial", "reason": "Unreadable log file"}));
        assert_eq!(body["activity"]["device_day_coverage"]["claude"]["status"], "unknown");
        state.scanned.remove("claude");
        assert_eq!(state.snapshot_body(now)["activity"]["device_coverage"]["claude"]["status"], "partial",
            "scan failure stays partial even when no ledger could be published");
    }

    #[test]
    fn snapshot_keeps_recorded_day_bounds_in_qualified_history_only() {
        let mut state = engine_state();
        let mut ledger = Ledger::default();
        let mut keyer = crate::util::DayKeyer::with_zone(Some(jiff::tz::TimeZone::get("GMT").unwrap()));
        ledger.record(&mut keyer, 3600.0, "synthetic", &crate::activity::Counts {
            input: 7, requests: 1, ..Default::default()
        }, Some("Synthetic"), 0.0, 0.0);
        state.claude_log = Arc::new(ledger);
        state.scanned.insert("claude");
        let context = crate::activity::DayContext { time_zone: "GMT".into(), reconstruction: false };
        state.scan_stats.insert("claude", ScanStats { day_coverage: Some(crate::scanner::DayCoverage {
            context: context.clone(), since: 0.0, through: 7200.0,
        }), ..Default::default() });
        let body = state.snapshot_body(7200.0);
        let activity = &body["activity"];
        let history = &activity["device_day_history"]["claude"];
        let buckets = history["dayBuckets"].as_object().unwrap();
        assert_eq!(buckets.len(), 1);
        let bucket = &buckets["gregorian/GMT/recorded/1970-01-01/0.0"];
        assert_eq!(bucket["context"], json!(context));
        assert_eq!(bucket["start"], 0.0);
        assert_eq!(bucket["end"], 86400.0);
        assert_eq!(bucket["models"]["synthetic"]["input"], 7);
        assert_eq!(bucket["projects"]["Synthetic"], 7);
        assert_eq!(history["days"]["1970-01-01"]["synthetic"], bucket["models"]["synthetic"]);
        assert_eq!(activity["device_day_coverage"]["claude"], json!({"status":"complete","context":context,
            "daily":{"since":crate::util::iso(0.0),"through":crate::util::iso(7200.0)}}));
        assert_eq!(activity["device"], json!({}));
        assert_eq!(activity["device_projects"], json!({}));
        assert!(activity["device_coverage"]["claude"].get("daily").is_none());
    }

    fn own_claude(now: f64, account: Option<&str>) -> Meter {
        let mut own = crate::claude::report(include_bytes!("../fixtures/claude-usage.json"), None).unwrap();
        own.account = account.map(str::to_string);
        Meter { report: Some(own), updated_at: Some(now - 120.0), ..Default::default() }
    }

    #[test]
    fn fresher_peer_reading_needs_matching_known_account() {
        let now = 2_000_000.0;
        // Different accounts: keep ours.
        let mut state = engine_state();
        state.meters.insert(Provider::Claude, own_claude(now, Some("a@example.com")));
        state.peers.insert("PEER".into(), Arc::new(peer_with(claude_provider(now, Some("b@example.com"), 5.0, 10.0), now - 10.0)));
        assert!(state.readings(now)[0].via.is_none());
        // Unknown on one side never counts as a match while ours is usable.
        state.meters.insert(Provider::Claude, own_claude(now, None));
        state.peers.insert("PEER".into(), Arc::new(peer_with(claude_provider(now, Some("a@example.com"), 5.0, 10.0), now - 10.0)));
        assert!(state.readings(now)[0].via.is_none());
        // Same account, fresher: the peer's reading wins.
        state.meters.insert(Provider::Claude, own_claude(now, Some("A@example.com")));
        assert_eq!(state.readings(now)[0].via.as_deref(), Some("mac"));
    }

    #[test]
    fn same_email_different_claude_workspace_is_not_the_live_peer_account() {
        let now = 2_000_000.0;
        let mut state = engine_state();
        let mut own = own_claude(now, Some("a@example.com"));
        let report = own.report.as_mut().unwrap();
        report.account_type = Some("claude_for_teams".into());
        report.workspace = Some("Studio".into());
        state.meters.insert(Provider::Claude, own);
        let personal = claude_provider(now, Some("a@example.com"), 5.0, 10.0);
        state.peers.insert("PEER".into(), Arc::new(peer_with(personal, now - 10.0)));
        assert!(state.readings(now)[0].via.is_none(), "missing peer metadata is not the team seat");

        let team = json!({"provider": "claude", "status": "ok", "account": "A@example.com",
            "account_type": "CLAUDE_FOR_TEAMS", "workspace": " studio ",
            "updated_at": crate::util::iso(now - 10.0), "headline": "claude/weekly_all",
            "windows": [{"id": "claude/weekly_all", "bucket": "claude", "label": "Week", "used_pct": 5.0,
                "duration_min": 10080, "resets_at": crate::util::iso(now + 86_400.0)}], "promotions": [], "details": []});
        state.peers.insert("PEER".into(), Arc::new(peer_with(team, now - 10.0)));
        assert_eq!(state.readings(now)[0].via.as_deref(), Some("mac"));
    }

    #[test]
    fn all_plans_supersedes_older_unscoped_identity_but_preserves_distinct_workspaces() {
        let now = now_secs();
        let mut state = engine_state();
        let mut report = crate::claude::report(include_bytes!("../fixtures/claude-usage.json"), Some("Team".into())).unwrap();
        report.account = Some("person@example.com".into());
        report.account_type = None;
        report.workspace = None;
        Arc::make_mut(&mut state.claude_accounts).record(&report, now - 30.0, None);
        let mut scoped = report.clone();
        scoped.account_type = Some("team".into());
        scoped.workspace = Some("North".into());
        Arc::make_mut(&mut state.claude_accounts).record(&scoped, now - 20.0, None);
        scoped.workspace = Some("South".into());
        Arc::make_mut(&mut state.claude_accounts).record(&scoped, now - 10.0, None);
        let view = crate::view::view(&state, &Value::Null);
        let rows = view["burn"]["accounts"].as_array().unwrap();
        assert_eq!(rows.len(), 2, "legacy email-only identity must not create a phantom cohort member");
        assert!(rows.iter().any(|row| row["workspace"] == "North"));
        assert!(rows.iter().any(|row| row["workspace"] == "South"));
        Arc::make_mut(&mut state.claude_accounts).record(&report, now, None);
        let view = crate::view::view(&state, &Value::Null);
        assert_eq!(view["burn"]["accounts"].as_array().unwrap().len(), 3,
            "a newer unscoped reading cannot be assumed to belong to either workspace");
    }

    #[test]
    fn desktop_account_without_a_sign_in_here_shows_the_synced_reading() {
        let now = now_secs();
        let observed = now - 120.0;
        let mut report = crate::claude::report(include_bytes!("../fixtures/claude-usage.json"), Some("Max 5x".into())).unwrap();
        report.account = Some("desk@example.com".into());
        report.account_uuid = Some("uuid-desk".into());
        let mut state = engine_state();
        Arc::make_mut(&mut state.claude_accounts).record(&report, observed, Some("Mac"));
        let synced = state.claude_accounts.peer_reading("UUID-DESK").expect("synced reading by UUID, any case");
        assert_eq!((synced.observed_at, synced.source_device.as_deref()), (Some(observed), Some("Mac")));
        let engine = Engine::new_for_test(state);
        engine.apply_read(Provider::Claude, Ok(synced), None);
        let state = engine.state_copy();
        let meter = &state.meters[&Provider::Claude];
        assert_eq!(meter.updated_at, Some(observed), "the reading keeps its own time, so its age counts");
        assert!(state.claude_accounts.accounts.iter().all(|a| a.device.as_deref() == Some("Mac")), "not re-saved as this PC's account");
        let entry = &meter.report.as_ref().unwrap().entries[0];
        assert!(state.burn.verified(Provider::Claude, entry, None, None).is_empty(), "no burn history from another device's reading");
        let reading = &state.own_readings(now)[0];
        assert_eq!(reading.via.as_deref(), Some("Mac"), "shown as a reading from that device");
        let body = state.snapshot_body(now);
        let claude = body["providers"].as_array().unwrap().iter().find(|p| p["provider"] == "claude").unwrap();
        assert_eq!(claude["source_device"], "Mac", "peers skip it instead of re-importing their own reading");
        assert_eq!(claude["account_uuid"], "uuid-desk");
    }

    #[test]
    fn every_claude_sign_in_is_saved_and_shown_with_its_state() {
        let now = now_secs();
        let mut state = engine_state();
        let report = |email: &str| {
            let mut report = crate::claude::report(include_bytes!("../fixtures/claude-usage.json"), Some("Max 20x".into())).unwrap();
            report.account = Some(email.into());
            report.account_uuid = Some("verified-test-account".into());
            report.organization_uuid = Some("verified-test-organization".into());
            report
        };
        let login = |name: &str| crate::claude::Login { dir: std::path::PathBuf::from(format!(r"C:\x\{name}")), custom: true };
        let identity = |email: &str| Some(crate::claude::Identity { email: email.into(), ..Default::default() });
        let expired = ReadError { message: "Claude sign-in in .claude-work expired".into(), fix: Some(Fix::RenewClaude), login_expired: true, retry_at: None, alternate_login: false, owner_unverified: false };
        let cli_report = report("cli@example.com");
        let cli_identity = crate::claude::Identity { email:"cli@example.com".into(), account_uuid:cli_report.account_uuid.clone(),
            organization_uuid:cli_report.organization_uuid.clone(), ..Default::default() };
        state.claude_logins = vec![
            ClaudeLogin { login: login(".claude"), identity: Some(cli_identity), result: Ok(cli_report), read_at: now, headline: false },
            ClaudeLogin { login: login(".claude-work"), identity: identity("desk@example.com"), result: Err(expired.clone()), read_at: now, headline: true },
        ].into();
        state.claude_basis = Some("Follows Claude Desktop's account".into());
        let engine = Engine::new_for_test(state);
        // A failed headline must still retain the other login's successful burn observations.
        engine.apply_read(Provider::Claude, Err(expired), None);
        let state = engine.state_copy();
        assert_eq!(state.claude_accounts.accounts.len(), 1, "the readable sign-in is saved; the expired one has nothing to save");
        let saved = &state.claude_accounts.accounts[0];
        let owner = crate::burn::claude_series_key(saved.claude_owner().unwrap());
        let history = state.burn.verified(Provider::Claude, &saved.entries[0], Some(&owner), saved.plan.as_deref());
        assert_eq!(history.len(), 1, "successful non-headline Claude logins build identified trajectories");
        assert_eq!(history[0].time, now);
        let view = crate::view::view(&state, &Value::Null);
        let card = &view["cards"][0];
        assert_eq!(card["login_basis"], "Follows Claude Desktop's account");
        assert_eq!(card["fix"]["title"], "Sign in to Claude Code");
        let accounts = card["accounts"].as_array().unwrap();
        assert_eq!(accounts.len(), 2);
        assert_eq!(accounts[0]["email"], "cli@example.com");
        assert_eq!(accounts[0]["login"]["status"], "ok");
        assert_eq!(accounts[0]["current"], false);
        assert_eq!(accounts[1]["email"], "desk@example.com");
        assert_eq!(accounts[1]["current"], true);
        assert_eq!(accounts[1]["login"]["status"], "expired");
        assert_eq!(accounts[1]["login"]["renewable"], true);
        assert_eq!(accounts[1]["login"]["dir"], r"C:\x\.claude-work");
        let burn_accounts = view["burn"]["accounts"].as_array().unwrap();
        assert_eq!(burn_accounts.len(), 1, "an expired login without quota evidence creates no invented cohort member");
        assert_eq!(burn_accounts[0]["account"], "cli@example.com");
        assert_eq!(burn_accounts[0]["windows"][0]["history"].as_array().unwrap().len(), 1);
    }

    #[test]
    fn peers_logins_become_tagged_cached_accounts() {
        let now = 2_000_000.0;
        let mut state = engine_state();
        state.meters.insert(Provider::Claude, own_claude(now, Some("me@example.com")));
        let own_report = state.meters[&Provider::Claude].report.as_ref().unwrap().clone();
        Arc::make_mut(&mut state.claude_accounts).record(&own_report, now - 120.0, None);
        state.peers.insert("PEER".into(), Arc::new(peer_with(claude_provider(now, Some("other@example.com"), 10.0, 60.0), now - 30.0)));
        let accounts = state.merged_accounts_for(Provider::Claude, false);
        let other = accounts.iter().find(|a| a.email == "other@example.com").unwrap();
        assert_eq!(other.device.as_deref(), Some("mac"));
        assert!(accounts.iter().any(|a| a.email == "me@example.com" && a.device.is_none()));
    }

    fn codex_state(account: Option<&str>, updated_at: Option<f64>, error: Option<&str>) -> State {
        let mut state = engine_state();
        state.settings.enabled = Some(vec![Provider::Codex]);
        state.capabilities = Some(Arc::new(serde_json::from_str(routing::BUNDLED).unwrap()));
        let root: Value = serde_json::from_str(include_str!("../fixtures/codex-rate-limits.json")).unwrap();
        let mut report = crate::codex::parse_limits(&root).unwrap();
        report.account = account.map(str::to_string);
        let report = updated_at.map(|_| report);
        state.meters.insert(Provider::Codex, Meter { report, updated_at, error: error.map(str::to_string), ..Default::default() });
        state
    }

    const FAILURE: &str = "The connection to Codex closed before a response arrived.";

    #[test]
    fn failed_read_routes_on_last_good_windows_until_reset() {
        // The fixture's windows reset at 1_790_460_000 and later.
        let now = 1_790_445_600.0;
        let fresh_state = codex_state(Some("live@example.com"), Some(now - 60.0), None);
        let fresh = fresh_state.recommendations("coding", &fresh_state.readings(now), &[], &[], now, 5);
        assert!(!fresh.is_empty() && fresh.iter().all(|r| !r.seat.stale && !r.reason.contains("stale")));

        // (a) Failed fetch, window not reset: the last good read routes, marked stale, at 0.85x.
        let state = codex_state(Some("live@example.com"), Some(now - 60.0), Some(FAILURE));
        let readings = state.readings(now);
        assert_eq!(readings[0].status, "error");
        let picks = state.recommendations("coding", &readings, &[], &[], now, 5);
        assert_eq!(picks.len(), fresh.len(), "a failed read keeps its last good seat");
        for (pick, before) in picks.iter().zip(&fresh) {
            assert!(pick.seat.provider == Provider::Codex && pick.seat.stale && pick.seat.live);
            assert_eq!(pick.seat.remaining, before.seat.remaining);
            assert!(pick.reason.ends_with(" · stale"), "{}", pick.reason);
            let unpenalised = Seat { stale: false, ..pick.seat.clone() };
            assert!((routing::availability(&pick.seat) - routing::availability(&unpenalised) * 0.85).abs() < 1e-9);
        }
        assert_eq!(state.routing_json(&readings, &[], &[], now).unwrap()["recommendations"]["coding"][0]["stale"], true);
        let old = codex_state(Some("live@example.com"), Some(now - 3_600.0), None);
        let old_readings = old.readings(now);
        assert_eq!(old_readings[0].status, "stale");
        assert!(old.seats(&old_readings, &[], &[], now)[&Provider::Codex].iter().all(|s| s.stale), "an old read is stale too");

        // (b) The last good read predates a reset: excluded.
        let later = 1_791_000_000.0;
        assert!(state.seats(&state.readings(later), &[], &[], later).is_empty());

        // (c) Unidentified account: a stale read never routes.
        for account in [None, Some("  ")] {
            let state = codex_state(account, Some(now - 60.0), Some(FAILURE));
            assert!(state.seats(&state.readings(now), &[], &[], now).is_empty());
        }
    }

    #[test]
    fn failed_read_without_history_has_no_seat() {
        // (d) No successful read ever.
        let now = 1_790_445_600.0;
        let state = codex_state(Some("live@example.com"), None, Some(FAILURE));
        let readings = state.readings(now);
        assert!(state.seats(&readings, &[], &[], now).is_empty());
        assert!(state.recommendations("coding", &readings, &[], &[], now, 5).is_empty());
    }

    #[test]
    fn every_bounding_window_limits_live_capacity_and_unknown_stays_unknown() {
        let now = 1_790_445_600.0;
        for error in [None, Some(FAILURE)] {
            let mut state = codex_state(Some("live@example.com"), Some(now - 60.0), error);
            let entries = &mut state.meters.get_mut(&Provider::Codex).unwrap().report.as_mut().unwrap().entries;
            for entry in entries.iter_mut().filter(|e| e.bucket_id == "codex") {
                entry.window.used = Some(if entry.window.duration_min == Some(300) { 100.0 } else { 10.0 });
            }
            let readings = state.readings(now);
            assert_eq!(readings[0].headline_entry().unwrap().0.window.used, Some(10.0), "weekly headline remains mostly unused");
            let seats = state.seats(&readings, &[], &[], now);
            let seat = &seats[&Provider::Codex][0];
            assert_eq!(seat.remaining, 0.0);
            assert_eq!(seat.state, RunwayState::Exhausted);
            assert!(state.recommendations("coding", &readings, &[], &[], now, 5).is_empty(), "exhausted short limit must block every model");
        }
        for used in [None, Some(f64::NAN), Some(-1.0), Some(101.0)] {
            let mut state = codex_state(Some("live@example.com"), Some(now - 60.0), None);
            state.meters.get_mut(&Provider::Codex).unwrap().report.as_mut().unwrap().entries.iter_mut()
                .find(|e| e.bucket_id == "codex" && e.window.duration_min == Some(300)).unwrap().window.used = used;
            assert!(state.seats(&state.readings(now), &[], &[], now).is_empty(), "unknown short limit cannot borrow weekly capacity");
        }
    }

    #[test]
    fn every_bounding_window_needs_its_reset_ahead() {
        // The fixture's 5-hour windows reset at 1_790_460_000; its weekly ones, the headline among them, at 1_790_900_000.
        let now = 1_790_500_000.0;
        for error in [None, Some(FAILURE)] {
            let state = codex_state(Some("live@example.com"), Some(now - 60.0), error);
            let readings = state.readings(now);
            assert!(readings[0].headline_entry().unwrap().0.window.resets_at.unwrap() > now);
            assert!(state.seats(&readings, &[], &[], now).is_empty(), "a passed 5-hour reset excludes the seat ({error:?})");
        }

        // Main windows ahead: GPT-6 Astra's own cap past its 5-hour reset drops only that model.
        for (error, cap_ahead) in [(None, false), (Some(FAILURE), false), (None, true), (Some(FAILURE), true)] {
            let mut state = codex_state(Some("live@example.com"), Some(now - 60.0), error);
            let report = state.meters.get_mut(&Provider::Codex).unwrap().report.as_mut().unwrap();
            for entry in report.entries.iter_mut().filter(|e| cap_ahead || e.bucket_id == "codex") {
                entry.window.resets_at = Some(now + 3_600.0);
            }
            let picks = state.recommendations("coding", &state.readings(now), &[], &[], now, 5);
            assert!(picks.iter().any(|p| p.model == "gpt-6-sol"), "{error:?}: {picks:?}");
            assert_eq!(picks.iter().any(|p| p.model == "gpt-6-astra"), cap_ahead, "{error:?}: {picks:?}");
        }
    }

    fn secondary_claude_state(now: f64) -> State {
        let mut state = engine_state();
        state.capabilities = Some(Arc::new(serde_json::from_str(routing::BUNDLED).unwrap()));
        let mut report = crate::claude::report(include_bytes!("../fixtures/claude-usage.json"), Some("Team".into())).unwrap();
        report.account = Some("same@example.com".into());
        report.account_type = Some("team".into());
        report.workspace = Some("North".into());
        for entry in &mut report.entries {
            entry.window.used = Some(100.0);
            entry.window.resets_at = Some(now + 3_600.0);
        }
        state.meters.insert(Provider::Claude, Meter { report: Some(report.clone()), updated_at: Some(now), ..Default::default() });
        Arc::make_mut(&mut state.claude_accounts).record(&report, now, None);
        report.workspace = Some("South".into());
        for entry in &mut report.entries { entry.window.used = Some(20.0); }
        report.entries.push(Entry { id: "fable/weekly_scoped".into(), bucket_id: "fable".into(), bucket_name: "Fable".into(),
            window: crate::model::Window::new(Some(100.0), Some(10_080), Some(now + 3_600.0), None) });
        Arc::make_mut(&mut state.claude_accounts).record(&report, now - 30.0, None);
        state
    }

    #[test]
    fn secondary_claude_workspace_routes_with_its_own_caps_and_switch_penalty() {
        let now = now_secs();
        let state = secondary_claude_state(now);
        let accounts = state.merged_accounts_for(Provider::Claude, false);
        let picks = state.recommendations("coding", &state.readings(now), &[], &accounts, now, 50);
        assert!(!picks.is_empty(), "an exhausted headline must not hide an available second sign-in");
        assert!(picks.iter().all(|p| p.seat.workspace.as_deref() == Some("South") && !p.seat.live));
        assert!(picks.iter().all(|p| p.model != "claude-fable-5-1"), "secondary account model caps apply too");
        assert!(picks.iter().any(|p| p.model == "claude-opus-5-5"));
        let pick = &picks[0];
        let without_switch = Seat { live: true, ..pick.seat.clone() };
        assert!((routing::availability(&pick.seat) - routing::availability(&without_switch) * 0.9).abs() < 1e-9);
        assert!(pick.reason.contains("(South)") && pick.reason.contains("switch login"));
        let body = state.snapshot_body(now);
        assert_eq!(body["routing"]["recommendations"]["coding"][0]["workspace"], "South");
        let view = crate::view::view(&state, &Value::Null);
        assert_eq!(view["overview"]["picks"][0]["account"], "same (South)", "the panel receives the distinct secondary workspace");
    }

    #[test]
    fn secondary_claude_unknown_exhausted_or_old_limits_are_not_recommended() {
        let now = 1_790_445_600.0;
        for (age, used, reset) in [(601.0, Some(20.0), Some(now + 3_600.0)),
                                  (-1.0, Some(20.0), Some(now + 3_600.0)),
                                  (30.0, None, Some(now + 3_600.0)),
                                  (30.0, Some(100.0), Some(now + 3_600.0)),
                                  (30.0, Some(20.0), Some(now))] {
            let mut state = secondary_claude_state(now);
            let account = Arc::make_mut(&mut state.claude_accounts).accounts.iter_mut().find(|a| a.workspace.as_deref() == Some("South")).unwrap();
            account.updated_at = now - age;
            account.entries[0].window.used = used;
            account.entries[0].window.resets_at = reset;
            let picks = state.recommendations("coding", &state.readings(now), &[], &state.claude_accounts.accounts, now, 50);
            assert!(picks.is_empty(), "age={age} used={used:?} reset={reset:?}: {picks:?}");
        }
    }

    #[test]
    fn same_display_claude_organizations_use_their_own_model_caps() {
        let now = now_secs();
        let mut state = engine_state();
        state.capabilities = Some(Arc::new(serde_json::from_str(routing::BUNDLED).unwrap()));
        for (org, used, fable) in [("org-a", 80.0, 100.0), ("org-b", 25.0, 0.0)] {
            let cap = |id: &str, bucket: &str, label: &str, used| Entry { id: id.into(), bucket_id: bucket.into(),
                bucket_name: label.into(), window: Window::new(Some(used), Some(10_080), Some(now + 3600.0), None) };
            Arc::make_mut(&mut state.claude_accounts).record(&UsageReport {
                account: Some("same@example.com".into()), workspace: Some("Same label".into()),
                account_uuid: Some("acct".into()), organization_uuid: Some(org.into()),
                entries: vec![cap("claude/weekly_all", "claude", "Claude", used), cap("fable/weekly_scoped", "fable", "Fable", fable)],
                ..Default::default()
            }, now, None);
        }
        let picks = state.recommendations("coding", &[], &[], &state.claude_accounts.accounts, now, 100);
        let fable: Vec<_> = picks.iter().filter(|pick| pick.model == "claude-fable-5-1").collect();
        assert_eq!(fable.len(), 1, "the exhausted org must not borrow the other org's Fable allowance");
        assert_eq!(fable[0].seat.remaining, 75.0);
        assert_eq!(picks.iter().filter(|pick| pick.model == "claude-opus-5-5").count(), 2);
    }

    #[test]
    fn failed_secondary_source_stays_stale_in_routing_and_views() {
        let now = now_secs();
        let mut state = secondary_claude_state(now);
        let account = Arc::make_mut(&mut state.claude_accounts).accounts.iter_mut().find(|a| a.workspace.as_deref() == Some("South")).unwrap();
        account.source_unavailable = true;
        let accounts = state.merged_accounts_for(Provider::Claude, false);
        let picks = state.recommendations("coding", &state.readings(now), &[], &accounts, now, 50);
        assert!(!picks.is_empty() && picks.iter().all(|p| p.seat.stale && p.reason.contains("stale")));
        let view = crate::view::view(&state, &Value::Null);
        let rows = view["burn"]["accounts"].as_array().unwrap();
        let row = rows.iter().find(|row| row["workspace"] == "South").unwrap();
        assert_eq!(row["healthy"], false);
        assert_eq!(row["stale"], true);
        let snapshot = state.snapshot_body(now);
        assert_eq!(snapshot["claude_accounts"].as_array().unwrap().iter().find(|a| a["workspace"] == "South").unwrap()["source_unavailable"], true);
        let account = Arc::make_mut(&mut state.claude_accounts).accounts.iter_mut().find(|a| a.workspace.as_deref() == Some("South")).unwrap();
        account.entries[0].window.resets_at = None;
        assert!(state.seats(&state.readings(now), &[], &state.claude_accounts.accounts, now)[&Provider::Claude]
            .iter().all(|seat| seat.workspace.as_deref() != Some("South")), "stale unknown reset cannot be treated as available");
    }

    #[test]
    fn failed_peer_cache_and_desktop_headline_retain_origin_health() {
        let now = now_secs();
        let mut provider = claude_provider(now, Some("peer@example.com"), 30.0, 60.0);
        provider["status"] = json!("error");
        provider["account_uuid"] = json!("uuid-peer");
        provider["account_type"] = json!("team");
        provider["workspace"] = json!("Peer team");
        let mut state = engine_state();
        state.peers.insert("PEER".into(), Arc::new(peer_with(provider, now)));
        let merged = state.merged_accounts_for(Provider::Claude, false);
        assert_eq!(merged.len(), 1);
        assert!(merged[0].source_unavailable);
        assert_eq!(merged[0].account_uuid.as_deref(), Some("uuid-peer"));
        state.claude_accounts = Arc::new(AccountCache::from_accounts(merged));
        let report = state.claude_accounts.peer_reading("uuid-peer").unwrap();
        assert!(report.source_unavailable);
        let engine = Engine::new_for_test(state);
        engine.apply_read(Provider::Claude, Ok(report), None);
        let state = engine.state_copy();
        assert!(state.meters[&Provider::Claude].error.is_some());
        assert_ne!(state.own_readings(now)[0].status, "ok");
        let view = crate::view::view(&state, &Value::Null);
        assert!(view["burn"]["providers"].as_array().unwrap().is_empty(),
            "The current-cycle view excludes an uncertain origin reading");
        let rows = view["burn"]["accounts"].as_array().unwrap();
        assert!(!rows.is_empty(), "Historical account windows remain visible");
        assert!(rows.iter().all(|row| row["healthy"] == false));
    }

    #[test]
    fn quota_archive_is_saved_hourly_and_on_exit_while_burn_history_keeps_every_reading() {
        let engine = Engine::new_for_test(engine_state());
        let start = now_secs() - 7_200.0;
        let window = format!("codex/hourly-{}", uuid::Uuid::new_v4());
        let read = |used: f64, at: f64| {
            let report = UsageReport { account: Some("fixture@example.test".into()), entries: vec![crate::model::Entry {
                id: window.clone(), bucket_id: "codex".into(), bucket_name: "Codex".into(),
                window: crate::model::Window::new(Some(used), Some(10_080), Some(start + 600_000.0), None) }], ..Default::default() };
            Arc::make_mut(&mut engine.lock().burn).record(Provider::Codex, &report, at);
            engine.save_burn(at);
        };
        let points = |file: &str, key: &str| {
            let saved: Value = serde_json::from_slice(&std::fs::read(app_data_dir().join(file)).unwrap()).unwrap();
            saved[key]["codex"][&window].as_array().map_or(0, Vec::len)
        };
        let archived = || points("quota-display-archive-v1.json", "saved");
        let burned = || points("burn-history.json", "samples");
        read(1.0, start);
        assert_eq!((archived(), burned()), (1, 1), "the first save of a run imports at once");
        for minute in 1..=30 { read(1.0 + minute as f64, start + minute as f64 * 60.0); }
        assert_eq!((archived(), burned()), (1, 31), "a crash now loses nothing: burn history has the rest");
        read(50.0, start + 3_600.0);
        assert_eq!((archived(), burned()), (32, 32), "the hourly import takes every reading since the last one");
        read(51.0, start + 3_660.0);
        engine.save_on_exit();
        assert_eq!((archived(), burned()), (33, 33));
    }

    #[test]
    fn running_guard_clears_job_after_panic() {
        let engine = Engine::new_for_test(engine_state());
        engine.lock().running.insert("feed");
        {
            let _guard = RunningGuard { engine: &engine, job: "feed" };
            let _ = catch_unwind(AssertUnwindSafe(|| panic!("boom")));
        }
        assert!(!engine.lock().running.contains("feed"));
    }
}

#[cfg(test)]
impl Engine {
    fn new_for_test(state: State) -> Arc<Engine> {
        Arc::new(Engine { sync_enabled: AtomicBool::new(state.settings.sync_enabled), state: Mutex::new(state), listeners: Mutex::new(vec![]), snapshot: Mutex::new(SnapshotCache::default()), usage_import: Mutex::new(()), claude_reader: Mutex::new(()), claude_ticket: AtomicU64::new(1), quota_writer: Mutex::new(()), burn_writer: Mutex::new(BurnSaveState::default()), cursor_ticket: AtomicU64::new(1), cursor_db_cache: Mutex::new(None), last_state_minute: Mutex::new(None), calibration_runtime: Default::default() })
    }
}

#[cfg(test)]
mod claude_switch_tests {
    use super::*;
    use crate::claude::{AccountContext, Identity, Login};

    fn identity(uuid: &str) -> Identity {
        Identity { email: format!("{uuid}@example.com"), account_uuid: Some(uuid.into()), organization_uuid: Some("synthetic-org".into()), ..Default::default() }
    }

    fn folder(name: &str) -> Login {
        Login { dir: std::path::PathBuf::from(format!(r"C:\Synthetic\{name}")), custom: true }
    }

    fn context(desktop: Option<&str>, accounts: &[&str]) -> AccountContext {
        AccountContext { desktop: desktop.map(str::to_string), pinned: None, revisions: vec![None; accounts.len()],
            logins: accounts.iter().map(|uuid| (folder(uuid), Some(identity(uuid)))).collect() }
    }

    fn report(uuid: &str) -> UsageReport {
        let mut report = crate::claude::report(include_bytes!("../fixtures/claude-usage.json"), Some("Pro".into())).unwrap();
        report.account = Some(format!("{uuid}@example.com"));
        report.account_uuid = Some(uuid.into());
        report
    }

    fn rows(context: &AccountContext, now: f64) -> Vec<ClaudeLogin> {
        context.logins.iter().map(|(login, identity)| ClaudeLogin {
            login: login.clone(), identity: identity.clone(),
            result: Ok(UsageReport {
                organization_uuid: identity.as_ref().unwrap().organization_uuid.clone(),
                ..report(identity.as_ref().unwrap().account_uuid.as_deref().unwrap())
            }),
            read_at: now, headline: false,
        }).collect()
    }

    fn auth_rows(context: &AccountContext, now: f64) -> Vec<ClaudeLogin> {
        let mut result = rows(context, now);
        result[0].result = Err(ReadError::new("Synthetic sign-in expired").with_fix(Fix::RenewClaude));
        result
    }

    fn publish(state: &mut State, context: &AccountContext, now: f64, logins: Vec<ClaudeLogin>, peer: Option<UsageReport>) {
        let generation = state.begin_claude_read(context.clone(), now);
        let batch = ClaudeRead::assemble(context, logins, peer);
        assert!(Engine::commit_claude_read(state, context, generation, batch, now, None));
    }

    #[test]
    fn desktop_switch_clears_old_headline_on_expired_or_failed_new_login_and_keeps_history() {
        let now = now_secs();
        for expired in [true, false] {
            let mut state = test_state();
            let a = context(Some("a"), &["a", "b"]);
            publish(&mut state, &a, now, rows(&a, now), None);
            assert_eq!(state.meters[&Provider::Claude].report.as_ref().unwrap().account_uuid.as_deref(), Some("a"));
            let b = context(Some("b"), &["a", "b"]);
            assert!(state.observe_claude_context(b.clone()));
            assert!(state.claude_refresh_pending);
            assert!(limit_read_due(&state.meters[&Provider::Claude], Provider::Claude, now + 15.0, false, state.claude_refresh_pending));
            assert!(state.meters[&Provider::Claude].report.is_none(), "A's windows disappear before B's read finishes");
            let mut logins = rows(&b, now + 15.0);
            logins[1].result = Err(ReadError { message: "Synthetic B read failed".into(),
                fix: expired.then_some(Fix::RenewClaude), login_expired: expired, retry_at: None, alternate_login: false, owner_unverified: false });
            publish(&mut state, &b, now + 15.0, logins, None);
            let meter = &state.meters[&Provider::Claude];
            assert!(meter.report.is_none() && meter.updated_at.is_none() && meter.error.is_some());
            assert!(state.claude_accounts.accounts.iter().any(|a| a.account_uuid.as_deref() == Some("a")), "A's saved account is retained");
            let view = crate::view::view(&state, &Value::Null);
            assert!(view["cards"][0]["headline"].is_null());
            assert!(view["cards"][0]["account"].is_null());
            assert!(state.claude_logins.iter().any(|row| row.headline && row.identity.as_ref().unwrap().account_uuid.as_deref() == Some("b") && row.result.is_err()));
        }
    }

    #[test]
    fn old_a_read_is_rejected_after_a_b_a_without_meter_cache_or_burn_publication() {
        let now = now_secs();
        let a = context(Some("a"), &["a", "b"]);
        let b = context(Some("b"), &["a", "b"]);
        let mut state = test_state();
        let generation = state.begin_claude_read(a.clone(), now);
        let old = ClaudeRead::assemble(&a, rows(&a, now), None);
        state.observe_claude_context(b);
        state.observe_claude_context(a.clone());
        assert!(!limit_read_due(&state.meters[&Provider::Claude], Provider::Claude, now + 15.0, false, true), "changed selection cannot create a concurrent reader");
        let burn = serde_json::to_value(&*state.burn).unwrap();
        assert!(!Engine::commit_claude_read(&mut state, &a, generation, old, now, None));
        assert!(state.meters[&Provider::Claude].report.is_none());
        assert!(state.claude_accounts.accounts.is_empty() && state.claude_logins.is_empty());
        assert_eq!(serde_json::to_value(&*state.burn).unwrap(), burn);
        assert!(state.claude_refresh_pending, "the one existing worker must retry the newest selection");
        publish(&mut state, &a, now + 15.0, rows(&a, now + 15.0), None);
        assert_eq!(state.meters[&Provider::Claude].report.as_ref().unwrap().account_uuid.as_deref(), Some("a"));
        assert!(!state.claude_refresh_pending);
    }

    #[test]
    fn verified_claude_rename_keeps_one_current_seat_per_owner() {
        let now = now_secs();
        let mut state = test_state();
        let mut selected = context(None, &["a", "b"]);
        let other_org = Identity { organization_uuid: Some("other-org".into()),
            workspace: Some("Other workspace".into()), ..identity("a") };
        selected.logins.push((folder("a-other"), Some(other_org.clone())));
        selected.revisions.push(None);
        let mut current = rows(&selected, now);
        current[0].identity.as_mut().unwrap().email = "renamed@example.com".into();
        current[0].result.as_mut().unwrap().account = Some("renamed@example.com".into());
        current[2].result.as_mut().unwrap().workspace = other_org.workspace;
        for row in &mut current {
            for entry in &mut row.result.as_mut().unwrap().entries {
                entry.window.resets_at = Some(now + 1200.0);
            }
        }

        let renamed = current[0].result.as_ref().unwrap().clone();
        for (email, organization) in [("old@example.com", Some("SYNTHETIC-ORG".into())), ("legacy@example.com", None)] {
            Arc::make_mut(&mut state.claude_accounts).record(&UsageReport {
                account: Some(email.into()), organization_uuid: organization, ..renamed.clone()
            }, now - 1.0, None);
        }
        publish(&mut state, &selected, now, current, None);
        assert_eq!(state.claude_accounts.accounts.len(), 5, "renamed and legacy observations stay saved");
        let projected = state.merged_accounts_for(Provider::Claude, false);
        assert_eq!(projected.len(), 3, "the renamed owner, the separate organization and the unrelated account");
        let seats = state.seats(&state.readings(now), &[], &state.claude_accounts.accounts, now);
        assert_eq!(seats[&Provider::Claude].len(), 3);
        assert_eq!(seats[&Provider::Claude].iter().filter(|seat| seat.live).count(), 1);
        assert!(seats[&Provider::Claude].iter().all(|seat| !matches!(seat.account.as_deref(), Some("old@example.com" | "legacy@example.com"))));
        let snapshot = state.snapshot_body(now);
        assert_eq!(snapshot["providers"][0]["organization_uuid"], "synthetic-org");
        let rows = snapshot["claude_accounts"].as_array().unwrap();
        assert_eq!(rows.len(), 3);
        assert!(rows.iter().any(|row| row["email"] == "renamed@example.com" && row["organization_uuid"] == "synthetic-org"));
        assert!(rows.iter().any(|row| row["account_uuid"] == "a" && row["organization_uuid"] == "other-org"));
    }

    #[test]
    fn unverified_claude_owner_clears_live_usage_and_quarantines_newer_peer_aliases() {
        let now = now_secs();
        let mut state = test_state();
        let mut selected = context(None, &["a", "b"]);
        let other_org = Identity { organization_uuid: Some("other-org".into()),
            workspace: Some("Other workspace".into()), ..identity("a") };
        selected.logins.push((folder("a-other"), Some(other_org.clone())));
        selected.revisions.push(None);
        let make_rows = |at| {
            let mut rows = rows(&selected, at);
            rows[2].result.as_mut().unwrap().workspace = other_org.workspace.clone();
            for row in &mut rows {
                for entry in &mut row.result.as_mut().unwrap().entries {
                    entry.window.resets_at = Some(now + 1200.0);
                }
            }
            rows
        };
        let mut observed = make_rows(now);
        observed[0].identity.as_mut().unwrap().email = "renamed@example.com".into();
        observed[0].result.as_mut().unwrap().account = Some("renamed@example.com".into());
        publish(&mut state, &selected, now, observed, None);
        let mut failed = make_rows(now + 1.0);
        failed[0].result = Err(ReadError::new("Sign in to the selected Claude account.")
            .with_fix(Fix::RenewClaude).with_unverified_owner());
        publish(&mut state, &selected, now + 1.0, failed, None);
        let meter = &state.meters[&Provider::Claude];
        assert!(meter.report.is_none() && meter.updated_at.is_none());
        assert_eq!(meter.fix, Some(Fix::RenewClaude));

        let peer = super::tests::claude_provider(now, Some("unrelated-peer@example.com"), 5.0, 5.0);
        state.peers.insert("OTHER".into(), Arc::new(super::tests::peer_with(peer, now)));
        let card = &crate::view::view(&state, &Value::Null)["cards"][0];
        assert!(card["headline"].is_null());
        assert_eq!(card["fix"]["title"], "Sign in to Claude Code");

        let saved = state.merged_accounts_for(Provider::Claude, false);
        let renamed = saved.iter().find(|row| row.email == "renamed@example.com").unwrap();
        assert!(renamed.source_unavailable && renamed.entries.iter().any(|entry| entry.window.used.is_some()));
        let snapshot = state.snapshot_body(now + 1.0);
        let accounts = snapshot["claude_accounts"].as_array().unwrap();
        let wire = accounts.iter().find(|row| row["email"] == "renamed@example.com").unwrap();
        assert_eq!(wire["source_unavailable"], true);
        assert!(wire["windows"].as_array().unwrap().iter().all(|window| window["used_pct"].is_null()));

        for organization in [None, Some("synthetic-org".into())] {
            let peer_account = CachedAccount { email: "peer-alias@example.com".into(), organization_uuid: organization,
                updated_at: now + 2.0, source_unavailable: false, ..renamed.clone() };
            let doc = json!({"schema": snapshot::SCHEMA, "generated_at": iso(now + 2.0),
                "device": {"id": "peer", "name": "Synthetic"}, "claude_accounts": [snapshot::account_json(&peer_account, false)]});
            let peer = Peer::from_doc(doc, now + 2.0).unwrap();
            assert_eq!(peer.accounts[0].1.organization_uuid, peer_account.organization_uuid);
            assert!(state.claude_saved_owner_unverified(&peer.accounts[0].1));
            state.peers.insert("SAME-OWNER".into(), Arc::new(peer));
            let merged = state.merged_accounts_for(Provider::Claude, false);
            assert!(merged.iter().filter(|row| row.organization_uuid.as_deref() == Some("synthetic-org") && row.account_uuid.as_deref() == Some("a"))
                .all(|row| row.source_unavailable));
            let seats = state.seats(&state.readings(now + 2.0), &[], &merged, now + 2.0);
            let available = &seats[&Provider::Claude];
            // The unrelated peer cannot replace the selected headline, but its independently
            // healthy saved reading remains eligible alongside both healthy local scopes.
            let identities: BTreeSet<_> = available.iter().map(|seat| (seat.account.as_deref(), seat.workspace.as_deref())).collect();
            assert_eq!(available.len(), 3);
            assert_eq!(identities, BTreeSet::from([
                (Some("a@example.com"), Some("Other workspace")),
                (Some("b@example.com"), None),
                (Some("unrelated-peer@example.com"), None),
            ]));
        }
    }

    #[test]
    fn blocked_old_reader_retries_latest_selection_once_before_publishing() {
        use std::sync::atomic::{AtomicUsize, Ordering};
        let a = context(Some("a"), &["a", "b"]);
        let b = context(Some("b"), &["a", "b"]);
        let selected = Arc::new(Mutex::new(a.clone()));
        let calls = Arc::new(AtomicUsize::new(0));
        let engine = Engine::new_for_test(test_state());
        let (started_tx, started_rx) = std::sync::mpsc::channel();
        let (resume_tx, resume_rx) = std::sync::mpsc::channel();
        let worker = {
            let engine = engine.clone();
            let selected = selected.clone();
            let calls = calls.clone();
            std::thread::spawn(move || engine.read_claude_with(|| selected.lock().unwrap().clone(), |context| {
                let attempt = calls.fetch_add(1, Ordering::SeqCst);
                let now = now_secs();
                let mut logins = rows(context, now);
                if attempt == 0 {
                    logins[0].result.as_mut().unwrap().entries[0].window.used = Some(99.0);
                    started_tx.send(()).unwrap();
                    resume_rx.recv_timeout(std::time::Duration::from_secs(5)).unwrap();
                }
                ClaudeRead::assemble(context, logins, None)
            }))
        };
        started_rx.recv_timeout(std::time::Duration::from_secs(5)).unwrap();
        *selected.lock().unwrap() = b.clone();
        engine.lock().observe_claude_context(b);
        *selected.lock().unwrap() = a.clone();
        engine.lock().observe_claude_context(a);
        resume_tx.send(()).unwrap();
        let result = worker.join().unwrap().unwrap();
        assert_eq!(calls.load(Ordering::SeqCst), 2, "one stale read followed by one read of the latest selection");
        assert_ne!(result.entries[0].window.used, Some(99.0));
        let state = engine.lock();
        assert!(!state.meters[&Provider::Claude].refreshing);
        assert!(state.claude_accounts.accounts.iter().all(|account| account.entries[0].window.used != Some(99.0)));
        assert!(state.burn.samples.values().flat_map(|windows| windows.values()).flatten().all(|sample| sample.used != 99.0));
    }

    #[test]
    fn unchanged_identity_waits_for_normal_polling_and_new_link_forces_one_read() {
        let now = now_secs();
        let a = context(Some("a"), &["a"]);
        let mut state = test_state();
        publish(&mut state, &a, now, rows(&a, now), None);
        assert!(!state.observe_claude_context(a.clone()));
        assert!(!state.claude_refresh_pending);
        assert!(!limit_read_due(&state.meters[&Provider::Claude], Provider::Claude, now + 15.0, false, false));
        assert!(limit_read_due(&state.meters[&Provider::Claude], Provider::Claude, now + 300.0, false, false));
        let mut linked = context(Some("a"), &["a", "b"]);
        linked.desktop = Some("b".into());
        state.observe_claude_context(linked.clone());
        publish(&mut state, &linked, now + 30.0, rows(&linked, now + 30.0), None);
        assert!(!state.observe_claude_context(linked));
        assert!(!limit_read_due(&state.meters[&Provider::Claude], Provider::Claude, now + 45.0, false, state.claude_refresh_pending));
    }

    #[test]
    fn unlinked_desktop_has_no_unrelated_fallback_and_matching_peer_keeps_its_time_and_health() {
        let now = now_secs();
        let a = context(Some("a"), &["a"]);
        let b = context(Some("b"), &["a"]);
        let mut state = test_state();
        publish(&mut state, &a, now, rows(&a, now), None);
        publish(&mut state, &b, now + 15.0, rows(&b, now + 15.0), Some(report("c")));
        assert!(state.meters[&Provider::Claude].report.is_none());
        assert!(state.claude_desktop_unlinked);
        assert_eq!(state.claude_desktop_setup.as_ref().map(|(uuid, _)| uuid.as_str()), Some("b"));
        assert!(state.claude_logins.iter().all(|row| !row.headline));
        assert!(state.claude_headline_login().is_none(), "global Renew cannot fall back to A while B needs setup");
        let mut unrelated = super::tests::claude_provider(now, Some("c@example.com"), 10.0, 0.0);
        unrelated["account_uuid"] = json!("c");
        state.peers.insert("OTHER".into(), Arc::new(super::tests::peer_with(unrelated, now)));
        assert!(state.readings(now)[0].headline_entry().is_none(), "generic peer fallback cannot select C while Desktop selects B");
        let mut peer = report("b");
        peer.observed_at = Some(now - 120.0);
        peer.source_device = Some("Synthetic peer".into());
        peer.source_unavailable = true;
        publish(&mut state, &b, now + 30.0, rows(&b, now + 30.0), Some(peer));
        let meter = &state.meters[&Provider::Claude];
        assert_eq!(meter.updated_at, Some(now - 120.0));
        assert!(meter.error.is_some());
        assert_eq!(state.readings(now)[0].account.as_deref(), Some("b@example.com"));
        assert!(state.claude_accounts.accounts.iter().all(|a| a.account_uuid.as_deref() != Some("c")));
    }

    #[test]
    fn without_desktop_a_pinned_account_keeps_priority_when_its_working_duplicate_wins() {
        let now = now_secs();
        let mut context = context(None, &["a", "b"]);
        context.pinned = Some(folder("b").key());
        let mut logins = rows(&context, now);
        let mut working = logins[1].clone();
        working.login = folder("b-working");
        context.logins.push((working.login.clone(), working.identity.clone()));
        logins[1] = working;
        let batch = ClaudeRead::assemble(&context, logins, None);
        assert_eq!(batch.result.unwrap().account_uuid.as_deref(), Some("b"));
        assert_eq!(batch.logins.iter().find(|row| row.headline).unwrap().login, folder("b-working"));
        assert_eq!(batch.basis, "Pinned in settings");
    }

    #[test]
    fn later_profile_capture_wins_if_the_finishing_read_returns_older_files() {
        let now = now_secs();
        let mut old = context(Some("a"), &["a", "b"]);
        let root = std::env::temp_dir().join(format!("meter-claude-overlap-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir(&root).unwrap();
        old.logins[0].0 = Login { dir: root.clone(), custom: true };
        std::fs::write(root.join(".credentials.json"), b"new synthetic profile revision").unwrap();
        let mut revised = old.clone();
        revised.revisions[0] = revised.logins[0].0.revision();

        let engine = Engine::new_for_test(test_state());
        let loads = std::cell::Cell::new(0);
        let result = engine.read_claude_with(|| {
            loads.set(loads.get() + 1);
            if loads.get() == 2 {
                let newer = engine.capture_claude_context(|| revised.clone());
                engine.lock().observe_claude_capture(newer);
            }
            old.clone()
        }, |context| ClaudeRead::assemble(context, rows(context, now), None));

        assert!(result.is_err());
        assert_eq!(loads.get(), 2, "a revision change cannot trigger another provider request");
        let state = engine.lock();
        assert_eq!(state.claude_context.as_deref(), Some(&revised));
        assert!(state.claude_logins[0].result.is_err());
        assert!(state.claude_logins[1].result.is_ok());
        assert!(!state.claude_refresh_pending);
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn revision_only_changes_preserve_selection_and_reject_stale_actions_without_poll_churn() {
        let now = now_secs();
        let mut a = context(Some("a"), &["a", "b"]);
        let root = std::env::temp_dir().join(format!("meter-claude-revision-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir(&root).unwrap();
        a.logins[0].0 = Login { dir: root.clone(), custom: true };
        let mut state = test_state();
        publish(&mut state, &a, now, auth_rows(&a, now), None);
        let action = state.claude_action_generation();
        let dir = a.logins[0].0.key();
        assert!(state.claude_renewal_target(Some(&dir), &action).is_some());

        std::fs::write(root.join(".claude.json"), b"{}").unwrap();
        let mut config_rewrite = a.clone();
        config_rewrite.revisions[0] = a.logins[0].0.revision();
        assert!(state.observe_claude_context(config_rewrite.clone()));
        assert!(state.claude_renewal_target(Some(&dir), &action).is_none());
        assert!(!state.claude_refresh_pending && state.claude_logins[0].can_sign_in());

        std::fs::write(root.join(".credentials.json"), b"synthetic update").unwrap();
        let mut changed = config_rewrite.clone();
        changed.revisions[0] = changed.logins[0].0.revision();
        assert!(state.observe_claude_context(changed.clone()));
        assert!(!state.claude_refresh_pending && !state.claude_logins[0].can_sign_in());
        assert!(state.claude_logins[1].result.is_ok(), "secondary owned reading stays visible");
        let mut batch = ClaudeRead::assemble(&config_rewrite, rows(&config_rewrite, now), None);
        batch.discard_revised_profiles(&config_rewrite, &changed);
        assert!(batch.logins[0].result.is_err() && batch.logins[1].result.is_ok());
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn cooldown_never_releases_a_manual_sign_in_action_even_with_the_same_selection() {
        let now = now_secs();
        let context = context(Some("a"), &["a", "b"]);
        let mut state = test_state();
        let mut logins = rows(&context, now);
        logins[0].result = Err(ReadError { retry_at: Some(now + 600.0), ..ReadError::new("Retry after the provider cooldown") });
        publish(&mut state, &context, now, logins, None);
        assert!(state.claude_renewal_target(None, &state.claude_action_generation()).is_none());
        let view = crate::view::view(&state, &Value::Null);
        let claude = view["cards"].as_array().unwrap().iter().find(|card| card["id"] == "claude").unwrap();
        assert!(claude["fix"].is_null());
        assert_eq!(claude["retry_at"], iso(now + 600.0));
        let cooldown = claude["accounts"].as_array().unwrap().iter()
            .find(|row| row["login"]["status"] == "cooldown").unwrap();
        assert_eq!(cooldown["login"]["retry_at"], iso(now + 600.0));
    }

    #[test]
    fn late_manual_renewal_error_cannot_attach_to_a_new_account_using_the_same_folder() {
        let now = now_secs();
        let a = context(Some("a"), &["a"]);
        let mut state = test_state();
        publish(&mut state, &a, now, auth_rows(&a, now), None);
        let target = state.claude_renewal_target(None, &state.claude_action_generation()).unwrap();
        let old_folder = target.login.clone();
        let mut b = context(Some("b"), &["b"]);
        b.logins[0].0 = old_folder.clone();
        state.observe_claude_context(b.clone());
        assert!(state.claude_headline_login().is_none(), "a stale global Renew action has no old default to launch");
        publish(&mut state, &b, now + 15.0, rows(&b, now + 15.0), None);
        assert!(!state.apply_claude_renewal_error(&target, ReadError::new("Late A renewal failure")));
        let meter = &state.meters[&Provider::Claude];
        assert!(meter.error.is_none());
        assert_eq!(meter.report.as_ref().unwrap().account_uuid.as_deref(), Some("b"));
    }

    #[test]
    fn response_identity_must_match_the_captured_folder_identity_before_publication() {
        let now = now_secs();
        let b = context(Some("b"), &["b"]);
        let mut state = test_state();
        let generation = state.begin_claude_read(b.clone(), now);
        let mut logins = rows(&b, now);
        logins[0].result = Ok(report("a"));
        let batch = ClaudeRead::assemble(&b, logins, None);
        assert!(!Engine::commit_claude_read(&mut state, &b, generation, batch, now, None));
        assert!(state.meters[&Provider::Claude].report.is_none());
        assert!(state.claude_accounts.accounts.is_empty() && state.burn.samples.is_empty());
    }

    #[test]
    fn manual_renewal_selected_for_a_is_rejected_if_b_publishes_before_dispatch() {
        let now = now_secs();
        for explicit_folder in [false, true] {
            let a = context(Some("a"), &["a"]);
            let mut state = test_state();
            publish(&mut state, &a, now, auth_rows(&a, now), None);
            let dir = folder("a").key();
            let generation = state.claude_action_generation();
            let target = state.claude_renewal_target(explicit_folder.then_some(dir.as_str()), &generation).unwrap();
            let mut b = context(Some("b"), &["b"]);
            b.logins[0].0 = target.login.clone();
            publish(&mut state, &b, now + 1.0, auth_rows(&b, now + 1.0), None);
            assert!(state.claude_renewal_target(Some(&dir), &generation).is_none(), "a rendered A button cannot dispatch B");
            publish(&mut state, &b, now + 2.0, rows(&b, now + 2.0), None);
            let engine = Engine::new_for_test(state);
            let result = engine.renew_target_with(&target, || b.clone(), |_| panic!("an A action must not read B's usage or launch B's CLI"));
            assert!(result.is_none());
            let state = engine.lock();
            let meter = &state.meters[&Provider::Claude];
            assert_eq!(meter.report.as_ref().unwrap().account_uuid.as_deref(), Some("b"));
            assert!(meter.error.is_none());
            assert_eq!(target.identity.as_ref().unwrap().account_uuid.as_deref(), Some("a"));
            assert!(target.generation < state.claude_generation, "captured A target never adopts B's generation at dispatch");
        }
    }

    #[test]
    fn switch_during_manual_renewal_rejects_error_completion_for_reused_folder() {
        let now = now_secs();
        let a = context(Some("a"), &["a"]);
        let mut state = test_state();
        publish(&mut state, &a, now, auth_rows(&a, now), None);
        let target = state.claude_renewal_target(None, &state.claude_action_generation()).unwrap();
        let mut b = context(Some("b"), &["b"]);
        b.logins[0].0 = target.login.clone();
        let selected = std::cell::RefCell::new(a);
        let engine = Engine::new_for_test(state);
        let result = engine.renew_target_with(&target, || selected.borrow().clone(), |_| {
            *selected.borrow_mut() = b.clone();
            publish(&mut engine.lock(), &b, now + 1.0, rows(&b, now + 1.0), None);
            Some(Err(ReadError::new("Late A renewal failure")))
        });
        assert!(result.is_none());
        let state = engine.lock();
        assert!(state.meters[&Provider::Claude].error.is_none());
        assert_eq!(state.meters[&Provider::Claude].report.as_ref().unwrap().account_uuid.as_deref(), Some("b"));
    }
}

#[cfg(test)]
mod recording_cache_tests {
    use super::*;
    use crate::model::Window;
    #[test]
    fn cursor_owned_writers_merge_other_accounts_and_reject_stale_or_busy_publication() {
        let dir=std::env::temp_dir().join(format!("cursor-owned-lock-{}",uuid::Uuid::new_v4()));
        std::fs::create_dir(&dir).unwrap();let path=dir.join("activity-cursor.accounts-v1.json");
        let history=|subject:&str,time:f64,tokens:i64| {
            let mut row=crate::cursor::ActivityAccount{subject:subject.into(),fetched_through:Some(time),covered_since:Some(0.0),..Default::default()};
            row.ledger.add("retained","synthetic",&crate::activity::Counts{input:tokens,..Default::default()});
            crate::cursor::ActivityAccounts{version:1,accounts:[(subject.into(),row)].into(),last_selected_subject:Some(subject.into())}
        };
        let empty=crate::cursor::ActivityAccounts::default();let a=history("A",1.0,10);let b=history("B",2.0,20);
        let a_base=commit_cursor_accounts_at(&path,&a,&empty,||Ok(())).unwrap().unwrap();
        let b_base=commit_cursor_accounts_at(&path,&b,&empty,||Ok(())).unwrap().unwrap();
        assert_eq!(b_base.accounts.len(),2);
        let newer=history("A",3.0,30);
        commit_cursor_accounts_at(&path,&newer,&a_base,||Ok(())).unwrap().unwrap();
        let bytes=std::fs::read(&path).unwrap();
        assert!(commit_cursor_accounts_at(&path,&history("A",2.0,15),&a_base,||Ok(())).unwrap().is_err());
        assert!(commit_cursor_accounts_at(&path,&history("A",4.0,40),&a_base,||Ok(())).unwrap().is_err());
        assert_eq!(std::fs::read(&path).unwrap(),bytes);
        let mut next=b_base.clone();next.accounts.insert("B".into(),history("B",5.0,50).accounts.remove("B").unwrap());
        let merged=commit_cursor_accounts_at(&path,&next,&b_base,||Ok(())).unwrap().unwrap();
        assert!(merged.accounts["A"]==newer.accounts["A"]);assert_eq!(merged.accounts["B"].fetched_through,Some(5.0));
        let lock=CursorCacheLock::acquire(&path).unwrap();
        assert!(commit_cursor_accounts_at(&path,&merged,&merged,||Ok(())).unwrap().is_err());drop(lock);
        let before=std::fs::read(&path).unwrap();
        assert!(commit_cursor_accounts_at(&path,&merged,&merged,|| {
            assert!(std::fs::read_dir(&dir).unwrap().flatten().any(|e|e.path().extension().is_some_and(|ext|ext=="tmp")));
            Err(ReadError::new("Synthetic cancellation/session change"))
        }).is_err());
        assert_eq!(std::fs::read(&path).unwrap(),before);
        assert!(!std::fs::read_dir(&dir).unwrap().flatten().any(|e|e.path().extension().is_some_and(|ext|ext=="tmp")));
        let blocked=dir.join("blocked.accounts-v1.json");
        let failed=commit_cursor_accounts_at(&blocked,&a,&empty,||{std::fs::create_dir(&blocked).unwrap();Ok(())});
        assert!(failed.unwrap().is_err());
        assert!(!std::fs::read_dir(&dir).unwrap().flatten().any(|e|e.path().extension().is_some_and(|ext|ext=="tmp")));
        assert_eq!(std::fs::read(&path).unwrap(),before);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn cursor_owned_cache_is_separate_bounded_and_preserves_failed_writes() {
        let dir=std::env::temp_dir().join(format!("aimeter-cursor-owned-{}",uuid::Uuid::new_v4()));
        std::fs::create_dir(&dir).unwrap();
        let legacy=dir.join("activity-cursor.json"); let original=b"retained unowned source bytes";
        std::fs::write(&legacy,original).unwrap(); let path=dir.join("activity-cursor.accounts-v1.json");
        let mut history=crate::cursor::ActivityAccounts::default();
        for subject in ["issuer-A|same-user","issuer-B|same-user"] {
            let mut row=crate::cursor::ActivityAccount{subject:subject.into(),..Default::default()};
            row.ledger.add("retained-label","synthetic",&crate::activity::Counts{input:7,..Default::default()});
            history.accounts.insert(subject.into(),row);
        }
        history.last_selected_subject=Some("issuer-B|same-user".into());
        save_cursor_accounts_at(&path,&history).unwrap();
        let saved=std::fs::read(&path).unwrap(); let restored=load_cursor_accounts_at(&path).unwrap();
        assert_eq!(restored.accounts.len(),2); assert_eq!(restored.last_selected_subject,history.last_selected_subject);
        assert_eq!(std::fs::read(&legacy).unwrap(),original);
        let rejected=commit_cursor_accounts_at(&path,&history,&history,||Err(ReadError::new("Synthetic session switched during preparation")));
        assert!(rejected.is_err());assert_eq!(std::fs::read(&path).unwrap(),saved,"Rejected publication never changes durable history");
        history.version=999;assert!(save_cursor_accounts_at(&path,&history).is_err());
        assert_eq!(std::fs::read(&path).unwrap(),saved);
        std::fs::write(&path,b"malformed").unwrap();assert!(load_cursor_accounts_at(&path).is_err());
        assert_eq!(std::fs::read(&path).unwrap(),b"malformed");
        let large=std::fs::File::create(&path).unwrap();large.set_len(crate::util::DAY_CACHE_LIMIT as u64+1).unwrap();
        assert!(load_cursor_accounts_at(&path).is_err());
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn newer_cursor_generation_clears_omitted_daily_dimensions() {
        let dir=std::env::temp_dir().join(format!("aimeter-cursor-correction-{}",uuid::Uuid::new_v4()));
        std::fs::create_dir(&dir).unwrap();
        let path=dir.join("activity-cursor.json");
        let mut ledger=Ledger::default();
        ledger.add("counts-only","synthetic",&crate::activity::Counts{input:200,..Default::default()});
        ledger.add_project("counts-only","Stale",200);
        ledger.add("projects-only","synthetic",&crate::activity::Counts{input:80,..Default::default()});
        let mut cache=CursorCache{ledger,fetched_through:None,covered_since:None,day_coverage:None};
        std::fs::write(&path,serde_json::to_vec(&cache).unwrap()).unwrap();
        let mut saved=load_cursor_cache_at(&path).unwrap();
        saved.ledger.overlapping_legacy_days=saved.ledger.days.clone();
        saved.ledger.overlapping_legacy_projects=saved.ledger.projects.clone();
        saved.ledger.overlapping_legacy_projects.insert("omitted".into(),[("Keep".into(),7)].into());
        save_cursor_cache_at(&path,&saved).unwrap();
        cache.ledger.days.get_mut("counts-only").unwrap().get_mut("synthetic").unwrap().input=10;
        cache.ledger.days.remove("projects-only");
        cache.ledger.projects.clear();
        cache.ledger.add_project("projects-only","New zero",0);
        let bytes=serde_json::to_vec(&cache).unwrap();
        std::fs::write(&path,&bytes).unwrap();
        let loaded=load_cursor_cache_at(&path).unwrap();
        assert_eq!(loaded.ledger.overlapping_legacy_days["counts-only"]["synthetic"].input,10);
        assert!(!loaded.ledger.overlapping_legacy_projects.contains_key("counts-only"));
        assert!(!loaded.ledger.overlapping_legacy_days.contains_key("projects-only"));
        assert_eq!(loaded.ledger.overlapping_legacy_projects["projects-only"]["New zero"],0);
        assert_eq!(loaded.ledger.overlapping_legacy_projects["omitted"]["Keep"],7);
        assert_eq!(std::fs::read(&path).unwrap(),bytes,"load preserves source bytes");
        save_cursor_cache_at(&path,&loaded).unwrap();
        assert_eq!(load_cursor_cache_at(&path).unwrap().ledger,loaded.ledger);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn cursor_migration_does_not_write_on_load_and_save_preserves_original() {
        let dir=std::env::temp_dir().join(format!("aimeter-cursor-day-{}",uuid::Uuid::new_v4()));
        std::fs::create_dir(&dir).unwrap(); let path=dir.join("activity-cursor.json");
        let mut ledger=Ledger::default(); ledger.add("raw-label","synthetic",&crate::activity::Counts{input:7,requests:1,..Default::default()});
        let cache=CursorCache{ledger,fetched_through:Some(1000.0),covered_since:Some(500.0),day_coverage:None};
        let bytes=serde_json::to_vec(&cache).unwrap(); std::fs::write(&path,&bytes).unwrap();
        let loaded=load_cursor_cache_at(&path).unwrap();
        assert!(!path.with_extension("day-v1.json").exists()); assert_eq!(std::fs::read(&path).unwrap(),bytes);
        assert_eq!(loaded.ledger.days,cache.ledger.days);
        save_cursor_cache_at(&path,&loaded).unwrap();
        assert_eq!(std::fs::read(&path).unwrap(),bytes); assert_eq!(load_cursor_cache_at(&path).unwrap().ledger,loaded.ledger);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn meter_shows_reset_even_when_read_failed_without_connection() {
        let now = 1_790_454_000.0;
        let announced = UniversalReset {
            id: "2".into(),
            provider: Provider::Codex,
            date: now - 30.0,
            note: "Reset everyone".into(),
            url: None,
        };
        let session = Entry {
            id: "session".into(),
            bucket_id: "codex".into(),
            bucket_name: "Codex".into(),
            window: Window::new(Some(30.0), Some(300), Some(now + 3_600.0), Some("5 hours".into())),
        };
        let week = Entry {
            id: "week".into(),
            bucket_id: "codex".into(),
            bucket_name: "Codex".into(),
            window: Window::new(Some(80.0), Some(10_080), Some(now - 60.0), Some("Week".into())),
        };
        let report = UsageReport {
            entries: vec![week, session.clone()],
            ..Default::default()
        };

        let mut codex = Meter::default();
        codex.report = Some(report);
        codex.updated_at = Some(announced.date - 60.0);
        codex.error = Some("Could not read usage limits. Try again shortly.".into());

        // Prior to universal reset announced, the week window is locally rolled because its reset passed.
        let (shown, _) = codex.projection(now).unwrap();
        assert_eq!(shown.preferred_entry().unwrap().id, "week");
        assert_eq!(shown.preferred_entry().unwrap().window.used, Some(0.0));
        assert_eq!(codex.headline_assumed_reset(now), Some(AssumedReset::Scheduled(now - 60.0)));
        assert!(!codex.uncertain(now), "A reset meter is not shown as last-known usage");
        assert_eq!(codex.report.as_ref().unwrap().entries[0].window.used, Some(80.0), "The provider's reading is unchanged");
        assert!(codex.reset_pending(now), "The read itself still awaits confirmation");

        // When universal reset is announced:
        codex.universal_reset = Some(announced.clone());
        assert!(codex.awaits_universal_reset());
        let (shown_univ, assumed_univ) = codex.projection(now).unwrap();
        assert_eq!(assumed_univ.get("session"), Some(&AssumedReset::Announced(announced.clone())));
        assert_eq!(shown_univ.entries[1].window.used, Some(0.0));
        assert_eq!(codex.headline_assumed_reset(now), Some(AssumedReset::Announced(announced)));

        // A read after the reset shows real usage again
        codex.updated_at = Some(now);
        codex.error = None;
        codex.report = Some(UsageReport { entries: vec![session], ..Default::default() });
        assert!(!codex.awaits_universal_reset());
        assert_eq!(codex.headline_assumed_reset(now), None);
        let (fresh_shown, _) = codex.projection(now).unwrap();
        assert_eq!(fresh_shown.preferred_entry().unwrap().window.used, Some(30.0), "A read after the reset shows real usage again");
    }

    #[test]
    fn engine_apply_universal_resets_updates_meters_and_reloads_offline() {
        let mut state = test_state();
        state.settings.enabled = Some(vec![Provider::Codex, Provider::Claude]);
        let engine = Engine::new_for_test(state);

        let now = 1_790_454_000.0;
        let resets = vec![
            UniversalReset {
                id: "1".into(),
                provider: Provider::Claude,
                date: now - 30.0,
                note: "Reset all accounts".into(),
                url: None,
            },
            UniversalReset {
                id: "2".into(),
                provider: Provider::Codex,
                date: now - 60.0,
                note: "Reset everyone".into(),
                url: None,
            },
        ];

        engine.apply_universal_resets(resets.clone());
        assert_eq!(engine.lock().meters[&Provider::Codex].universal_reset, Some(resets[1].clone()));
        assert_eq!(engine.lock().meters[&Provider::Claude].universal_reset, Some(resets[0].clone()));
    }
}
