//! Bounded, local quota evidence. Activity data, credentials, remote readings and reset
//! projections do not enter this file. Each successful observation owns its exact identity.
use crate::model::{uses_typed_quota, Entry, Provider, QuotaIdentity, UsageReport, Window};
#[cfg(test)]
use crate::model::ReadError;
use crate::util::app_data_dir;
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};

const VERSION: u8 = 1;
const MAX_BYTES: usize = 2 << 20;
const MAX_ACCOUNTS: usize = 64;
const MAX_WINDOWS: usize = 64;
const INVALID: &str = "Saved quota accounts are invalid or unsupported. The original file was kept.";
const BUSY: &str = "Saved quota accounts could not be written. Refresh to retry.";

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Observation {
    pub identity: QuotaIdentity,
    pub plan: Option<String>,
    windows: Vec<QuotaWindow>,
    pub observed_at: f64,
    pub checked_at: f64,
    pub available: bool,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct QuotaWindow {
    id: String,
    bucket: String,
    bucket_name: String,
    used: Option<f64>,
    reported_used: Option<f64>,
    duration_min: Option<i64>,
    resets_at: Option<f64>,
    period_name: Option<String>,
}

impl From<&Entry> for QuotaWindow {
    fn from(entry: &Entry) -> Self {
        Self { id: entry.id.clone(), bucket: entry.bucket_id.clone(), bucket_name: entry.bucket_name.clone(),
            used: entry.window.used, reported_used: entry.window.reported_used, duration_min: entry.window.duration_min,
            resets_at: entry.window.resets_at, period_name: entry.window.period_name.clone() }
    }
}

impl QuotaWindow {
    fn entry(&self) -> Entry {
        Entry { id: self.id.clone(), bucket_id: self.bucket.clone(), bucket_name: self.bucket_name.clone(),
            window: Window { used: self.used, reported_used: self.reported_used, duration_min: self.duration_min,
                resets_at: self.resets_at, period_name: self.period_name.clone() } }
    }

    fn valid(&self, provider: Provider) -> bool {
        if !short_text(&self.id, 536) || !short_text(&self.bucket_name, 128)
            || !self.used.map_or(true, |v| (0.0..=100.0).contains(&v))
            || !self.reported_used.map_or(true, |v| v.is_finite() && v >= 0.0)
            || !self.resets_at.map_or(true, valid_time)
            || !self.period_name.as_deref().map_or(true, |v| short_text(v, 512)) {
            return false;
        }
        match provider {
            Provider::Cursor => {
                let scope = match self.id.as_str() {
                    "cursor/plan" | "cursor/requests" => "cursor",
                    "auto/plan" => "auto", "api/plan" => "api", "on_demand/plan" => "on_demand",
                    _ => return false,
                };
                self.bucket == scope && self.duration_min.map_or(true, |m| (1..=525_600).contains(&m))
            }
            Provider::Antigravity => self.bucket == "antigravity" && self.duration_min.is_none()
                && self.reported_used == self.used
                && self.period_name.as_deref().is_some_and(|label| self.id == format!("antigravity/model-v2/{label}")),
            _ => false,
        }
    }
}

fn valid_time(value: f64) -> bool { value > 0.0 && value <= 253_402_300_799.0 }
fn short_text(value: &str, limit: usize) -> bool {
    value.len() <= limit && !value.trim().is_empty() && !value.chars().any(char::is_control)
}

impl Observation {
    pub fn from_report(provider: Provider, report: &UsageReport) -> Option<Self> {
        if report.source_device.is_some() || report.source_unavailable || report.quota_unconfirmed || report.quota_source.is_some() {
            return None;
        }
        let identity = report.quota_identity.clone().filter(|id| id.provider() == provider)?;
        let at = report.observed_at?;
        let record = Self { identity, plan: report.plan.clone(), windows: report.entries.iter().map(QuotaWindow::from).collect(),
            observed_at: at, checked_at: at, available: true };
        record.valid().then_some(record)
    }

    pub fn entries(&self) -> Vec<Entry> { self.windows.iter().map(QuotaWindow::entry).collect() }

    fn valid(&self) -> bool {
        self.identity.valid() && self.plan.as_deref().map_or(true, |plan| short_text(plan, 128))
            && valid_time(self.observed_at) && valid_time(self.checked_at) && self.checked_at >= self.observed_at
            && (!self.available || self.checked_at == self.observed_at)
            && !self.windows.is_empty() && self.windows.len() <= MAX_WINDOWS
            && self.windows.iter().all(|window| window.valid(self.identity.provider()))
            && self.windows.iter().map(|window| &window.id).collect::<BTreeSet<_>>().len() == self.windows.len()
    }
}

#[derive(Clone, Debug, Default)]
pub struct QuotaAccounts {
    rows: BTreeMap<QuotaIdentity, Observation>,
    provider_checks: BTreeMap<Provider, f64>,
}

pub(crate) enum QuotaUpdate {
    Observed(Observation),
    Unavailable { provider: Provider, identity: Option<QuotaIdentity>, checked_at: f64 },
}

impl QuotaUpdate {
    pub fn apply(&self, accounts: &mut QuotaAccounts) {
        match self {
            Self::Observed(row) => accounts.record(row.clone()),
            Self::Unavailable { provider, identity: Some(identity), checked_at } => {
                debug_assert_eq!(*provider, identity.provider());
                accounts.mark_unavailable(identity, *checked_at);
            }
            Self::Unavailable { provider, identity: None, checked_at } => {
                accounts.mark_provider_unavailable(*provider, *checked_at);
            }
        }
    }
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct CacheFile {
    version: u8,
    accounts: Vec<Observation>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    provider_checks: BTreeMap<Provider, f64>,
}

pub fn path() -> PathBuf { app_data_dir().join("quota-accounts-v1.json") }

impl QuotaAccounts {
    pub fn rows(&self) -> impl Iterator<Item = &Observation> { self.rows.values() }

    pub fn last(&self, provider: Provider) -> Option<&Observation> {
        self.rows().filter(|row| row.identity.provider() == provider)
            .max_by(|a, b| a.observed_at.total_cmp(&b.observed_at))
    }

    pub(crate) fn live_conflict(&self, observation: &Observation) -> Option<&'static str> {
        let Some(saved) = self.rows.get(&observation.identity) else {
            return Some("This account's quota is unconfirmed. Refresh to confirm current limits.");
        };
        if !saved.available {
            return Some("A newer check could not confirm this account's quota. Refresh to confirm current limits.");
        }
        let provider = observation.identity.provider();
        if saved != observation || self.rows().any(|row| row.identity.provider() == provider && row.observed_at > observation.observed_at) {
            return Some("A newer quota reading is saved. Refresh to confirm current limits.");
        }
        None
    }

    pub(crate) fn unidentified_conflict(&self, provider: Provider, observed_at: Option<f64>) -> Option<&'static str> {
        let older_than = |time: f64| observed_at.filter(|at| valid_time(*at)).map(|at| time > at).unwrap_or(true);
        let newer_check = self.provider_checks.get(&provider).is_some_and(|time| older_than(*time));
        let newer_row = self.rows().any(|row| row.identity.provider() == provider
            && (observed_at.filter(|at| valid_time(*at)).map(|at| row.observed_at >= at).unwrap_or(true)
                || older_than(row.checked_at)));
        (newer_check || newer_row).then_some("A newer quota check is saved. Refresh to confirm current limits.")
    }

    pub fn record(&mut self, record: Observation) {
        let row = self.rows.entry(record.identity.clone()).or_insert_with(|| record.clone());
        // Failure and success have independent clocks. A delayed failed request cannot
        // invalidate a newer observation even if its result was processed last.
        let (checked_at, available) = if record.checked_at > row.checked_at {
            (record.checked_at, record.available)
        } else if record.checked_at == row.checked_at && record.available {
            (record.checked_at, true)
        } else { (row.checked_at, row.available) };
        if record.observed_at > row.observed_at { *row = record; }
        row.checked_at = checked_at;
        row.available = available;
        if let Some(at) = self.provider_checks.get(&row.identity.provider()) {
            mark_row_unavailable(row, *at);
        }
    }

    pub fn mark_provider_unavailable(&mut self, provider: Provider, checked_at: f64) -> bool {
        if !valid_time(checked_at) || !uses_typed_quota(provider)
            || self.provider_checks.get(&provider).is_some_and(|at| *at >= checked_at) {
            return false;
        }
        self.provider_checks.insert(provider, checked_at);
        for row in self.rows.values_mut().filter(|row| row.identity.provider() == provider) {
            mark_row_unavailable(row, checked_at);
        }
        true
    }

    pub fn mark_unavailable(&mut self, identity: &QuotaIdentity, checked_at: f64) -> bool {
        let Some(row) = self.rows.get_mut(identity) else { return false };
        valid_time(checked_at) && mark_row_unavailable(row, checked_at)
    }

    pub fn load(path: &Path) -> Result<Self, String> {
        let file = match std::fs::File::open(path) {
            Ok(file) => file,
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(Self::default()),
            Err(_) => return Err(INVALID.into()),
        };
        let mut bytes = Vec::new();
        file.take((MAX_BYTES + 1) as u64).read_to_end(&mut bytes).map_err(|_| INVALID.to_string())?;
        if bytes.len() > MAX_BYTES { return Err(INVALID.into()); }
        let cache: CacheFile = serde_json::from_slice(&bytes).map_err(|_| INVALID.to_string())?;
        if cache.version != VERSION || cache.accounts.len() > MAX_ACCOUNTS
            || cache.provider_checks.iter().any(|(provider, time)| !uses_typed_quota(*provider) || !valid_time(*time)) {
            return Err(INVALID.into());
        }
        let mut rows = BTreeMap::new();
        for row in cache.accounts {
            if !row.valid() || rows.insert(row.identity.clone(), row).is_some() { return Err(INVALID.into()); }
        }
        for row in rows.values_mut() {
            if let Some(at) = cache.provider_checks.get(&row.identity.provider()) {
                mark_row_unavailable(row, *at);
            }
        }
        Ok(Self { rows, provider_checks: cache.provider_checks })
    }

    #[cfg(test)]
    fn commit(&self, path: &Path, validate: impl FnOnce() -> Result<(), ReadError>)
        -> Result<Result<Self, String>, ReadError> {
        let prepared = self.prepare(path, None);
        validate()?;
        Ok(prepared.and_then(|mut prepared| prepared.commit()))
    }

    /// Prepare under the OS lock. The caller keeps the lock until final provider
    /// validation and atomic replacement, without holding the global engine mutex here.
    pub(crate) fn prepare(&self, path: &Path, update: Option<&QuotaUpdate>) -> Result<PreparedQuotaAccounts, String> {
        let lock = CacheLock::acquire(path).map_err(|_| BUSY.to_string())?;
        let mut merged = Self::load(path)?;
        for row in self.rows() {
            if !row.valid() { return Err(INVALID.into()); }
            merged.record(row.clone());
        }
        for (provider, at) in &self.provider_checks { merged.mark_provider_unavailable(*provider, *at); }
        if let Some(update) = update { update.apply(&mut merged); }
        if merged.rows.len() > MAX_ACCOUNTS { return Err("Saved quota accounts reached their storage limit. The previous file was kept.".into()); }
        let cache = CacheFile { version: VERSION, accounts: merged.rows.values().cloned().collect(),
            provider_checks: merged.provider_checks.clone() };
        let bytes = serde_json::to_vec(&cache).map_err(|_| INVALID.to_string())?;
        if bytes.len() > MAX_BYTES { return Err("Saved quota accounts reached their storage limit. The previous file was kept.".into()); }
        let temporary = PreparedFile(path.with_extension(format!("quota-{}.tmp", uuid::Uuid::new_v4())));
        let mut file = std::fs::OpenOptions::new().create_new(true).write(true).open(&temporary.0).map_err(|_| BUSY.to_string())?;
        file.write_all(&bytes).and_then(|_| file.sync_all()).map_err(|_| BUSY.to_string())?;
        Ok(PreparedQuotaAccounts { _lock: lock, temporary, target: path.to_path_buf(), merged })
    }
}

fn mark_row_unavailable(row: &mut Observation, checked_at: f64) -> bool {
    if checked_at <= row.checked_at { return false; }
    row.checked_at = checked_at;
    row.available = false;
    true
}

pub(crate) struct PreparedQuotaAccounts {
    _lock: CacheLock,
    temporary: PreparedFile,
    target: PathBuf,
    merged: QuotaAccounts,
}

impl PreparedQuotaAccounts {
    pub fn commit(&mut self) -> Result<QuotaAccounts, String> {
        std::fs::rename(&self.temporary.0, &self.target).map_err(|_| BUSY.to_string())?;
        self.temporary.0.clear();
        Ok(std::mem::take(&mut self.merged))
    }
}

/// Closing the handle releases ownership even after process failure. Never unlink this file.
pub(crate) struct CacheLock { _file: std::fs::File }
impl CacheLock {
    pub(crate) fn acquire(path: &Path) -> std::io::Result<Self> {
        Self::acquire_file(&path.with_extension("json.lock"))
    }

    pub(crate) fn acquire_file(path: &Path) -> std::io::Result<Self> {
        if let Some(parent) = path.parent() { std::fs::create_dir_all(parent)?; }
        let mut options = std::fs::OpenOptions::new();
        options.read(true).write(true).create(true).truncate(false);
        #[cfg(windows)]
        {
            use std::os::windows::fs::OpenOptionsExt;
            options.share_mode(0);
        }
        let file = options.open(path)?;
        #[cfg(unix)]
        {
            use std::os::fd::AsRawFd;
            extern "C" { fn flock(fd: i32, operation: i32) -> i32; }
            if unsafe { flock(file.as_raw_fd(), 2 | 4) } != 0 { return Err(std::io::Error::last_os_error()); }
        }
        Ok(Self { _file: file })
    }

    pub(crate) fn read_lease(&mut self, limit: u64) -> std::io::Result<Vec<u8>> {
        use std::io::{Read, Seek, SeekFrom};
        self._file.seek(SeekFrom::Start(0))?;
        let mut bytes = Vec::new();
        Read::by_ref(&mut self._file).take(limit + 1).read_to_end(&mut bytes)?;
        Ok(bytes)
    }

    pub(crate) fn write_lease(&mut self, bytes: &[u8]) -> std::io::Result<()> {
        use std::io::{Seek, SeekFrom, Write};
        self._file.seek(SeekFrom::Start(0))?;
        self._file.set_len(0)?;
        self._file.write_all(bytes)?;
        self._file.sync_all()
    }
}
struct PreparedFile(PathBuf);
impl Drop for PreparedFile {
    fn drop(&mut self) {
        if !self.0.as_os_str().is_empty() { let _ = std::fs::remove_file(&self.0); }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temporary() -> PathBuf {
        std::env::temp_dir().join(format!("meter-quota-{}", uuid::Uuid::new_v4()))
    }

    fn antigravity(email: &str, at: f64, fraction: f64) -> Observation {
        let data = serde_json::json!({"userStatus": {"email": email, "planStatus": {"planInfo": {"planName": "Fixture"}},
            "models": [{"label": "Model (High)", "quotaInfo": {"remainingFraction": fraction, "resetTime": 200_000}}]}});
        let mut report = crate::antigravity::report(&serde_json::to_vec(&data).unwrap()).unwrap();
        report.observed_at = Some(at);
        Observation::from_report(Provider::Antigravity, &report).unwrap()
    }

    #[test]
    fn independent_writers_merge_latest_owned_rows_and_ignore_delayed_failure() {
        let root = temporary();
        let path = root.join("quota-accounts-v1.json");
        let mut gui = QuotaAccounts::load(&path).unwrap();
        let mut cli = QuotaAccounts::load(&path).unwrap();
        let a = antigravity("alpha@example.com", 1000.0, 0.5);
        let b = antigravity("beta@example.com", 1200.0, 0.75);
        gui.record(a.clone());
        gui.commit(&path, || Ok(())).unwrap().unwrap();
        cli.record(b.clone());
        cli.commit(&path, || Ok(())).unwrap().unwrap();
        assert_eq!(QuotaAccounts::load(&path).unwrap().rows().cloned().collect::<Vec<_>>(), [a.clone(), b.clone()]);
        let mut failed = gui.clone();
        assert!(failed.mark_unavailable(&a.identity, 1300.0));
        failed.commit(&path, || Ok(())).unwrap().unwrap();
        let disk = QuotaAccounts::load(&path).unwrap();
        let unavailable = &disk.rows[&a.identity];
        assert_eq!(unavailable.entries(), a.entries());
        assert_eq!(unavailable.observed_at, a.observed_at);
        assert_eq!(unavailable.checked_at, 1300.0);
        assert!(!unavailable.available);
        assert_eq!(disk.rows[&b.identity], b);
        let newer = antigravity("alpha@example.com", 1400.0, 0.25);
        gui.record(newer.clone());
        gui.commit(&path, || Ok(())).unwrap().unwrap();
        failed.commit(&path, || Ok(())).unwrap().unwrap();
        assert_eq!(QuotaAccounts::load(&path).unwrap().rows[&a.identity], newer);
        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn unknown_origin_reaches_all_accounts_on_disk_and_email_capitalization_reuses_the_row() {
        let root = temporary();
        let path = root.join("quota-accounts-v1.json");
        let empty_gui = QuotaAccounts::load(&path).unwrap();
        let mut cli = QuotaAccounts::load(&path).unwrap();
        let a = antigravity("A@EXAMPLE.COM", 1000.0, 0.5);
        let a_new = antigravity("a@example.com", 1500.0, 0.6);
        let b = antigravity("b@example.com", 1100.0, 0.75);
        assert_eq!(a.identity, a_new.identity);
        for row in [a, b.clone(), a_new.clone()] { cli.record(row); }
        cli.commit(&path, || Ok(())).unwrap().unwrap();
        let failure = QuotaUpdate::Unavailable { provider: Provider::Antigravity, identity: None, checked_at: 1200.0 };
        empty_gui.prepare(&path, Some(&failure)).unwrap().commit().unwrap();
        let loaded = QuotaAccounts::load(&path).unwrap();
        assert_eq!(loaded.rows().count(), 2, "capitalization is the same account");
        assert_eq!(loaded.rows[&a_new.identity], a_new, "late failure preserves a newer success");
        let failed = &loaded.rows[&b.identity];
        assert!(!failed.available);
        assert_eq!(failed.observed_at, b.observed_at);
        assert_eq!(failed.entries(), b.entries());

        let later = QuotaUpdate::Unavailable { provider: Provider::Antigravity, identity: None, checked_at: 1600.0 };
        loaded.prepare(&path, Some(&later)).unwrap().commit().unwrap();
        let latest = QuotaAccounts::load(&path).unwrap();
        assert!(latest.rows().all(|row| !row.available && row.checked_at == 1600.0));
        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn corrupt_future_oversized_and_unexpected_fields_are_never_replaced() {
        let root = temporary();
        std::fs::create_dir_all(&root).unwrap();
        let path = root.join("quota-accounts-v1.json");
        let row = antigravity("alpha@example.com", 1000.0, 0.5);
        let mut cache = QuotaAccounts::default();
        cache.record(row.clone());
        let mut unexpected = serde_json::to_value(row).unwrap();
        unexpected["identity"]["token"] = serde_json::json!("synthetic invalid field");
        let unexpected = serde_json::to_vec(&serde_json::json!({"version": 1, "accounts": [unexpected]})).unwrap();
        for bytes in [b"{".to_vec(), br#"{"version":2,"accounts":[]}"#.to_vec(), unexpected, vec![b' '; MAX_BYTES + 1]] {
            std::fs::write(&path, &bytes).unwrap();
            assert!(QuotaAccounts::load(&path).is_err());
            assert!(cache.commit(&path, || Ok(())).unwrap().is_err());
            assert_eq!(std::fs::read(&path).unwrap(), bytes);
        }
        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn lock_is_exclusive_and_a_cancelled_commit_keeps_the_previous_file() {
        let root = temporary();
        let path = root.join("quota-accounts-v1.json");
        let mut cache = QuotaAccounts::default();
        cache.record(antigravity("alpha@example.com", 1000.0, 0.5));
        cache.commit(&path, || Ok(())).unwrap().unwrap();
        let previous = std::fs::read(&path).unwrap();
        cache.record(antigravity("beta@example.com", 1200.0, 0.75));
        let lock = CacheLock::acquire(&path).unwrap();
        assert!(cache.commit(&path, || Ok(())).unwrap().is_err());
        drop(lock);
        assert!(cache.commit(&path, || Err(ReadError::new("Synthetic sign-out"))).is_err());
        assert_eq!(std::fs::read(&path).unwrap(), previous);
        assert_eq!(std::fs::read_dir(&root).unwrap().count(), 2, "a cancellation cleans up the temp file");
        let _ = std::fs::remove_dir_all(root);
    }
}
