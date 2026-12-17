//! A durable gate for Claude Code's profile and usage endpoints. It stores only hashed account/organization
//! identifiers, retry deadlines and in-flight leases. Provider requests run outside the file lock.

use crate::http::UsageResponse;
use crate::model::ReadError;
use crate::quota_accounts::CacheLock;
use crate::util::{app_data_dir, atomic_write, reset_date};
use chrono::NaiveDateTime;
use serde::{Deserialize, Serialize};
use std::fs::{self, File};
use std::io::{self, Read};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{Duration, Instant, UNIX_EPOCH};
use uuid::Uuid;

const RECOVERY: f64 = 3_600.0;
const HISTORY: f64 = 7.0 * 86_400.0;
const MAX_BYTES: u64 = 262_144;
/// Longest provider retry window honored; matches the Mac `ClaudeUsageCooldown.maximumRetryDelay`.
const MAX_RETRY_DELAY: f64 = 86_400.0;
static UNSAVED: Mutex<Vec<(PathBuf, Entry)>> = Mutex::new(Vec::new());

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Owner {
    account: Option<[u8; 32]>,
    organization: Option<[u8; 32]>,
}

impl Owner {
    pub(crate) fn new(account: Option<&str>, organization: Option<&str>) -> Self {
        let digest = |id: Option<&str>| {
            let text = id?.trim().to_ascii_lowercase();
            if text.is_empty() { return None; }
            sha256(text.as_bytes())
        };
        Self { account: digest(account), organization: digest(organization) }
    }

    fn matches(&self, other: &Self) -> bool {
        let differs = |a, b| matches!((a, b), (Some(a), Some(b)) if a != b);
        !differs(self.account, other.account) && !differs(self.organization, other.organization)
    }
}

#[cfg(windows)]
pub(crate) fn sha256(input: &[u8]) -> Option<[u8; 32]> {
    use std::{ffi::c_void, ptr};
    type Handle = *mut c_void;
    #[link(name = "bcrypt")]
    extern "system" {
        fn BCryptOpenAlgorithmProvider(handle: *mut Handle, id: *const u16, implementation: *const u16, flags: u32) -> i32;
        fn BCryptHash(handle: Handle, secret: *const u8, secret_len: u32, input: *const u8,
                      input_len: u32, output: *mut u8, output_len: u32) -> i32;
        fn BCryptCloseAlgorithmProvider(handle: Handle, flags: u32) -> i32;
    }
    let input_len = u32::try_from(input.len()).ok()?;
    let algorithm = [83u16, 72, 65, 50, 53, 54, 0]; // "SHA256"
    let mut handle = ptr::null_mut();
    let mut digest = [0; 32];
    // The algorithm is NUL-terminated. Both buffers stay live through the synchronous calls.
    unsafe {
        if BCryptOpenAlgorithmProvider(&mut handle, algorithm.as_ptr(), ptr::null(), 0) < 0 { return None; }
        let result = BCryptHash(handle, ptr::null(), 0, input.as_ptr(), input_len, digest.as_mut_ptr(), 32);
        BCryptCloseAlgorithmProvider(handle, 0);
        (result >= 0).then_some(digest)
    }
}

#[cfg(target_os = "macos")]
pub(crate) fn sha256(input: &[u8]) -> Option<[u8; 32]> {
    // The macOS development build uses the platform implementation as well.
    extern "C" { fn CC_SHA256(input: *const u8, length: u32, digest: *mut u8) -> *mut u8; }
    let mut digest = [0; 32];
    let length = u32::try_from(input.len()).ok()?;
    // CommonCrypto reads exactly length bytes and writes a 32-byte SHA-256 digest.
    unsafe { CC_SHA256(input.as_ptr(), length, digest.as_mut_ptr()); }
    Some(digest)
}

#[cfg(not(any(windows, target_os = "macos")))]
pub(crate) fn sha256(_input: &[u8]) -> Option<[u8; 32]> { None }

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Entry {
    owner: Owner,
    until: f64,
    failures: u32,
}

#[derive(Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Pending {
    id: String,
    owner: Owner,
    started: f64,
}

#[derive(Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Registry {
    entries: Vec<Entry>,
    pending: Vec<Pending>,
}

impl Registry {
    fn valid(&self) -> bool {
        self.entries.len() <= 256 && self.pending.len() <= 128
            && self.entries.iter().all(|entry| entry.until.is_finite() && (1..=5).contains(&entry.failures))
            && self.pending.iter().all(|item| item.started.is_finite()
                && Uuid::parse_str(&item.id).is_ok_and(|id| id.to_string() == item.id))
    }

    fn recover(&mut self, directory: &Path, now: f64, clean_up: &mut Vec<PathBuf>) {
        self.entries.retain(|entry| entry.until + HISTORY >= now);
        self.pending.retain(|item| {
            let path = lease_path(directory, &item.id);
            let Ok(mut lease) = CacheLock::acquire_file(&path) else { return true };
            let observed = lease.read_lease(128).ok()
                .and_then(|bytes| serde_json::from_slice::<f64>(&bytes).ok())
                .filter(|until| until.is_finite());
            clean_up.push(path);
            let until = observed.unwrap_or_default().max(item.started + RECOVERY);
            if until > now {
                upsert(&mut self.entries, Entry { owner: item.owner.clone(), until, failures: 5 });
            }
            false
        });
    }
}

fn upsert(entries: &mut Vec<Entry>, mut next: Entry) {
    if let Some(entry) = entries.iter_mut().find(|entry| entry.owner == next.owner) {
        next.until = next.until.max(entry.until);
        next.failures = next.failures.max(entry.failures);
        *entry = next;
    } else {
        entries.push(next);
    }
}

fn unavailable() -> ReadError {
    ReadError::new("Claude usage is unavailable while AI Meter cannot verify the retry state. Try again shortly.")
}

fn limited(until: f64) -> ReadError {
    let when = reset_date(until.ceil());
    let message = if when.is_empty() {
        "Claude rate-limited usage reads. AI Meter will wait for the provider retry window.".into()
    } else {
        format!("Claude rate-limited usage reads. Retry after {when} (local time).")
    };
    ReadError { retry_at: Some(until), ..ReadError::new(message) }
}

fn busy(error: &io::Error) -> bool {
    error.kind() == io::ErrorKind::WouldBlock || (cfg!(windows) && matches!(error.raw_os_error(), Some(32 | 33)))
}

fn lease_path(directory: &Path, id: &str) -> PathBuf {
    directory.join(format!("{id}.lease"))
}

struct Lease {
    id: String,
    path: PathBuf,
    lock: Option<CacheLock>,
    clean_up: bool,
}

impl Drop for Lease {
    fn drop(&mut self) {
        self.lock.take();
        if self.clean_up { let _ = fs::remove_file(&self.path); }
    }
}

pub(crate) struct Cooldown {
    directory: PathBuf,
}

impl Cooldown {
    #[cfg(test)]
    pub(crate) fn test_at(directory: PathBuf) -> Self { Self { directory } }

    pub(crate) fn shared() -> Self {
        Self { directory: app_data_dir().join("claude-usage-cooldowns-v1") }
    }

    pub(crate) fn perform(&self, owner: &Owner, clock: impl Fn() -> f64,
        operation: impl FnOnce() -> Result<UsageResponse, ReadError>) -> Result<UsageResponse, ReadError>
    {
        self.perform_request(owner, clock, operation, true)
    }

    pub(crate) fn perform_profile(&self, clock: impl Fn() -> f64,
        operation: impl FnOnce() -> Result<UsageResponse, ReadError>) -> Result<UsageResponse, ReadError>
    {
        // The credential owner is unknown until the profile response arrives.
        self.perform_request(&Owner::default(), clock, operation, false)
    }

    fn perform_request(&self, owner: &Owner, clock: impl Fn() -> f64,
        operation: impl FnOnce() -> Result<UsageResponse, ReadError>, clear_history_on_success: bool,
    ) -> Result<UsageResponse, ReadError> {
        let started = Instant::now();
        let mut lease = loop {
            if let Some(lease) = self.reserve(owner, clock())? { break lease; }
            if started.elapsed() >= Duration::from_secs(25) { return Err(unavailable()); }
            std::thread::sleep(Duration::from_millis(50));
        };
        let result = operation();
        self.finish(owner, &mut lease, clock(), result.as_ref().ok(), clear_history_on_success)?;
        result
    }

    fn reserve(&self, owner: &Owner, now: f64) -> Result<Option<Lease>, ReadError> {
        let mut reservation = self.change(now, |registry, clean_up| {
            registry.recover(&self.directory, now, clean_up);
            let local = UNSAVED.lock().unwrap_or_else(|error| error.into_inner());
            let until = registry.entries.iter().chain(local.iter().filter(|(path, _)| *path == self.directory).map(|(_, entry)| entry))
                .filter(|entry| entry.owner.matches(owner) && entry.until > now)
                .map(|entry| entry.until).reduce(f64::max);
            if let Some(until) = until { return Err(limited(until)); }
            if registry.pending.iter().any(|pending| pending.owner.matches(owner)) { return Ok(None); }
            if registry.pending.len() >= 128 || registry.entries.len() + registry.pending.len() >= 256 { return Err(unavailable()); }
            let id = Uuid::new_v4().to_string();
            let path = lease_path(&self.directory, &id);
            let lock = CacheLock::acquire_file(&path).map_err(|_| unavailable())?;
            registry.pending.push(Pending { id: id.clone(), owner: owner.clone(), started: now });
            Ok(Some(Lease { id, path, lock: Some(lock), clean_up: true }))
        })?;
        // The durable reservation owns the file until its removal is written to the registry.
        if let Some(lease) = &mut reservation { lease.clean_up = false; }
        Ok(reservation)
    }

    fn finish(&self, owner: &Owner, lease: &mut Lease, now: f64, response: Option<&UsageResponse>,
        clear_history_on_success: bool,
    ) -> Result<(), ReadError> {
        let throttled = response.filter(|response| response.status == 429);
        let delay = throttled.and_then(|response| retry_delay(response.retry_after.as_deref(), response.server_date.as_deref(), now));
        // Save the server deadline to the still-held lease before replacing the registry.
        if let (Some(delay), Some(lock)) = (delay, lease.lock.as_mut()) {
            if let Ok(bytes) = serde_json::to_vec(&(now + delay)) { let _ = lock.write_lease(&bytes); }
        }
        let mut observed = throttled.map(|_| Entry { owner: owner.clone(), until: now + delay.unwrap_or(300.0), failures: 1 });
        let written = self.change(now, |registry, _| {
            registry.pending.retain(|pending| pending.id != lease.id);
            if let Some(entry) = &mut observed {
                let previous = registry.entries.iter().filter(|row| row.owner.matches(owner))
                    .map(|row| row.failures).max().unwrap_or(0);
                entry.failures = (previous + 1).min(5);
                entry.until = now + delay.unwrap_or_else(|| (300.0 * f64::from(1 << (entry.failures - 1))).min(RECOVERY));
                upsert(&mut registry.entries, entry.clone());
            } else if clear_history_on_success && response.is_some_and(|response| response.status == 200 && response.body.is_ok()) {
                registry.entries.retain(|entry| &entry.owner != owner);
            }
            Ok(())
        });
        lease.clean_up = written.is_ok();
        if let Some(entry) = observed {
            let until = entry.until;
            if written.is_err() {
                let mut local = UNSAVED.lock().unwrap_or_else(|error| error.into_inner());
                local.retain(|(path, row)| row.until > now && (*path != self.directory || &row.owner != owner));
                local.push((self.directory.clone(), entry));
            }
            return Err(limited(until));
        }
        written
    }

    fn change<T>(&self, now: f64, apply: impl FnOnce(&mut Registry, &mut Vec<PathBuf>) -> Result<T, ReadError>) -> Result<T, ReadError> {
        let started = Instant::now();
        let _lock = loop {
            match CacheLock::acquire_file(&self.directory.join("registry.lock")) {
                Ok(lock) => break lock,
                Err(error) if busy(&error) && started.elapsed() < Duration::from_secs(2) => {
                    std::thread::sleep(Duration::from_millis(10));
                }
                Err(_) => return Err(unavailable()),
            }
        };
        let path = self.directory.join("registry.json");
        let mut registry = read_registry(&path, now)?;
        let before = registry.clone();
        let mut clean_up = Vec::new();
        let result = apply(&mut registry, &mut clean_up);
        if registry != before {
            let bytes = serde_json::to_vec(&registry).map_err(|_| unavailable())?;
            if !registry.valid() || bytes.len() as u64 > MAX_BYTES { return Err(unavailable()); }
            atomic_write(&path, &bytes).map_err(|_| unavailable())?;
            for lease in clean_up { let _ = fs::remove_file(lease); }
        }
        result
    }
}

fn read_registry(path: &Path, now: f64) -> Result<Registry, ReadError> {
    let file = match File::open(path) {
        Ok(file) => file,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(Registry::default()),
        Err(_) => return Err(unavailable()),
    };
    let metadata = file.metadata().map_err(|_| unavailable())?;
    if !metadata.is_file() { return Err(unavailable()); }
    let mut bytes = Vec::new();
    file.take(MAX_BYTES + 1).read_to_end(&mut bytes).map_err(|_| unavailable())?;
    if bytes.len() as u64 <= MAX_BYTES {
        if let Ok(registry) = serde_json::from_slice::<Registry>(&bytes) {
            if registry.valid() { return Ok(registry); }
        }
    }
    // A malformed file cannot clear an active cooldown. Use the file time so reads do not
    // continually extend the recovery window.
    let until = metadata.modified().ok().and_then(|time| time.duration_since(UNIX_EPOCH).ok())
        .map(|age| age.as_secs_f64() + RECOVERY).ok_or_else(unavailable)?;
    if until > now { return Err(limited(until)); }
    Ok(Registry::default())
}

fn retry_delay(value: Option<&str>, server_date: Option<&str>, now: f64) -> Option<f64> {
    let value = value?.trim();
    if value.bytes().all(|byte| byte.is_ascii_digit()) {
        return value.parse::<f64>().ok().filter(|seconds| seconds.is_finite()).map(|seconds| seconds.min(MAX_RETRY_DELAY));
    }
    let delay = http_date(value)? - server_date.and_then(http_date).unwrap_or(now);
    (delay > 0.0).then_some(delay.min(MAX_RETRY_DELAY))
}

fn http_date(value: &str) -> Option<f64> {
    ["%a, %d %b %Y %H:%M:%S GMT", "%A, %d-%b-%y %H:%M:%S GMT", "%a %b %e %H:%M:%S %Y"]
        .into_iter().find_map(|format| NaiveDateTime::parse_from_str(value.trim(), format).ok())
        .map(|date| date.and_utc().timestamp() as f64)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::http::HttpError;

    struct TestDirectory(PathBuf);
    impl TestDirectory {
        fn new() -> Self {
            let directory = std::env::temp_dir().join(format!("meter-claude-cooldown-{}", Uuid::new_v4()));
            fs::create_dir(&directory).unwrap();
            Self(directory)
        }

        fn gate(&self) -> Cooldown { Cooldown { directory: self.0.clone() } }
    }
    impl Drop for TestDirectory {
        fn drop(&mut self) { let _ = fs::remove_dir_all(&self.0); }
    }

    fn response(status: u16, retry_after: Option<&str>) -> Result<UsageResponse, ReadError> {
        Ok(UsageResponse { status, retry_after: retry_after.map(str::to_string), server_date: None,
            body: if status == 429 { Err(HttpError::Body) } else { Ok(Vec::new()) } })
    }

    #[test]
    fn retry_after_formats_and_server_clock() {
        assert_eq!(retry_delay(Some(" 600 "), None, 10.0), Some(600.0));
        let now = "Wed, 05 Nov 2025 09:00:00 GMT";
        let then = "Wed, 05 Nov 2025 09:08:00 GMT";
        assert_eq!(retry_delay(Some(then), Some(now), 10.0), Some(480.0));
        assert_eq!(retry_delay(Some("Wednesday, 05-Nov-25 09:08:00 GMT"), Some(now), 10.0), Some(480.0));
        assert_eq!(retry_delay(Some("Wed Nov  5 09:08:00 2025"), Some(now), 10.0), Some(480.0));
        // A huge integer or far-future date cannot block Claude reads for more than a day.
        assert_eq!(retry_delay(Some("9999999999999999999999999999999999999999"), None, 10.0), Some(MAX_RETRY_DELAY));
        assert_eq!(retry_delay(Some("86400"), None, 10.0), Some(MAX_RETRY_DELAY));
        assert_eq!(retry_delay(Some("Wed, 21 Oct 2099 07:38:00 GMT"), Some(now), 10.0), Some(MAX_RETRY_DELAY));
        let overflow = "9".repeat(400);
        for invalid in ["", "-5", "3.5", "NaN", now, overflow.as_str()] {
            assert_eq!(retry_delay(Some(invalid), Some(now), 10.0), None);
        }
    }

    #[test]
    #[cfg(any(windows, target_os = "macos"))]
    fn cooldown_survives_new_readers_and_keeps_proven_independent_accounts_separate() {
        let root = TestDirectory::new();
        let owner = Owner::new(Some("synthetic-account"), Some("synthetic-org"));
        let alias = Owner::new(Some(" SYNTHETIC-ACCOUNT "), Some("SYNTHETIC-ORG"));
        let other_org = Owner::new(Some("synthetic-account"), Some("another-org"));
        let other_account = Owner::new(Some("another-account"), Some("synthetic-org"));
        let start = 1_800_000_000.0;
        let first = root.gate().perform(&owner, || start, || response(429, Some("600"))).unwrap_err();
        assert_eq!(first.retry_at, Some(start + 600.0));
        for reading_as in [alias, Owner::default(), Owner::new(Some("synthetic-account"), None)] {
            let error = root.gate().perform(&reading_as, || start + 599.0, || panic!("cooldown must precede transport")).unwrap_err();
            assert_eq!(error.retry_at, first.retry_at);
            assert!(error.fix.is_none() && !error.login_expired);
        }
        for independent in [other_org, other_account] {
            assert!(root.gate().perform(&independent, || start + 5.0, || response(200, None)).is_ok());
        }
        let saved = fs::read_to_string(root.0.join("registry.json")).unwrap();
        assert!(!saved.contains("synthetic"));
        assert!(root.gate().perform(&owner, || start + 600.0, || response(200, None)).is_ok());
    }

    #[test]
    fn fallback_escalates_across_instances_and_success_clears_history() {
        let root = TestDirectory::new();
        let owner = Owner::default();
        let mut now = 1_800_000_000.0;
        for delay in [300.0, 600.0, 1200.0, 2400.0, 3600.0, 3600.0] {
            let error = root.gate().perform(&owner, || now, || response(429, None)).unwrap_err();
            now += delay;
            assert_eq!(error.retry_at, Some(now));
        }
        root.gate().perform(&owner, || now, || response(200, None)).unwrap();
        let error = root.gate().perform(&owner, || now, || response(429, None)).unwrap_err();
        assert_eq!(error.retry_at, Some(now + 300.0));
    }

    #[test]
    fn same_owner_waits_for_inflight_lease_and_sees_its_429() {
        use std::sync::mpsc::channel;
        let root = TestDirectory::new();
        let (entered, ready) = channel();
        let (release, released) = channel();
        let now = 1_800_000_000.0;
        std::thread::scope(|scope| {
            let first = scope.spawn(|| root.gate().perform(&Owner::default(), || now, move || {
                entered.send(()).unwrap();
                released.recv().unwrap();
                response(429, None)
            }));
            ready.recv().unwrap();
            assert!(root.gate().reserve(&Owner::default(), now).unwrap().is_none());
            let second = scope.spawn(|| root.gate().perform(&Owner::default(), || now, || panic!("second transport bypassed first")));
            release.send(()).unwrap();
            assert_eq!(first.join().unwrap().unwrap_err().retry_at, second.join().unwrap().unwrap_err().retry_at);
        });
    }

    #[test]
    fn malformed_and_abandoned_registry_state_blocks_then_recovers() {
        let root = TestDirectory::new();
        let owner = Owner::default();
        let path = root.0.join("registry.json");
        fs::write(&path, b"{invalid").unwrap();
        let now = crate::util::now_secs();
        let error = root.gate().perform(&owner, || now, || panic!("invalid state is not a fresh registry")).unwrap_err();
        let recovery = error.retry_at.unwrap();
        assert!((now + 3500.0..=now + 3700.0).contains(&recovery));
        // Use an integral fixture timestamp: JSON f64 round-trips can differ below a microsecond.
        let recovery = recovery.ceil();
        let lease = root.gate().reserve(&owner, recovery).unwrap().unwrap();
        drop(lease); // Simulates an OS-released handle with an unfinished durable reservation.
        let error = root.gate().perform(&owner, || recovery + 1.0, || panic!("abandoned lease must block")).unwrap_err();
        assert_eq!(error.retry_at, Some(recovery + RECOVERY));
        assert!(root.gate().perform(&owner, || recovery + RECOVERY, || response(200, None)).is_ok());
    }

    #[test]
    fn failed_reservation_never_reads_and_failed_finish_retains_provider_deadline_after_restart() {
        let root = TestDirectory::new();
        let owner = Owner::default();
        let now = 1_800_000_000.0;
        let obstruction = root.0.join(format!("registry.tmp-{}", std::process::id()));
        fs::create_dir(&obstruction).unwrap();
        assert!(root.gate().perform(&owner, || now, || panic!("reservation was not durable")).is_err());
        fs::remove_dir(&obstruction).unwrap();
        let error = root.gate().perform(&owner, || now, || {
            fs::create_dir(&obstruction).unwrap();
            response(429, Some("7200"))
        }).unwrap_err();
        assert_eq!(error.retry_at, Some(now + 7200.0));
        fs::remove_dir(&obstruction).unwrap();
        UNSAVED.lock().unwrap().retain(|(path, _)| *path != root.0);
        let error = root.gate().perform(&owner, || now + RECOVERY + 1.0, || panic!("known deadline survived the failed registry write")).unwrap_err();
        assert_eq!(error.retry_at, Some(now + 7200.0));
    }
}
