//! Claude plan limits from every Claude Code sign-in on this PC: the default config folder
//! (`%USERPROFILE%\.claude`, or `CLAUDE_CONFIG_DIR`), other `%USERPROFILE%\.claude-*` folders with
//! a saved `.credentials.json` and extra folders from settings. Each token stays in memory for one
//! request; it is never refreshed, stored or logged here. Users sign in through Claude Code in the
//! selected profile.

use crate::calibration::{telemetry::claude_limit_scope, Reading, Scope};
use crate::claude_cooldown::{sha256, Cooldown, Owner};
use crate::http;
use crate::model::{capitalize, Detail, Entry, Fix, PromoKind, Promotion, Provider, ReadError, UsageReport, Window};
use crate::util::{app_data_dir, home, json_number, now_secs, parse_timestamp, roaming_app_data, which};
use serde_json::Value;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::Mutex;
use std::time::{Duration, Instant, SystemTime};

pub const ENDPOINT: &str = "https://api.anthropic.com/api/oauth/usage";
const PROFILE_ENDPOINT: &str = "https://api.anthropic.com/api/oauth/profile";
const ATTESTATION_TTL: f64 = 30.0 * 60.0;
const MAX_ATTESTATIONS: usize = 32;
pub const SETTINGS_URL: &str = "https://claude.ai/settings/usage";

pub struct Credentials {
    pub access_token: String,
    pub expires_at: Option<f64>,
    pub plan: Option<String>,
}

#[derive(serde::Deserialize)]
struct CredentialsFile {
    #[serde(rename = "claudeAiOauth")]
    claude_ai_oauth: Option<Value>,
}

impl Credentials {
    fn from_oauth(oauth: &Value) -> Option<Credentials> {
        let token = oauth.get("accessToken")?.as_str()?.to_string();
        if token.is_empty() {
            return None;
        }
        Some(Credentials {
            access_token: token,
            // Long-lived sign-ins save `expiresAt: 0`, which parses as no expiry.
            expires_at: oauth.get("expiresAt").and_then(parse_timestamp),
            plan: plan_label(oauth.get("subscriptionType").and_then(Value::as_str), oauth.get("rateLimitTier").and_then(Value::as_str)),
        })
    }

    pub fn parse(data: &[u8]) -> Option<Credentials> {
        let file: CredentialsFile = serde_json::from_slice(data).ok()?;
        Self::from_oauth(file.claude_ai_oauth.as_ref()?)
    }
}

/// One Claude Code sign-in: a config folder holding `.credentials.json`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Login {
    pub dir: PathBuf,
    /// Claude Code runs with `CLAUDE_CONFIG_DIR` set to `dir`, which also moves its `.claude.json`
    /// into the folder. False only for `~/.claude`, whose config is `~/.claude.json`.
    pub custom: bool,
}

impl Login {
    /// The folder Claude Code uses without options: `CLAUDE_CONFIG_DIR`, else `~/.claude`.
    pub fn default_login() -> Login {
        match std::env::var_os("CLAUDE_CONFIG_DIR").filter(|dir| !dir.is_empty()) {
            Some(dir) => Login { dir: PathBuf::from(dir), custom: true },
            None => Login { dir: home().join(".claude"), custom: false },
        }
    }

    /// The folder's name (`.claude-work`), which tells sign-ins apart.
    pub fn name(&self) -> String {
        self.dir.file_name().unwrap_or(self.dir.as_os_str()).to_string_lossy().into_owned()
    }

    /// The folder's full path: the key the UI sends back to renew this sign-in.
    pub fn key(&self) -> String {
        self.dir.to_string_lossy().into_owned()
    }

    fn config_file(&self) -> PathBuf {
        if self.custom { self.dir.join(".claude.json") } else { home().join(".claude.json") }
    }

    fn credentials_file(&self) -> PathBuf {
        self.dir.join(".credentials.json")
    }

    fn has_credentials(&self) -> bool { self.credentials_file().is_file() }

    pub fn identity(&self) -> Option<Identity> {
        cached_identity(&self.config_file())
    }

    pub(crate) fn revision(&self) -> Option<ProfileRevision> {
        let config = FileRevision::read(&self.config_file());
        let credentials = FileRevision::read(&self.credentials_file());
        (config.is_some() || credentials.is_some()).then_some(ProfileRevision { config, credentials })
    }

    fn credentials(&self) -> Result<Credentials, ReadError> {
        let data = std::fs::read(self.credentials_file()).map_err(|error| {
            if error.kind() == std::io::ErrorKind::NotFound { not_signed_in(self) }
            else { ReadError { alternate_login: true, ..ReadError::new("Could not read the saved Claude Code sign-in.") } }
        })?;
        // Single-pass typed decode skips unrelated keys without building a full DOM twice.
        let file = serde_json::from_slice::<CredentialsFile>(&data).ok();
        // Claude Code clears a rejected sign-in to valid JSON with an empty token.
        // That is a signed-out profile, unlike a truncated or malformed credential file.
        let cleared = file.as_ref().and_then(|f| f.claude_ai_oauth.as_ref()).is_some_and(|oauth| {
            oauth.get("accessToken").and_then(Value::as_str) == Some("")
                && oauth.get("refreshToken").and_then(Value::as_str) == Some("")
                && oauth.get("expiresAt").and_then(Value::as_i64) == Some(0)
        });
        if cleared { return Err(not_signed_in(self)); }
        // A damaged or transient file does not establish that the saved sign-in expired.
        file.and_then(|f| f.claude_ai_oauth.as_ref().and_then(Credentials::from_oauth))
            .ok_or_else(|| ReadError { alternate_login: true, ..ReadError::new("Claude Code's saved sign-in is unreadable.") })
    }
}

/// Claude Code sign-ins on this PC, the default first: `~/.claude` and `~/.claude-*` folders with
/// saved credentials, then `extra` folders from settings.
pub fn logins(extra: &[String]) -> Vec<Login> {
    let home = home();
    let mut folders: Vec<PathBuf> = std::fs::read_dir(&home)
        .into_iter()
        .flatten()
        .flatten()
        .filter(|entry| {
            let name = entry.file_name().to_string_lossy().to_lowercase();
            name == ".claude" || name.starts_with(".claude-")
        })
        .map(|entry| entry.path())
        .collect();
    folders.sort();
    folders.extend(extra.iter().map(|dir| dir.trim()).filter(|dir| !dir.is_empty()).map(PathBuf::from));
    let home_default = home.join(".claude");
    discover(Login::default_login(), folders, |dir| same_folder(dir, &home_default))
}

/// Discover every credential-bearing folder. Account duplicates are resolved only after reading,
/// so an expired default or backup cannot hide a working sign-in for the same account.
fn discover(default: Login, folders: Vec<PathBuf>, is_home_default: impl Fn(&Path) -> bool) -> Vec<Login> {
    let mut list = vec![default];
    for dir in folders {
        if list.iter().any(|login| same_folder(&login.dir, &dir)) {
            continue;
        }
        let login = Login { custom: !is_home_default(&dir), dir };
        if !login.credentials_file().is_file() {
            continue;
        }
        list.push(login);
    }
    if list.len() > 1 && !list[0].credentials_file().is_file() {
        list.remove(0);
    }
    list
}

pub(crate) fn same_folder(a: &Path, b: &Path) -> bool {
    let normalized = |path: &Path| path.to_string_lossy().replace('/', "\\").trim_end_matches('\\').to_lowercase();
    normalized(a) == normalized(b)
}

/// The account Claude Desktop last signed in with: the plain `lastKnownAccountUuid` value in
/// `%APPDATA%\Claude\config.json`. Only that key is kept; Desktop's sign-in itself (its encrypted
/// token cache and cookies) is never read.
pub fn desktop_account() -> Option<String> {
    cached_desktop_account(&roaming_app_data().join("Claude").join("config.json"))
}

const METADATA_SETTLE: Duration = Duration::from_secs(2);
const METADATA_CACHE_MAX: usize = 64;

fn is_settled(revision: &FileRevision) -> bool {
    revision.modified.checked_add(METADATA_SETTLE).is_some_and(|settled| settled <= SystemTime::now())
}

fn cached_identity(path: &Path) -> Option<Identity> {
    use std::collections::HashMap;
    use std::sync::OnceLock;
    static CACHE: OnceLock<Mutex<HashMap<PathBuf, (FileRevision, Option<Identity>)>>> = OnceLock::new();
    let rev = FileRevision::read(path)?;
    if is_settled(&rev) {
        let cache = CACHE.get_or_init(|| Mutex::new(HashMap::new()));
        if let Some((cached_rev, value)) = cache.lock().unwrap_or_else(|e| e.into_inner()).get(path) {
            if cached_rev == &rev {
                return value.clone();
            }
        }
        let parsed = identity_from_config(&std::fs::read(path).ok()?);
        let after = FileRevision::read(path);
        if after.as_ref() == Some(&rev) && is_settled(&rev) {
            let mut guard = cache.lock().unwrap_or_else(|e| e.into_inner());
            if guard.len() >= METADATA_CACHE_MAX && !guard.contains_key(path) {
                guard.clear();
            }
            guard.insert(path.to_path_buf(), (rev, parsed.clone()));
        }
        return parsed;
    }
    identity_from_config(&std::fs::read(path).ok()?)
}

fn cached_desktop_account(path: &Path) -> Option<String> {
    use std::collections::HashMap;
    use std::sync::OnceLock;
    static CACHE: OnceLock<Mutex<HashMap<PathBuf, (FileRevision, Option<String>)>>> = OnceLock::new();
    let rev = FileRevision::read(path)?;
    if is_settled(&rev) {
        let cache = CACHE.get_or_init(|| Mutex::new(HashMap::new()));
        if let Some((cached_rev, value)) = cache.lock().unwrap_or_else(|e| e.into_inner()).get(path) {
            if cached_rev == &rev {
                return value.clone();
            }
        }
        let parsed = desktop_account_from(&std::fs::read(path).ok()?);
        let after = FileRevision::read(path);
        if after.as_ref() == Some(&rev) && is_settled(&rev) {
            let mut guard = cache.lock().unwrap_or_else(|e| e.into_inner());
            if guard.len() >= METADATA_CACHE_MAX && !guard.contains_key(path) {
                guard.clear();
            }
            guard.insert(path.to_path_buf(), (rev, parsed.clone()));
        }
        return parsed;
    }
    desktop_account_from(&std::fs::read(path).ok()?)
}

pub fn desktop_account_from(data: &[u8]) -> Option<String> {
    #[derive(serde::Deserialize)]
    struct DesktopConfig {
        #[serde(rename = "lastKnownAccountUuid")]
        account: Option<String>,
    }
    serde_json::from_slice::<DesktopConfig>(data).ok()?.account.map(|uuid| uuid.trim().to_string()).filter(|uuid| !uuid.is_empty())
}

/// Desktop identity alone cannot authorize a Code usage request. Read only identity metadata;
/// encrypted Desktop tokens/cookies and existing Code credentials remain untouched.
pub fn desktop_unlinked(extra: &[String]) -> bool {
    desktop_account().is_some_and(|desktop| {
        !logins(extra).iter().filter(|login| login.has_credentials()).filter_map(Login::identity)
            .any(|identity| identity.account_uuid.as_deref().is_some_and(|id| id.eq_ignore_ascii_case(&desktop)))
    })
}

/// Which sign-in drives the dock, and why: the one Claude Desktop is signed in with. Without
/// Desktop identity, use the pinned folder or default. Desktop names only an account, so when it has
/// sign-ins for two organizations the first listed wins.
pub fn headline(logins: &[Login], identities: &[Option<Identity>], desktop: Option<&str>, pinned: Option<&str>) -> (Option<usize>, String) {
    let matches_desktop = |index: &usize| identities[*index].as_ref().and_then(|i| i.account_uuid.as_deref()).zip(desktop).map(|(a, b)| a.eq_ignore_ascii_case(b)).unwrap_or(false);
    if let Some(index) = (0..logins.len()).find(matches_desktop) {
        return (Some(index), "Follows Claude Desktop's account".into());
    }
    if desktop.is_some() {
        return (None, "Claude Desktop's account has no Claude Code sign-in here".into());
    }
    if let Some(index) = pinned.and_then(|pinned| logins.iter().position(|login| same_folder(&login.dir, Path::new(pinned.trim())))) {
        return (Some(index), "Pinned in settings".into());
    }
    ((!logins.is_empty()).then_some(0), "Default Claude Code sign-in".into())
}

/// File metadata detects sign-in updates without reading credentials on the polling thread.
#[derive(Clone, Debug, PartialEq, Eq)]
struct FileRevision {
    modified: SystemTime,
    created: Option<SystemTime>,
    size: u64,
}

impl FileRevision {
    fn read(path: &Path) -> Option<Self> {
        let metadata = std::fs::metadata(path).ok()?;
        Some(Self { modified: metadata.modified().ok()?, created: metadata.created().ok(), size: metadata.len() })
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct ProfileRevision {
    config: Option<FileRevision>,
    credentials: Option<FileRevision>,
}

/// Polling state contains account metadata and file revisions only.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AccountContext {
    pub desktop: Option<String>,
    pub logins: Vec<(Login, Option<Identity>)>,
    pub pinned: Option<String>,
    pub(crate) revisions: Vec<Option<ProfileRevision>>,
}

impl AccountContext {
    pub fn load(extra: &[String], pinned: Option<&str>) -> Self {
        let desktop = desktop_account().map(|id| id.to_lowercase());
        let (logins, revisions) = logins(extra).into_iter().filter(|login| desktop.is_none() || login.has_credentials())
            .map(|login| {
                let revision = login.revision();
                let identity = login.identity();
                ((login, identity), revision)
            }).unzip();
        Self {
            desktop,
            logins,
            revisions,
            pinned: pinned.map(|dir| dir.trim().replace('/', "\\").trim_end_matches('\\').to_lowercase()),
        }
    }

    pub(crate) fn same_selection(&self, other: &Self) -> bool {
        self.desktop == other.desktop && self.logins == other.logins && self.pinned == other.pinned
    }

    fn revision_for(&self, login: &Login) -> Option<&ProfileRevision> {
        self.logins.iter().position(|(candidate, _)| candidate == login)
            .and_then(|index| self.revisions.get(index)?.as_ref())
    }

    pub(crate) fn revision_matches(&self, other: &Self, login: &Login) -> bool {
        self.revision_for(login) == other.revision_for(login)
    }

    pub(crate) fn credentials_match(&self, other: &Self, login: &Login) -> bool {
        let stamp = |context: &Self| context.revision_for(login).and_then(|revision| revision.credentials.clone());
        stamp(self) == stamp(other)
    }

    pub fn linked(&self) -> bool {
        self.desktop.as_deref().is_some_and(|desktop| self.logins.iter().filter_map(|(_, identity)| identity.as_ref())
            .any(|identity| identity.account_uuid.as_deref().is_some_and(|id| id.eq_ignore_ascii_case(desktop))))
    }
}

/// Another device's reading of Claude Desktop's account, used only when no sign-in here belongs to
/// that account (a local sign-in is always read directly instead).
pub fn desktop_peer_reading(identities: &[Option<Identity>], desktop: Option<&str>,
                            lookup: impl FnOnce(&str) -> Option<crate::model::UsageReport>) -> Option<crate::model::UsageReport> {
    let desktop = desktop?;
    let local = identities.iter().flatten()
        .any(|identity| identity.account_uuid.as_deref().is_some_and(|id| id.eq_ignore_ascii_case(desktop)));
    if local { None } else { lookup(desktop) }
}

pub fn plan_label(subscription: Option<&str>, tier: Option<&str>) -> Option<String> {
    let tier = tier.unwrap_or("").to_lowercase();
    if tier.contains("max_20x") {
        return Some("Max 20x".into());
    }
    if tier.contains("max_5x") {
        return Some("Max 5x".into());
    }
    let subscription = subscription?.trim();
    if subscription.is_empty() {
        return None;
    }
    Some(capitalize(&subscription.to_lowercase()))
}

/// Who a sign-in belongs to, from Claude Code's config (`oauthAccount`): used only to tell
/// accounts apart and to find the one Claude Desktop uses.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Identity {
    pub email: String,
    pub account_type: Option<String>,
    pub workspace: Option<String>,
    pub account_uuid: Option<String>,
    /// The sign-in's organization: keys Claude Desktop's own usage samples (`desktop_usage`).
    pub organization_uuid: Option<String>,
}

impl Identity {
    pub fn account_id(&self) -> String {
        crate::activity::account_id(&self.email, self.account_type.as_deref(), self.workspace.as_deref())
    }
}

pub fn identity_from_config(data: &[u8]) -> Option<Identity> {
    #[derive(serde::Deserialize)]
    struct ClaudeConfig {
        #[serde(rename = "oauthAccount")]
        oauth_account: Option<Value>,
    }
    let root: ClaudeConfig = serde_json::from_slice(data).ok()?;
    let account = root.oauth_account.as_ref()?;
    let text = |key: &str| account.get(key).and_then(Value::as_str).map(str::to_string);
    let email = account.get("emailAddress")?.as_str()?.trim();
    (!email.is_empty()).then(|| Identity {
        email: email.to_string(),
        account_type: text("organizationType"),
        workspace: text("organizationName"),
        account_uuid: text("accountUuid"),
        organization_uuid: text("organizationUuid"),
    })
}

fn not_signed_in(login: &Login) -> ReadError {
    ReadError::new(format!("Sign in to Claude Code in {} to read plan usage.", login.name())).with_fix(Fix::RenewClaude)
}

fn expired(login: &Login, detail: String) -> ReadError {
    ReadError { login_expired: true, ..ReadError::new(format!(
        "Claude Code sign-in in {} expired ({detail}). Sign in again to read plan usage.", login.name()
    )).with_fix(Fix::RenewClaude) }
}

fn owner(identity: Option<&Identity>) -> Owner {
    let account = identity.and_then(|id| id.account_uuid.as_deref());
    let organization = identity.and_then(|id| id.organization_uuid.as_deref());
    Owner::new(account, organization)
}

/// Compare both provider identifiers without relying on presentation metadata.
pub(crate) fn same_owner(a: Option<&Identity>, b: Option<&Identity>) -> bool {
    let matches = |a: Option<&str>, b: Option<&str>| a.zip(b).is_some_and(|(a, b)| {
        !a.trim().is_empty() && a.trim().eq_ignore_ascii_case(b.trim())
    });
    match (a, b) {
        (Some(a), Some(b)) => matches(a.account_uuid.as_deref(), b.account_uuid.as_deref())
            && matches(a.organization_uuid.as_deref(), b.organization_uuid.as_deref()),
        _ => false,
    }
}

fn may_try_alias(error: &ReadError) -> bool { error.alternate_login || error.fix == Some(Fix::RenewClaude) }

/// Sequence candidate aliases for the same declared owner. A successful verified read can
/// satisfy the group. A profile-local failure leaves a matching backup eligible.
pub(crate) fn read_profiles<T: Send>(context: &AccountContext,
    read: impl Fn(usize) -> Result<T, ReadError> + Sync,
) -> Vec<(usize, Result<T, ReadError>)> {
    let mut groups: Vec<Vec<usize>> = Vec::new();
    for (index, (_, identity)) in context.logins.iter().enumerate() {
        if let Some(group) = groups.iter_mut().find(|group| same_owner(identity.as_ref(), context.logins[group[0]].1.as_ref())) {
            group.push(index);
        } else {
            groups.push(vec![index]);
        }
    }
    std::thread::scope(|scope| {
        let read = &read;
        let workers: Vec<_> = groups.iter().map(|group| scope.spawn(move || {
            let first = group[0];
            let initial = read(first);
            if initial.as_ref().err().is_some_and(may_try_alias) {
                for &index in &group[1..] {
                    let result = read(index);
                    if !result.as_ref().err().is_some_and(may_try_alias) { return (index, result); }
                }
            }
            (first, initial)
        })).collect();
        workers.into_iter().zip(&groups).map(|(worker, group)| {
            worker.join().unwrap_or_else(|_| (group[0], Err(ReadError::failed("Claude"))))
        }).collect()
    })
}

pub(crate) fn read_profile(context: &AccountContext, index: usize) -> Result<(UsageReport, Identity), ReadError> {
    let (login, identity) = &context.logins[index];
    let revision = context.revision_for(login);
    let usage = fetch_usage(login, identity.as_ref(), revision)?;
    let mut report = report(&usage.body, usage.plan)?;
    report.account = Some(usage.identity.email.clone());
    report.account_type = usage.identity.account_type.clone();
    report.workspace = usage.identity.workspace.clone();
    report.account_uuid = usage.identity.account_uuid.clone();
    report.organization_uuid = usage.identity.organization_uuid.clone();
    if !profile_is_current(login, identity.as_ref(), revision) { return Err(identity_changed()); }
    let observed_at = now_secs();
    report.observed_at = Some(observed_at);
    let desktop = usage.identity.organization_uuid.as_deref().and_then(crate::desktop_usage::latest);
    Ok((crate::desktop_usage::reconcile(report, desktop.as_ref(), observed_at), usage.identity))
}

struct VerifiedUsage {
    body: Vec<u8>,
    plan: Option<String>,
    identity: Identity,
}

#[derive(Clone)]
struct AttestedProfile {
    identity: Identity,
    plan: Option<String>,
}

impl AttestedProfile {
    fn parse(data: &[u8]) -> Option<Self> {
        let root: Value = serde_json::from_slice(data).ok()?;
        let account = root.get("account")?;
        let organization = root.get("organization")?;
        let email = profile_text(account, "email", 320)?;
        let (local, domain) = email.split_once('@')?;
        if local.is_empty() || domain.is_empty() || domain.contains('@') || email.chars().any(char::is_whitespace) {
            return None;
        }
        let id = |object: &Value| profile_text(object, "uuid", 128)
            .filter(|id| id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-'))
            .map(str::to_ascii_lowercase);
        Some(Self {
            identity: Identity {
                email: email.to_string(),
                account_uuid: Some(id(account)?),
                organization_uuid: Some(id(organization)?),
                workspace: profile_text(organization, "name", 256).map(str::to_string),
                account_type: profile_text(organization, "organization_type", 64).map(str::to_string),
            },
            plan: profile_text(organization, "plan_display_name", 64)
                .filter(|label| label.chars().any(char::is_alphabetic) && !label.eq_ignore_ascii_case("unknown"))
                .map(str::to_string),
        })
    }
}

fn profile_text<'a>(object: &'a Value, key: &str, limit: usize) -> Option<&'a str> {
    let raw = object.get(key)?.as_str()?;
    let value = raw.trim();
    (!value.is_empty() && value.len() <= limit && !raw.chars().any(char::is_control)).then_some(value)
}

#[derive(Clone, Copy, PartialEq)]
struct CredentialStamp {
    fingerprint: [u8; 32],
    expires_at: Option<f64>,
}

#[derive(Clone)]
struct CachedAttestation {
    stamp: CredentialStamp,
    profile: AttestedProfile,
    verified_at: f64,
}

impl CachedAttestation {
    fn valid_at(&self, now: f64) -> bool {
        let age = now - self.verified_at;
        (0.0..ATTESTATION_TTL).contains(&age) && self.stamp.expires_at.map_or(true, |expiry| now < expiry)
    }
}

#[derive(Default)]
struct Attestations(Mutex<Vec<CachedAttestation>>);

static ATTESTATIONS: Attestations = Attestations(Mutex::new(Vec::new()));

impl Attestations {
    fn lookup(&self, stamp: CredentialStamp, now: f64) -> Option<CachedAttestation> {
        let mut entries = self.0.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        entries.retain(|entry| entry.valid_at(now));
        entries.iter().find(|entry| entry.stamp == stamp).cloned()
    }

    fn verify(&self, login: &Login, stamp: CredentialStamp, cooldown: &Cooldown, clock: &impl Fn() -> f64,
        request: impl FnOnce() -> Result<http::UsageResponse, ReadError>,
    ) -> Result<CachedAttestation, ReadError> {
        if let Some(proof) = self.lookup(stamp, clock()) { return Ok(proof); }
        let response = cooldown.perform_profile(clock, request)?;
        let profile = match response.status {
            200 => response.body.ok().and_then(|body| AttestedProfile::parse(&body)).ok_or_else(profile_unavailable)?,
            401 => return Err(expired(login, "saved sign-in was rejected".into())),
            _ => return Err(profile_unavailable()),
        };
        let proof = CachedAttestation { stamp, profile, verified_at: clock() };
        let mut entries = self.0.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        entries.retain(|entry| entry.stamp != stamp && entry.valid_at(proof.verified_at));
        if entries.len() == MAX_ATTESTATIONS { entries.remove(0); }
        entries.push(proof.clone());
        Ok(proof)
    }
}

impl Credentials {
    fn stamp(&self, login: &Login, now: f64) -> Result<CredentialStamp, ReadError> {
        if let Some(expiry) = self.expires_at.filter(|expiry| *expiry <= now) {
            return Err(expired(login, format!("saved sign-in expired {}", crate::util::age_text(expiry, now))));
        }
        let fingerprint = sha256(self.access_token.as_bytes()).ok_or_else(profile_unavailable)?;
        Ok(CredentialStamp { fingerprint, expires_at: self.expires_at })
    }
}

fn profile_is_current(login: &Login, identity: Option<&Identity>, revision: Option<&ProfileRevision>) -> bool {
    login.revision().as_ref() == revision && login.identity().as_ref() == identity
}

fn identity_changed() -> ReadError {
    ReadError::new("Claude Code account changed during the usage read. Refresh to read the current sign-in.").with_unverified_owner()
}

fn profile_unavailable() -> ReadError {
    ReadError::new("Could not verify the Claude Code sign-in with Claude. Plan usage is unavailable.")
}

fn matching_sign_in(login: &Login) -> ReadError {
    ReadError { alternate_login: true, ..ReadError::new(format!(
        "Claude Code sign-in in {} could not be matched to the selected account and organization. Sign in to that Claude account in Claude Code to read plan usage.",
        login.name(),
    )).with_fix(Fix::RenewClaude).with_unverified_owner() }
}

fn send_with_stamp(login: &Login, stamp: CredentialStamp, current: &impl Fn() -> bool,
    now: f64, send: impl FnOnce(&str) -> Result<http::UsageResponse, ReadError>,
) -> Result<(http::UsageResponse, Option<String>), ReadError> {
    if !current() { return Err(identity_changed()); }
    let credentials = login.credentials().map_err(ReadError::with_unverified_owner)?;
    if credentials.stamp(login, now).map_err(ReadError::with_unverified_owner)? != stamp || !current() {
        return Err(identity_changed());
    }
    let response = send(&credentials.access_token)?;
    Ok((response, credentials.plan))
}

fn fetch_usage(login: &Login, identity: Option<&Identity>, revision: Option<&ProfileRevision>) -> Result<VerifiedUsage, ReadError> {
    fetch_usage_with(login, identity, revision, &Cooldown::shared(), &ATTESTATIONS, now_secs, |endpoint, token| {
        let auth = format!("Bearer {token}");
        let limit = if endpoint == PROFILE_ENDPOINT { 64 << 10 } else { 1 << 20 };
        http::get_usage(endpoint, &[("Authorization", &auth), ("anthropic-beta", "oauth-2025-04-20"), ("Accept", "application/json")], limit)
            .map_err(|_| ReadError::network("Claude"))
    })
}

fn fetch_usage_with(login: &Login, identity: Option<&Identity>, revision: Option<&ProfileRevision>,
    cooldown: &Cooldown, attestations: &Attestations, clock: impl Fn() -> f64,
    send: impl Fn(&str, &str) -> Result<http::UsageResponse, ReadError>,
) -> Result<VerifiedUsage, ReadError> {
    let current = || profile_is_current(login, identity, revision);
    if !current() { return Err(identity_changed()); }
    // Only keep the digest between requests. Each transport reopens the saved credentials
    // under its lease and compares the bearer before using it.
    let stamp = login.credentials().and_then(|credentials| credentials.stamp(login, clock()))
        .map_err(ReadError::with_unverified_owner)?;
    let expected = identity.filter(|identity| {
        [identity.account_uuid.as_deref(), identity.organization_uuid.as_deref()].iter()
            .all(|id| id.is_some_and(|id| !id.trim().is_empty()))
    }).ok_or_else(|| matching_sign_in(login))?;
    let request_profile = || {
        send_with_stamp(login, stamp, &current, clock(), |token| send(PROFILE_ENDPOINT, token))
            .map(|(response, _)| response)
    };

    // If the proof expires while waiting for the quota lease, release that lease before
    // re-attesting under the unknown-owner gate. Only one such retry is allowed.
    for attempt in 0..2 {
        let proof = attestations.verify(login, stamp, cooldown, &clock, &request_profile)
            .map_err(ReadError::with_unverified_owner)?;
        if !current() { return Err(identity_changed()); }
        if !same_owner(Some(expected), Some(&proof.profile.identity)) { return Err(matching_sign_in(login)); }

        let mut credential_plan = None;
        let mut proof_expired = false;
        let response = cooldown.perform(&owner(Some(&proof.profile.identity)), &clock, || {
            let (response, plan) = send_with_stamp(login, stamp, &current, clock(), |token| {
                if !proof.valid_at(clock()) {
                    proof_expired = true;
                    return Err(profile_unavailable().with_unverified_owner());
                }
                send(ENDPOINT, token)
            })?;
            credential_plan = plan;
            Ok(response)
        });
        // Record throttling for the request's verified owner before rejecting a switched profile.
        if !current() { return Err(identity_changed()); }
        if proof_expired && attempt == 0 && response.as_ref().err().is_some_and(|error| error.owner_unverified) {
            continue;
        }
        return checked_usage(login, expected, proof.profile, credential_plan, response?);
    }
    Err(profile_unavailable().with_unverified_owner())
}

fn checked_usage(login: &Login, expected: &Identity, profile: AttestedProfile,
    credential_plan: Option<String>, response: http::UsageResponse,
) -> Result<VerifiedUsage, ReadError> {
    match response.status {
        200 => {
            let body = response.body.map_err(|_| ReadError::invalid("Claude"))?;
            let mut identity = profile.identity;
            identity.account_type = expected.account_type.clone().or(identity.account_type);
            identity.workspace = expected.workspace.clone().or(identity.workspace);
            Ok(VerifiedUsage { body, plan: profile.plan.or(credential_plan), identity })
        }
        401 => Err(expired(login, "saved sign-in was rejected".into()).with_unverified_owner()),
        403 => Err(ReadError::new("Claude denied access to usage for this sign-in.")),
        _ => Err(ReadError::failed("Claude")),
    }
}

/// The raw usage body of the default sign-in, for diagnostics (printed with strings redacted).
pub fn raw_usage() -> Result<Vec<u8>, ReadError> {
    let login = Login::default_login();
    fetch_usage(&login, login.identity().as_ref(), login.revision().as_ref()).map(|usage| usage.body)
}

/// Prefers the `limits` list; falls back to `five_hour`/`seven_day[_model]`. Percentages are 0–100.
pub fn report(data: &[u8], plan: Option<String>) -> Result<UsageReport, ReadError> {
    let root: Value = serde_json::from_slice(data).map_err(|_| ReadError::invalid("Claude"))?;
    if !root.is_object() {
        return Err(ReadError::invalid("Claude"));
    }
    if let Some(limits) = root.get("limits").filter(|value| !value.is_null()) {
        if !limits.as_array().is_some_and(|rows| rows.iter().all(Value::is_object)) {
            return Err(ReadError::invalid("Claude"));
        }
    }
    let scoped = limit_entries(root.get("limits").and_then(Value::as_array).map(Vec::as_slice).unwrap_or(&[]));
    let (entries, calibration_reading) = if scoped.is_empty() {
        (legacy_entries(&root), None)
    } else {
        let mut reading = Reading::default();
        let mut entries = Vec::with_capacity(scoped.len());
        for (entry, scope) in scoped {
            reading.scopes.entry(entry.id.clone()).and_modify(|scope| {
                *scope = Scope::Unsupported("Multiple limits share this identifier");
            }).or_insert(scope);
            entries.push(entry);
        }
        (entries, Some(reading))
    };
    if entries.is_empty() {
        return Err(ReadError::invalid("Claude"));
    }
    Ok(UsageReport { entries, plan, calibration_reading, details: details(&root),
        promotions: promotions(&root), ..Default::default() })
}

/// Whether a limit's `scope` narrows it: null, empty and nested empty fields leave it account-wide.
fn scoped(scope: &Value) -> bool {
    match scope {
        Value::Null => false,
        Value::Object(fields) => fields.values().any(scoped),
        Value::String(name) => !name.trim().is_empty(),
        _ => true,
    }
}

fn limit_entries(limits: &[Value]) -> Vec<(Entry, Scope)> {
    let mut ordered: Vec<(i32, Entry, Scope)> = Vec::new();
    for limit in limits {
        let used = limit.get("percent").and_then(json_number).filter(|used| *used >= 0.0);
        let group = limit.get("group").and_then(Value::as_str).unwrap_or("").to_lowercase();
        let kind = limit.get("kind").and_then(Value::as_str).map(str::to_lowercase).unwrap_or_else(|| group.clone());
        let minutes = if group == "session" || kind.starts_with("session") {
            Some(300)
        } else if group == "weekly" || kind.starts_with("weekly") {
            Some(10_080)
        } else {
            None
        };
        let scope = limit.get("scope");
        let scope_name = scope
            .and_then(|s| s.get("model"))
            .and_then(|m| m.get("display_name"))
            .and_then(Value::as_str)
            .or_else(|| scope.and_then(|s| s.get("model")).and_then(|m| m.get("id")).and_then(Value::as_str))
            .or_else(|| scope.and_then(|s| s.get("surface")).and_then(|m| m.get("display_name")).and_then(Value::as_str))
            .or_else(|| scope.and_then(|s| s.get("surface")).and_then(Value::as_str))
            .or_else(|| scope.and_then(|s| s.get("surface")).and_then(|m| m.get("id")).and_then(Value::as_str))
            // A scope without a recognized name is still a separate cap, never the main limit.
            .or_else(|| scope.filter(|s| scoped(s)).map(|_| "Scoped limit"))
            .map(str::to_string);
        // Keep recognized caps when their usage is unknown: dropping one makes routing
        // incorrectly treat that model as unrestricted.
        if minutes.is_none() && scope_name.is_none() && used.is_none() { continue; }
        let bucket_id = scope_name.as_ref().map(|n| n.to_lowercase().replace(' ', "_")).unwrap_or_else(|| "claude".into());
        let window = Window::new(used, minutes, limit.get("resets_at").and_then(parse_timestamp), None);
        let order = if scope_name.is_none() { 0 } else { 10 } + if minutes == Some(300) { 0 } else { 1 };
        ordered.push((order, Entry {
            id: format!("{bucket_id}/{kind}"),
            bucket_id,
            bucket_name: scope_name.unwrap_or_else(|| "Claude".into()),
            window,
        }, claude_limit_scope(scope)));
    }
    ordered.sort_by(|a, b| (a.0, &a.1.id).cmp(&(b.0, &b.1.id)));
    ordered.into_iter().map(|(_, entry, scope)| (entry, scope)).collect()
}

fn legacy_entries(root: &Value) -> Vec<Entry> {
    let mut ordered: Vec<(i32, Entry)> = Vec::new();
    for (key, value) in root.as_object().into_iter().flatten() {
        if value.is_null() { continue; }
        let used = value.get("utilization").and_then(json_number).filter(|used| *used >= 0.0);
        let (prefix, minutes) = if key.starts_with("five_hour") {
            ("five_hour", 300)
        } else if key.starts_with("seven_day") {
            ("seven_day", 10_080)
        } else {
            continue;
        };
        let model = key[prefix.len()..].trim_start_matches('_').to_string();
        if model == "breakdown" {
            continue;
        }
        let bucket_id = if model.is_empty() { "claude".to_string() } else { model.clone() };
        let bucket_name = if model.is_empty() { "Claude".to_string() } else { bucket_label(&model) };
        let window = Window::new(used, Some(minutes), value.get("resets_at").and_then(parse_timestamp), None);
        let order = if model.is_empty() { 0 } else { 10 } + if minutes == 300 { 0 } else { 1 };
        ordered.push((order, Entry { id: format!("{bucket_id}/{prefix}"), bucket_id, bucket_name, window }));
    }
    ordered.sort_by(|a, b| (a.0, &a.1.id).cmp(&(b.0, &b.1.id)));
    ordered.into_iter().map(|(_, e)| e).collect()
}

fn bucket_label(model: &str) -> String {
    if model == "oauth_apps" {
        return "OAuth apps".into();
    }
    model.split('_').map(capitalize).collect::<Vec<_>>().join(" ")
}

/// Weekly use by surface (Claude Code, chats, Cowork) and paid extra usage when enabled.
fn details(root: &Value) -> Vec<Detail> {
    let mut details = Vec::new();
    if let Some(rows) = root.get("seven_day_breakdown").and_then(|b| b.get("rows")).and_then(Value::as_array) {
        let parts: Vec<String> = rows
            .iter()
            .filter_map(|row| {
                let name = row.get("display_name")?.as_str()?;
                let percent = row.get("percent").and_then(json_number)?;
                (percent > 0.0).then(|| format!("{name} {}%", percent.round() as i64))
            })
            .collect();
        if !parts.is_empty() {
            details.push(Detail {
                label: "Week by surface".into(),
                value: parts.join(" · "),
                highlight: false,
                help: Some("Share of this week's usage by where it happened.".into()),
            });
        }
    }
    if let Some(extra) = root.get("extra_usage") {
        if extra.get("is_enabled").and_then(Value::as_bool) == Some(true) {
            if let Some(used) = extra.get("used_credits").and_then(json_number) {
                let limit = extra.get("monthly_limit").and_then(json_number);
                let mut value = format!("${:.2}", used / 100.0);
                if let Some(limit) = limit {
                    value += &format!(" of ${:.0}", limit / 100.0);
                }
                details.push(Detail { label: "Extra usage".into(), value, highlight: false, help: Some("Paid usage beyond the plan this month.".into()) });
            }
        }
    }
    details
}

/// Dollar credits appear as objects with `limit_dollars`; their keys are internal codenames, so any
/// such object with a positive limit is retained. Missing balance/usage stays informational.
pub fn promotions(root: &Value) -> Vec<Promotion> {
    let mut keys: Vec<&String> = root.as_object().map(|o| o.keys().collect()).unwrap_or_default();
    keys.sort();
    let mut promotions = Vec::new();
    for key in keys {
        let object = &root[key.as_str()];
        let Some(limit) = object.get("limit_dollars").and_then(json_number).filter(|l| *l > 0.0) else { continue };
        let remaining = object
            .get("remaining_dollars")
            .and_then(json_number)
            .filter(|value| (0.0..=limit).contains(value))
            .or_else(|| object.get("used_dollars").and_then(json_number).filter(|used| *used >= 0.0).map(|used| (limit - used).max(0.0)));
        if remaining.is_some_and(|value| value <= 0.0) {
            continue;
        }
        let title = if key.contains("promo") { "Promotional credit" } else { "Usage credit" };
        let value = match remaining {
            Some(remaining) if (remaining - limit).abs() < 0.005 => format!("${:.0} unused", limit),
            Some(remaining) => format!("${:.0} of ${:.0} left", remaining, limit),
            None => format!("Balance unavailable · ${:.0} limit", limit),
        };
        promotions.push(Promotion {
            id: format!("claude/credit/{key}"),
            provider: Provider::Claude,
            kind: PromoKind::Credit,
            title: title.into(),
            value,
            expires: object.get("resets_at").and_then(parse_timestamp),
            date: None,
            url: Some(SETTINGS_URL.into()),
            actionable: remaining.is_some(),
        });
    }
    promotions
}

// MARK: Sign-in renewal

pub fn find_cli() -> Option<PathBuf> {
    let local = home().join(".local").join("bin").join("claude.exe");
    if local.is_file() {
        return Some(local);
    }
    which("claude", &[".exe"]).into_iter().next()
}

/// `~\.claude-<name>` for a one-time sign-in to Claude Desktop's account: from the email's local
/// part (or the account UUID), the first folder that does not exist yet.
pub fn setup_folder(home: &Path, email: Option<&str>, account_uuid: &str, exists: impl Fn(&Path) -> bool) -> PathBuf {
    let fallback = || format!("desktop-{}", account_uuid.chars().filter(char::is_ascii_alphanumeric).take(8).collect::<String>().to_ascii_lowercase());
    let source = email.and_then(|e| e.split('@').next()).map(str::to_string).unwrap_or_else(fallback);
    let name: String = source.to_lowercase().chars()
        .map(|c| if c.is_ascii_alphanumeric() || "-_.".contains(c) { c } else { '-' }).collect();
    let name = name.trim_matches(|c| c == '-' || c == '.').to_string();
    let name = if name.is_empty() { fallback() } else { name };
    let mut candidate = home.join(format!(".claude-{name}"));
    let mut suffix = 2;
    while exists(&candidate) {
        candidate = home.join(format!(".claude-{name}-{suffix}"));
        suffix += 1;
    }
    candidate
}

fn sign_in_command(login: &Login, executable: &Path, directory: &Path,
    inherited: impl IntoIterator<Item = std::ffi::OsString>,
) -> Result<Command, ReadError> {
    if !login.dir.is_absolute() || !executable.is_absolute() || !directory.is_absolute()
        || (!login.custom && !same_folder(&login.dir, &home().join(".claude")))
    {
        return Err(ReadError::new("Claude Code sign-in needs an absolute profile and executable path."));
    }
    let mut command = Command::new(executable);
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NEW_CONSOLE: u32 = 0x0000_0010;
        command.creation_flags(CREATE_NEW_CONSOLE);
    }
    for name in inherited {
        let upper = name.to_string_lossy().to_ascii_uppercase();
        if upper.starts_with("ANTHROPIC_") || upper.starts_with("CLAUDE_") || upper == "CLAUDECODE" {
            command.env_remove(name);
        }
    }
    if login.custom { command.env("CLAUDE_CONFIG_DIR", &login.dir); }
    else { command.env_remove("CLAUDE_CONFIG_DIR"); }
    command.args(["auth", "login"]).current_dir(directory);
    Ok(command)
}

fn sign_in_changed() -> ReadError {
    ReadError::new("Claude Code sign-in changed before launch. Refresh the account and try again.")
}

/// User-triggered browser sign-in for one exact profile. Claude Code owns all credential writes.
pub(crate) fn open_sign_in(login: &Login, current: impl Fn() -> bool) -> Result<(), ReadError> {
    if !current() { return Err(sign_in_changed()); }
    let _lease = crate::quota_accounts::CacheLock::acquire_file(&app_data_dir().join("claude-auth-login.lock"))
        .map_err(|_| ReadError::new("A Claude Code sign-in is already open or could not be started."))?;
    let executable = find_cli().ok_or_else(|| ReadError::new("Install the Claude Code CLI to sign in."))?;
    let directory = app_data_dir().join(format!("claude-sign-in-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&directory).map_err(|_| ReadError::new("Could not prepare the Claude Code sign-in console."))?;
    let inherited = std::env::vars_os().map(|(name, _)| name);
    let result = sign_in_command(login, &executable, &directory, inherited)
        .and_then(|command| run_sign_in(command, current));
    let _ = std::fs::remove_dir(&directory);
    result
}

fn run_sign_in(mut command: Command, current: impl FnOnce() -> bool) -> Result<(), ReadError> {
    if !current() { return Err(sign_in_changed()); }
    let mut child = command.spawn().map_err(|_| ReadError::new("Could not open Claude Code sign-in."))?;
    let deadline = Instant::now() + Duration::from_secs(600);
    loop {
        match child.try_wait() {
            Ok(Some(status)) if status.success() => return Ok(()),
            Ok(Some(_)) => return Err(ReadError::new("Claude Code sign-in did not complete. Try again from the account row.")),
            Ok(None) if Instant::now() < deadline => std::thread::sleep(Duration::from_millis(250)),
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                return Err(ReadError::new("Claude Code sign-in did not finish in time."));
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const USAGE: &str = include_str!("../fixtures/claude-usage.json");

    #[test]
    fn sign_in_command_targets_one_absolute_profile_and_removes_provider_overrides() {
        let root = std::env::temp_dir().join("meter-synthetic-sign-in");
        let login = Login { dir: root.join(".claude-fixture"), custom: true };
        let executable = root.join("claude.exe");
        let working = root.join("empty-project");
        let inherited = ["anthropic_api_key", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_BASE_URL",
            "CLAUDE_CODE_OAUTH_TOKEN", "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CONFIG_DIR", "CLAUDECODE", "PATH"];
        let command = sign_in_command(&login, &executable, &working, inherited.map(Into::into)).unwrap();
        assert_eq!(command.get_args().collect::<Vec<_>>(), ["auth", "login"]);
        assert_eq!(command.get_current_dir(), Some(working.as_path()));
        let env: std::collections::BTreeMap<_, _> = command.get_envs().collect();
        assert_eq!(env[std::ffi::OsStr::new("CLAUDE_CONFIG_DIR")], Some(login.dir.as_os_str()));
        for key in inherited.into_iter().filter(|key| !matches!(*key, "PATH" | "CLAUDE_CONFIG_DIR")) {
            assert_eq!(env[std::ffi::OsStr::new(key)], None);
        }
        assert!(!env.contains_key(std::ffi::OsStr::new("PATH")));
        let error = run_sign_in(command, || false).unwrap_err();
        assert!(error.message.contains("changed before launch"));
        let default = Login { dir: home().join(".claude"), custom: false };
        assert!(sign_in_command(&default, &executable, &working, []).unwrap().get_envs()
            .any(|(key, value)| key == "CLAUDE_CONFIG_DIR" && value.is_none()));
        let relative = Login { dir: PathBuf::from(".claude-work"), custom: true };
        assert!(sign_in_command(&relative, &executable, &working, []).is_err());
        assert!(sign_in_command(&login, Path::new("claude.exe"), &working, []).is_err());
    }

    #[test]
    fn desktop_setup_folder_is_safe() {
        let home = Path::new("synthetic-home");
        let none = |_: &Path| false;
        assert_eq!(setup_folder(home, Some("Test.Name@example.com"), "abcd", none), home.join(".claude-test.name"));
        assert_eq!(setup_folder(home, None, "ABCD1234-AAAA", none), home.join(".claude-desktop-abcd1234"));
        assert_eq!(setup_folder(home, Some("a b&c@x"), "u", none), home.join(".claude-a-b-c"));
        let taken = [home.join(".claude-test"), home.join(".claude-test-2")];
        assert_eq!(setup_folder(home, Some("test@x"), "u", |p| taken.iter().any(|t| t == p)), home.join(".claude-test-3"));
    }

    #[test]
    fn desktop_peer_reading_only_without_a_local_sign_in() {
        let synced = || Some(crate::model::UsageReport { account: Some("desk@example.com".into()), source_device: Some("Mac".into()), ..Default::default() });
        let local = vec![Some(Identity { email: "desk@example.com".into(), account_uuid: Some("UUID-DESK".into()), ..Default::default() })];
        let other = vec![Some(Identity { email: "cli@example.com".into(), account_uuid: Some("uuid-cli".into()), ..Default::default() }), None];
        assert!(desktop_peer_reading(&local, Some("uuid-desk"), |_| synced()).is_none(), "a local sign-in for Desktop's account is read directly");
        assert_eq!(desktop_peer_reading(&other, Some("uuid-desk"), |id| { assert_eq!(id, "uuid-desk"); synced() })
            .and_then(|r| r.source_device), Some("Mac".into()));
        assert!(desktop_peer_reading(&other, None, |_| synced()).is_none(), "without a Desktop account nothing changes");
        assert!(desktop_peer_reading(&other, Some("uuid-desk"), |_| None).is_none(), "without a synced reading the fallback stays");
    }

    #[test]
    fn limits_list_wins_over_legacy_keys() {
        let report = report(USAGE.as_bytes(), Some("Max 20x".into())).unwrap();
        let ids: Vec<&str> = report.entries.iter().map(|e| e.id.as_str()).collect();
        assert_eq!(ids, ["claude/session", "claude/weekly_all", "fable/weekly_scoped"]);
        assert_eq!(report.entries[2].bucket_name, "Fable");
        assert_eq!(report.entries[2].window.label(), "Week");
        assert_eq!(report.preferred_entry().unwrap().id, "claude/weekly_all");
    }

    #[test]
    fn credits_details_and_extra_usage() {
        let report = report(USAGE.as_bytes(), None).unwrap();
        assert_eq!(report.promotions.len(), 1);
        assert_eq!(report.promotions[0].value, "$40 unused");
        assert_eq!(report.promotions[0].id, "claude/credit/sample_credit");
        assert_eq!(report.promotions[0].expires, crate::util::parse_timestamp_str("2026-03-01T07:59:00Z"));
        assert_eq!(report.details[0].value, "Claude Code 70% · Chats 30%");
        assert_eq!(report.details[1].value, "$12.34 of $50");
    }

    #[test]
    fn legacy_keys_without_limits() {
        let legacy = br#"{"five_hour":{"utilization":10,"resets_at":"2026-09-26T19:49:59Z"},"seven_day":{"utilization":20},"seven_day_opus":{"utilization":50}}"#;
        let report = report(legacy, None).unwrap();
        let ids: Vec<&str> = report.entries.iter().map(|e| e.id.as_str()).collect();
        assert_eq!(ids, ["claude/five_hour", "claude/seven_day", "opus/seven_day"]);
        assert!(super::report(b"{}", None).is_err());
        assert!(super::report(b"[]", None).is_err());
    }

    #[test]
    fn account_identity_from_config() {
        let config = br#"{"numStartups":3,"oauthAccount":{"emailAddress":"someone@example.com","organizationType":"claude_for_teams","organizationName":"Work team","accountUuid":"acct-1","organizationUuid":"org-1"}}"#;
        let identity = identity_from_config(config).unwrap();
        assert_eq!(identity.email, "someone@example.com");
        assert_eq!(identity.account_type.as_deref(), Some("claude_for_teams"));
        assert_eq!(identity.workspace.as_deref(), Some("Work team"));
        assert_eq!(identity.account_uuid.as_deref(), Some("acct-1"));
        assert_eq!(identity.organization_uuid.as_deref(), Some("org-1"));
        assert_eq!(identity_from_config(br#"{"oauthAccount":{"emailAddress":""}}"#), None);
        assert_eq!(identity_from_config(b"{}"), None);
    }

    #[test]
    fn malformed_recognized_caps_remain_unknown() {
        for invalid in [Value::Null, serde_json::json!("unknown"), serde_json::json!(true), serde_json::json!(-1)] {
            for payload in [
                serde_json::json!({"limits":[{"group":"weekly","kind":"weekly_all","percent":20},
                    {"group":"weekly","kind":"weekly_scoped","percent":invalid,"scope":{"model":{"display_name":"Sonnet"}}}]}),
                serde_json::json!({"seven_day":{"utilization":20},"seven_day_sonnet":{"utilization":invalid}}),
            ] {
                let reading = report(&serde_json::to_vec(&payload).unwrap(), None).unwrap();
                assert_eq!(reading.entries.len(), 2, "a recognized cap cannot disappear");
                assert_eq!(reading.entries[0].window.used, Some(20.0));
                assert_eq!(reading.entries[1].bucket_id, "sonnet");
                assert_eq!(reading.entries[1].window.used, None);
            }
        }
        for payload in [serde_json::json!({"seven_day":{"utilization":20}}),
            serde_json::json!({"seven_day":{"utilization":20},"seven_day_sonnet":null})] {
            assert_eq!(report(&serde_json::to_vec(&payload).unwrap(), None).unwrap().entries.len(), 1,
                "absent and wholly null optional caps remain absent");
        }
        for payload in [serde_json::json!({"limits":[{"group":"weekly","percent":20},false],"seven_day":{"utilization":20}}),
            serde_json::json!({"limits":{},"seven_day":{"utilization":20}})] {
            assert!(report(&serde_json::to_vec(&payload).unwrap(), None).is_err(), "a malformed list cannot silently fall back");
        }
        let identified = report(br#"{"limits":[{"group":"weekly","percent":20},{"group":"weekly","scope":{"model":{"id":"sonnet"}}}]}"#, None).unwrap();
        assert_eq!(identified.entries[1].bucket_id, "sonnet");
        assert_eq!(identified.entries[1].window.used, None);
    }

    #[test]
    fn structured_calibration_requires_native_model_and_surface_scope() {
        let structured = report(br#"{"limits":[
            {"group":"weekly","kind":"weekly_all","percent":20},
            {"group":"weekly","kind":"weekly_exact","percent":30,"scope":{"model":{"id":"claude-sonnet-4-6","display_name":"Sonnet"},"surface":{"id":"claude_code"}}},
            {"group":"weekly","kind":"weekly_display","percent":40,"scope":{"model":{"display_name":"Sonnet"}}},
            {"group":"weekly","kind":"weekly_web","percent":10,"scope":{"surface":{"id":"web","display_name":"Web"}}},
            {"group":"weekly","kind":"weekly_duplicate","percent":25},
            {"group":"weekly","kind":"weekly_duplicate","percent":35}
        ]}"#, None).unwrap();
        assert_eq!(structured.entries.len(), 6);
        let scopes = structured.calibration_reading.unwrap().scopes;
        assert_eq!(scopes["claude/weekly_all"], Scope::All);
        assert_eq!(scopes["sonnet/weekly_exact"], Scope::Model("claude-sonnet-4-6".into()));
        for id in ["sonnet/weekly_display", "web/weekly_web", "claude/weekly_duplicate"] {
            assert!(matches!(scopes[id], Scope::Unsupported(_)));
        }
        let legacy = report(br#"{"seven_day":{"utilization":20}}"#, None).unwrap();
        assert!(legacy.calibration_reading.is_none());
    }

    #[test]
    fn a_scope_without_a_known_name_is_a_separate_cap() {
        use serde_json::json;
        let read = |scope: Value| report(json!({"limits": [
            {"group":"weekly","kind":"weekly_all","percent":5,"scope":null},
            {"group":"weekly","kind":"weekly_scoped","percent":100,"scope":scope}]}).to_string().as_bytes(), None).unwrap();
        for (scope, bucket) in [(json!({"surface": {"id": "office"}}), "office"), (json!({"region": "eu"}), "scoped_limit"),
            (json!({"model": {"tier": "x"}}), "scoped_limit")] {
            let report = read(scope);
            assert_eq!(report.entries.iter().map(|e| e.bucket_id.as_str()).collect::<Vec<_>>(), ["claude", bucket]);
            assert_eq!(report.preferred_entry().unwrap().window.used, Some(5.0), "the week stays the main limit");
        }
        for unscoped in [json!({}), json!({"model": null, "surface": null}), json!({"model": {}, "surface": {}}), json!(""),
            json!({"model": {"id": null, "display_name": null}, "surface": null})] {
            assert!(read(unscoped).entries.iter().all(|e| e.bucket_id == "claude"));
        }
    }

    #[test]
    fn credit_balance_requires_reported_usage_or_remaining() {
        for object in [serde_json::json!({"limit_dollars":250}), serde_json::json!({"limit_dollars":250,"used_dollars":null}),
            serde_json::json!({"limit_dollars":250,"used_dollars":"unknown"}), serde_json::json!({"limit_dollars":250,"used_dollars":-1}),
            serde_json::json!({"limit_dollars":250,"remaining_dollars":true})] {
            let promos = promotions(&serde_json::json!({"promo":object}));
            assert_eq!(promos.len(), 1);
            assert!(!promos[0].actionable);
            assert!(promos[0].value.contains("Balance unavailable"));
        }
        for (object, value) in [(serde_json::json!({"limit_dollars":250,"used_dollars":0}), "$250 unused"),
            (serde_json::json!({"limit_dollars":250,"used_dollars":50}), "$200 of $250 left"),
            (serde_json::json!({"limit_dollars":250,"remaining_dollars":100}), "$100 of $250 left")] {
            let promos = promotions(&serde_json::json!({"promo":object}));
            assert_eq!(promos[0].value, value);
            assert!(promos[0].actionable);
        }
        assert!(promotions(&serde_json::json!({"promo":{"limit_dollars":250,"remaining_dollars":0}})).is_empty());
    }

    #[test]
    fn credentials_and_plan() {
        let data = br#"{"claudeAiOauth":{"accessToken":"x","expiresAt":1790134186856,"subscriptionType":"max","rateLimitTier":"default_claude_max_20x"}}"#;
        let credentials = Credentials::parse(data).unwrap();
        assert_eq!(credentials.plan.as_deref(), Some("Max 20x"));
        assert_eq!(credentials.expires_at, Some(1_790_134_186.856));
        assert!(Credentials::parse(br#"{"claudeAiOauth":{"accessToken":""}}"#).is_none());
        assert_eq!(plan_label(Some("pro"), None).as_deref(), Some("Pro"));
        // A long-lived sign-in saves `expiresAt: 0`: no known expiry, not expired.
        let long_lived = Credentials::parse(br#"{"claudeAiOauth":{"accessToken":"x","expiresAt":0,"subscriptionType":"team"}}"#).unwrap();
        assert_eq!(long_lived.expires_at, None);
    }

    #[test]
    fn cleared_provider_sign_in_offers_login_but_damaged_json_does_not() {
        let dir = std::env::temp_dir().join(format!("meter-cleared-login-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir(&dir).unwrap();
        let login = Login { dir: dir.clone(), custom: true };
        std::fs::write(login.credentials_file(), br#"{"claudeAiOauth":{"accessToken":"","refreshToken":"","expiresAt":0}}"#).unwrap();
        let cleared = login.credentials().err().unwrap();
        assert_eq!(cleared.fix, Some(Fix::RenewClaude));
        assert!(!cleared.login_expired && cleared.retry_at.is_none());
        std::fs::write(login.credentials_file(), br#"{"claudeAiOauth":{"accessToken":"","refreshToken":"synthetic","expiresAt":0}}"#).unwrap();
        assert!(login.credentials().err().unwrap().fix.is_none(), "An incomplete credential update is not a proven cleared sign-in");
        std::fs::write(login.credentials_file(), b"{truncated").unwrap();
        let damaged = login.credentials().err().unwrap();
        assert!(damaged.fix.is_none() && damaged.alternate_login);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn desktop_account_reads_only_the_account_key() {
        let config = br#"{"locale":"en-US","oauth:tokenCache":"opaque","lastKnownAccountUuid":" acct-1 "}"#;
        assert_eq!(desktop_account_from(config).as_deref(), Some("acct-1"));
        assert_eq!(desktop_account_from(br#"{"lastKnownAccountUuid":""}"#), None);
        assert_eq!(desktop_account_from(b"{}"), None);
        assert_eq!(desktop_account_from(b"not json"), None);
    }

    fn folder(root: &Path, name: &str, email: Option<&str>, org: &str, credentials: bool) -> PathBuf {
        let dir = root.join(name);
        std::fs::create_dir_all(&dir).unwrap();
        if let Some(email) = email {
            let config = serde_json::json!({"oauthAccount": {"emailAddress": email, "organizationType": "claude_max", "organizationName": org, "accountUuid": format!("uuid-{email}")}});
            std::fs::write(dir.join(".claude.json"), config.to_string()).unwrap();
        }
        if credentials {
            std::fs::write(dir.join(".credentials.json"), br#"{"claudeAiOauth":{"accessToken":"x"}}"#).unwrap();
        }
        dir
    }

    #[test]
    fn duplicate_profiles_retry_only_local_auth_failures_and_keep_other_organizations() {
        use std::sync::Mutex;
        let mut profile = Identity { account_uuid: Some("a".into()), organization_uuid: Some("org-a".into()), ..Default::default() };
        let mut alias = profile.clone();
        alias.email = "renamed@example.com".into();
        let mut other_org = profile.clone();
        other_org.organization_uuid = Some("org-b".into());
        profile.email = "old@example.com".into();
        let context = AccountContext {
            desktop: None, pinned: None, revisions: vec![None; 3],
            logins: [profile, alias, other_org].into_iter().enumerate().map(|(index, identity)| {
                (Login { dir: PathBuf::from(format!("fixture-{index}")), custom: true }, Some(identity))
            }).collect(),
        };
        for first in [
            None,
            Some(ReadError::new("Expired").with_fix(Fix::RenewClaude)),
            Some(ReadError { alternate_login: true, ..ReadError::new("Unreadable file") }),
            Some(ReadError { retry_at: Some(120.0), ..ReadError::new("429") }),
            Some(ReadError::network("Claude")),
        ] {
            let calls = Mutex::new(Vec::new());
            let result = read_profiles(&context, |index| {
                calls.lock().unwrap().push(index);
                if index == 0 {
                    if let Some(error) = &first { return Err(error.clone()); }
                }
                Ok(UsageReport::default())
            });
            let mut calls = calls.into_inner().unwrap();
            calls.sort_unstable();
            if first.as_ref().is_some_and(may_try_alias) {
                assert_eq!(calls, [0, 1, 2]);
                assert_eq!(result[0].0, 1);
            } else {
                assert_eq!(calls, [0, 2]);
                assert_eq!(result[0].0, 0);
            }
            assert_eq!(result[1].0, 2);
        }
    }

    const NOW: f64 = 1_800_000_000.0;

    struct Fixture(PathBuf);

    impl Fixture {
        fn new() -> Self {
            let path = std::env::temp_dir().join(format!("meter-claude-read-{}", uuid::Uuid::new_v4()));
            std::fs::create_dir(&path).unwrap();
            Self(path)
        }

        fn login(&self, name: &str, token: &str) -> Login {
            let dir = self.0.join(name);
            std::fs::create_dir(&dir).unwrap();
            let login = Login { dir, custom: true };
            std::fs::write(login.config_file(), br#"{"oauthAccount":{"emailAddress":"old@example.com","accountUuid":"ACCT-A","organizationUuid":"ORG-A"}}"#).unwrap();
            write_token(&login, token);
            login
        }

        fn cooldown(&self) -> Cooldown { Cooldown::test_at(self.0.join("cooldowns")) }
    }

    impl Drop for Fixture {
        fn drop(&mut self) { let _ = std::fs::remove_dir_all(&self.0); }
    }

    fn write_token(login: &Login, token: &str) {
        let value = serde_json::json!({"claudeAiOauth":{"accessToken":token, "rateLimitTier":"default_claude_max_20x"}});
        std::fs::write(login.credentials_file(), value.to_string()).unwrap();
    }

    fn response(status: u16, data: impl Into<Vec<u8>>) -> http::UsageResponse {
        http::UsageResponse { status, retry_after: None, server_date: None, body: Ok(data.into()) }
    }

    fn attestation(account: &str, org: &str) -> http::UsageResponse {
        response(200, serde_json::json!({
            "account": {"uuid": account, "email": "renamed@example.com"},
            "organization": {"uuid": org, "name": "Example workspace", "organization_type": "claude_max", "plan_display_name": "Ultra"}
        }).to_string().into_bytes())
    }

    fn attempt(login: &Login, fixture: &Fixture, cache: &Attestations, now: f64,
        send: impl Fn(&str, &str) -> Result<http::UsageResponse, ReadError>,
    ) -> Result<VerifiedUsage, ReadError> {
        fetch_usage_with(login, login.identity().as_ref(), login.revision().as_ref(), &fixture.cooldown(), cache, || now, send)
    }

    #[test]
    fn mismatched_account_or_organization_never_reads_quota_and_a_matching_alias_can() {
        let fixture = Fixture::new();
        let logins = [
            fixture.login("wrong-account", "wrong-account"),
            fixture.login("wrong-org", "wrong-org"),
            fixture.login("correct", "correct"),
            fixture.login("unused", "unused"),
        ];
        let context = AccountContext {
            desktop: Some("acct-a".into()), pinned: None,
            revisions: logins.iter().map(Login::revision).collect(),
            logins: logins.iter().cloned().map(|login| { let identity = login.identity(); (login, identity) }).collect(),
        };
        let calls = Mutex::new(Vec::new());
        let cache = Attestations::default();
        let results = read_profiles(&context, |index| {
            let result = attempt(&logins[index], &fixture, &cache, NOW, |endpoint, token| {
                calls.lock().unwrap().push((endpoint == PROFILE_ENDPOINT, token.to_string()));
                Ok(match (endpoint, token) {
                    (PROFILE_ENDPOINT, "wrong-account") => attestation("acct-b", "org-a"),
                    (PROFILE_ENDPOINT, "wrong-org") => attestation("acct-a", "org-b"),
                    (PROFILE_ENDPOINT, "correct") => attestation("acct-a", "org-a"),
                    (ENDPOINT, "correct") => response(200, USAGE.as_bytes()),
                    _ => panic!("unverified or already satisfied alias reached transport"),
                })
            });
            if index < 2 {
                let error = result.as_ref().err().unwrap();
                assert!(error.owner_unverified && error.alternate_login && !error.login_expired);
                assert_eq!(error.fix, Some(Fix::RenewClaude));
            }
            result
        });
        assert_eq!(results.len(), 1);
        assert_eq!(results[0].0, 2);
        let verified = results[0].1.as_ref().ok().unwrap();
        assert_eq!(verified.identity.email, "renamed@example.com");
        assert_eq!(verified.identity.account_uuid.as_deref(), Some("acct-a"));
        assert_eq!(verified.identity.organization_uuid.as_deref(), Some("org-a"));
        assert_eq!(verified.identity.workspace.as_deref(), Some("Example workspace"));
        assert_eq!(verified.identity.account_type.as_deref(), Some("claude_max"));
        assert_eq!(verified.plan.as_deref(), Some("Ultra"), "provider plan wins over saved Max 20x");
        assert_eq!(report(&verified.body, verified.plan.clone()).unwrap().plan.as_deref(), Some("Ultra"));
        assert_eq!(calls.into_inner().unwrap(), [
            (true, "wrong-account".to_string()), (true, "wrong-org".to_string()),
            (true, "correct".to_string()), (false, "correct".to_string()),
        ]);
    }

    #[test]
    fn cache_is_bounded_by_time_and_rechecks_the_exact_bearer_after_rotation() {
        let fixture = Fixture::new();
        let login = fixture.login("profile", "token-a");
        let cache = Attestations::default();
        let reads = std::cell::Cell::new(0);
        let send = |endpoint: &str, token: &str| {
            assert_eq!(token, "token-a");
            Ok(if endpoint == PROFILE_ENDPOINT {
                reads.set(reads.get() + 1);
                attestation("acct-a", "org-a")
            } else { response(200, USAGE.as_bytes()) })
        };
        for offset in [0.0, 5.0, 300.0, 1799.0, 1800.0] {
            assert!(attempt(&login, &fixture, &cache, NOW + offset, send).is_ok());
        }
        assert_eq!(reads.get(), 2, "only the initial request and the expired proof require /profile");

        write_token(&login, "token-b");
        let error = attempt(&login, &fixture, &cache, NOW + 1801.0, |endpoint, token| {
            assert_eq!((endpoint, token), (PROFILE_ENDPOINT, "token-b"));
            Ok(attestation("acct-b", "org-b"))
        }).err().unwrap();
        assert!(error.owner_unverified && !error.login_expired);
    }

    #[test]
    fn proof_expiring_after_the_cache_lookup_is_reverified_before_quota() {
        let fixture = Fixture::new();
        let login = fixture.login("profile", "token-a");
        let cache = Attestations::default();
        let send = |endpoint: &str, _: &str| {
            Ok(if endpoint == PROFILE_ENDPOINT { attestation("acct-a", "org-a") }
                else { response(200, USAGE.as_bytes()) })
        };
        assert!(attempt(&login, &fixture, &cache, NOW, send).is_ok());
        let clock_calls = std::cell::Cell::new(0);
        let clock = || {
            let call = clock_calls.get();
            clock_calls.set(call + 1);
            // Stamp, cache lookup and quota reservation see a still-valid proof. The clock
            // advances while the quota lease is held, before the transport sees the bearer.
            if call < 3 { NOW + ATTESTATION_TTL - 1.0 } else { NOW + ATTESTATION_TTL }
        };
        let requested = std::cell::RefCell::new(Vec::new());
        let error = fetch_usage_with(&login, login.identity().as_ref(), login.revision().as_ref(),
            &fixture.cooldown(), &cache, clock, |endpoint, _| {
                assert_eq!(endpoint, PROFILE_ENDPOINT, "no quota transport may use an expired proof");
                requested.borrow_mut().push("profile");
                Ok(attestation("acct-b", "org-b"))
            }).err().unwrap();
        assert_eq!(requested.into_inner(), ["profile"]);
        assert!(error.owner_unverified && error.fix == Some(Fix::RenewClaude));
    }

    #[test]
    fn rejected_profile_offers_sign_in_and_allows_a_working_duplicate() {
        let fixture = Fixture::new();
        let invalid = fixture.login("rejected", "token-rejected");
        let valid = fixture.login("valid", "token-valid");
        let cache = Attestations::default();
        let context = AccountContext { desktop: None, pinned: None,
            revisions: vec![invalid.revision(), valid.revision()],
            logins: [&invalid, &valid].into_iter().map(|login| (login.clone(), login.identity())).collect(),
        };
        let results = read_profiles(&context, |index| {
            let result = attempt(&context.logins[index].0, &fixture, &cache, NOW, |endpoint, token| {
                Ok(match (endpoint, token) {
                    (PROFILE_ENDPOINT, "token-rejected") => response(401, b"".as_slice()),
                    (PROFILE_ENDPOINT, "token-valid") => attestation("acct-a", "org-a"),
                    (ENDPOINT, "token-valid") => response(200, USAGE.as_bytes()),
                    _ => panic!("rejected profile reached quota transport"),
                })
            });
            if index == 0 {
                let error = result.as_ref().err().unwrap();
                assert!(error.owner_unverified && error.login_expired && may_try_alias(error));
                assert_eq!(error.fix, Some(Fix::RenewClaude));
            }
            result
        });
        assert_eq!(results.len(), 1);
        assert_eq!(results[0].0, 1);
        assert!(results[0].1.is_ok());
    }

    #[test]
    fn token_rotation_between_attestation_and_usage_blocks_even_with_same_file_revision() {
        let fixture = Fixture::new();
        let login = fixture.login("profile", "token-a");
        let original = login.revision();
        let error = attempt(&login, &fixture, &Attestations::default(), NOW, |endpoint, token| {
            assert_eq!((endpoint, token), (PROFILE_ENDPOINT, "token-a"));
            let path = login.credentials_file();
            let modified = std::fs::metadata(&path).unwrap().modified().unwrap();
            write_token(&login, "token-b");
            std::fs::OpenOptions::new().write(true).open(path).unwrap().set_modified(modified).unwrap();
            assert_eq!(login.revision(), original, "simulate a change invisible to the file revision");
            Ok(attestation("acct-a", "org-a"))
        }).err().unwrap();
        assert!(error.owner_unverified && error.message.contains("account changed"));
    }

    #[test]
    fn malformed_or_denied_attestations_stay_unknown_and_incomplete_local_metadata_requests_sign_in() {
        let fixture = Fixture::new();
        let login = fixture.login("profile", "token-a");
        let cache = Attestations::default();
        for (status, body) in [
            (200, "{}"),
            (200, r#"{"account":{"uuid":"acct-a","email":"renamed@example.com"},"organization":{"uuid":""}}"#),
            (200, r#"{"account":{"uuid":"acct-a","email":"invalid"},"organization":{"uuid":"org-a"}}"#),
            (403, ""), (500, ""),
        ] {
            let error = attempt(&login, &fixture, &cache, NOW, |endpoint, _| {
                assert_eq!(endpoint, PROFILE_ENDPOINT);
                Ok(response(status, body.as_bytes()))
            }).err().unwrap();
            assert!(error.owner_unverified && !error.login_expired && error.fix.is_none());
            assert!(!may_try_alias(&error));
        }

        std::fs::write(login.config_file(), br#"{"oauthAccount":{"emailAddress":"fixture@example.com","accountUuid":"acct-a"}}"#).unwrap();
        let error = attempt(&login, &fixture, &cache, NOW, |_, _| panic!("incomplete local ownership must not send"))
            .err().unwrap();
        assert!(error.owner_unverified && may_try_alias(&error) && !error.login_expired);
        assert_eq!(error.fix, Some(Fix::RenewClaude));
    }

    #[test]
    fn profile_throttle_blocks_even_verified_usage_and_cold_paths_until_its_durable_deadline() {
        let fixture = Fixture::new();
        let warm = fixture.login("warm", "token-a");
        let cold = fixture.login("cold", "token-b");
        let cache = Attestations::default();
        let read_a = |endpoint: &str, _: &str| {
            Ok(if endpoint == PROFILE_ENDPOINT { attestation("acct-a", "org-a") }
                else { response(200, USAGE.as_bytes()) })
        };
        assert!(attempt(&warm, &fixture, &cache, NOW, read_a).is_ok());
        let error = attempt(&cold, &fixture, &cache, NOW, |endpoint, _| {
            assert_eq!(endpoint, PROFILE_ENDPOINT);
            Ok(http::UsageResponse { status: 429, retry_after: Some("900".into()), server_date: None, body: Err(http::HttpError::Body) })
        }).err().unwrap();
        assert_eq!(error.retry_at, Some(NOW + 900.0));
        assert!(error.owner_unverified && !error.login_expired && !may_try_alias(&error));
        for login in [&warm, &cold] {
            let error = attempt(login, &fixture, &cache, NOW + 899.0,
                |_, _| panic!("an unknown-owner throttle must block both profile and usage transport")).err().unwrap();
            assert_eq!(error.retry_at, Some(NOW + 900.0));
        }
        assert!(attempt(&warm, &fixture, &cache, NOW + 900.0, read_a).is_ok());
    }

    #[test]
    fn direct_usage_path_rejects_revisions_and_blocks_repeated_transport_before_retry() {
        let fixture = Fixture::new();
        let login = fixture.login("profile", "token-a");
        let cache = Attestations::default();
        let error = attempt(&login, &fixture, &cache, NOW, |endpoint, _| {
            Ok(if endpoint == PROFILE_ENDPOINT { attestation("acct-a", "org-a") }
                else { http::UsageResponse { status: 429, retry_after: Some("900".into()), server_date: None, body: Err(http::HttpError::Body) } })
        }).err().unwrap();
        assert_eq!(error.retry_at, Some(NOW + 900.0));
        assert!(!error.owner_unverified, "the usage throttle follows a verified sign-in");
        for offset in [1.0, 2.0, 899.0] {
            let error = attempt(&login, &fixture, &cache, NOW + offset,
                |_, _| panic!("forced or raw usage must go through the same cooldown")).err().unwrap();
            assert_eq!(error.retry_at, Some(NOW + 900.0));
        }
        let error = attempt(&login, &fixture, &cache, NOW + 900.0, |endpoint, _| {
            assert_eq!(endpoint, ENDPOINT, "the profile proof is still valid");
            let mut config = std::fs::read(login.config_file()).unwrap();
            config.push(b' ');
            std::fs::write(login.config_file(), config).unwrap();
            Ok(response(200, USAGE.as_bytes()))
        }).err().unwrap();
        assert!(error.owner_unverified && error.message.contains("account changed"));
    }

    #[test]
    fn discovery_keeps_duplicate_folders_until_their_reads_can_be_compared() {
        let root = std::env::temp_dir().join(format!("ai-meter-logins-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        let main = folder(&root, ".claude", Some("a@example.com"), "A", true);
        let work = folder(&root, ".claude-work", Some("b@example.com"), "B", true);
        let backup = folder(&root, ".claude-backup", Some("a@example.com"), "A", true);
        let empty = folder(&root, ".claude-empty", None, "", false);
        let team = folder(&root, ".claude-team", Some("a@example.com"), "Team", true);
        let default = Login { dir: main.clone(), custom: true };
        let found = discover(default.clone(), vec![backup.clone(), empty, team.clone(), work.clone(), main.clone()], |_| false);
        let dirs: Vec<&Path> = found.iter().map(|l| l.dir.as_path()).collect();
        assert_eq!(dirs, [main.as_path(), backup.as_path(), team.as_path(), work.as_path()], "a duplicate can have the only usable credentials; empty has no sign-in");

        // A default folder without a sign-in drops out when others exist, and stays when alone.
        let unsigned = folder(&root, ".claude-unsigned", None, "", false);
        let found = discover(Login { dir: unsigned.clone(), custom: true }, vec![work.clone()], |_| false);
        assert_eq!(found.len(), 1);
        assert_eq!(found[0].dir, work);
        assert_eq!(discover(Login { dir: unsigned.clone(), custom: true }, vec![], |_| false).len(), 1);
        let duplicate = folder(&root, ".claude-duplicate", Some("b@example.com"), "B", false);
        let found = discover(Login { dir: duplicate, custom: true }, vec![work.clone()], |_| false);
        assert_eq!(found.len(), 1);
        assert_eq!(found[0].dir, work, "unsigned default identity cannot hide a signed duplicate");
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn headline_follows_desktop_then_pin_then_default() {
        let logins = vec![
            Login { dir: PathBuf::from(r"C:\Users\x\.claude"), custom: false },
            Login { dir: PathBuf::from(r"C:\Users\x\.claude-work"), custom: true },
        ];
        let identity = |uuid: &str| Some(Identity { email: "x@example.com".into(), account_uuid: Some(uuid.into()), ..Default::default() });
        let identities = vec![identity("one"), identity("two")];
        assert_eq!(headline(&logins, &identities, Some("TWO"), None).0, Some(1));
        assert_eq!(headline(&logins, &identities, Some("two"), Some(r"C:\Users\x\.claude")).0, Some(1), "Desktop wins over the pin");
        let (index, basis) = headline(&logins, &identities, Some("other"), Some(r"c:/users/x/.claude-work/"));
        assert_eq!(index, None, "unlinked Desktop never displays another account's usage");
        assert!(basis.contains("no Claude Code sign-in here"));
        assert_eq!(headline(&logins, &identities, None, None), (Some(0), "Default Claude Code sign-in".to_string()));
        assert_eq!(headline(&logins, &identities, None, Some(r"c:/users/x/.claude-work/")).0, Some(1), "without Desktop identity the pin still applies");
        assert_eq!(headline(&logins, &[None, None], Some("two"), Some(r"C:\elsewhere")).0, None);
    }
}
