//! Explicit local telemetry opt-in. Provider credentials are never opened or written.

mod managed_policy;
mod toml_guard;

use super::{hash, hash_like, receiver::valid_token};
use crate::model::Provider;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::{
    collections::{BTreeMap, BTreeSet},
    fs::{self, File, OpenOptions},
    io::{self, Read, Write},
    ops::Range,
    path::{Path, PathBuf},
    sync::Mutex,
};

const MAX_BYTES: usize = 1_048_576;
const BEGIN: &str = "# BEGIN AI METER LOCAL PLAN TELEMETRY v1";
const END: &str = "# END AI METER LOCAL PLAN TELEMETRY v1";
static UPDATE: Mutex<()> = Mutex::new(());

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Error {
    Unsupported,
    Invalid,
    Conflict,
    ManagedPolicy,
    PolicyUnavailable,
    UnsafeFile,
    Changed,
    Write,
}

impl std::fmt::Display for Error {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            Self::Unsupported => "This provider does not support local telemetry setup",
            Self::Invalid => "The provider configuration could not be safely read",
            Self::Conflict => "Existing telemetry settings require manual review",
            Self::ManagedPolicy => "Managed Claude Code settings require manual telemetry setup",
            Self::PolicyUnavailable => "Claude Code policy could not be checked safely",
            Self::UnsafeFile => "The configuration file cannot be safely edited",
            Self::Changed => "The provider configuration changed during setup",
            Self::Write => "The provider configuration could not be saved",
        })
    }
}

impl std::error::Error for Error {}

pub fn default_path(provider: Provider) -> Option<PathBuf> {
    let (variable, directory, file) = match provider {
        Provider::Claude => ("CLAUDE_CONFIG_DIR", ".claude", "settings.json"),
        Provider::Codex => ("CODEX_HOME", ".codex", "config.toml"),
        _ => return None,
    };
    Some(
        std::env::var_os(variable)
            .filter(|v| !v.is_empty())
            .map(PathBuf::from)
            .unwrap_or_else(|| crate::util::home().join(directory))
            .join(file),
    )
}

pub fn connect(provider: Provider, config: &Path, token: &str) -> Result<(), Error> {
    update(provider, config, token, true)
}

pub fn disconnect(provider: Provider, config: &Path, token: &str) -> Result<(), Error> {
    update(provider, config, token, false)
}

fn update(provider: Provider, config: &Path, token: &str, connect: bool) -> Result<(), Error> {
    update_with(
        provider,
        config,
        token,
        connect,
        |key| std::env::var_os(key),
        managed_policy::check_system,
    )
}

fn update_with(
    provider: Provider,
    config: &Path,
    token: &str,
    connect: bool,
    environment: impl Fn(&str) -> Option<std::ffi::OsString>,
    system_policy: impl FnOnce() -> Result<(), Error>,
) -> Result<(), Error> {
    if !valid_token(token) {
        return Err(Error::Invalid);
    }
    if !matches!(provider, Provider::Claude | Provider::Codex) {
        return Err(Error::Unsupported);
    }
    let _lock = UPDATE.lock().map_err(|_| Error::Write)?;
    safe_path(config)?;
    if provider == Provider::Claude && connect {
        managed_policy::check_cached(config)?;
        system_policy()?;
    }
    let original = snapshot(config)?;
    match provider {
        Provider::Claude => claude(config, original, token, connect, &environment),
        Provider::Codex => {
            let original_text = std::str::from_utf8(original.as_deref().unwrap_or_default())
                .map_err(|_| Error::Invalid)?;
            let updated = codex(original_text, token, connect)?;
            if updated != original_text {
                replace(config, original.as_deref(), updated.as_bytes())?;
            }
            Ok(())
        }
        _ => unreachable!(),
    }
}

fn codex(original: &str, token: &str, connect: bool) -> Result<String, Error> {
    let newline = if original.contains("\r\n") {
        "\r\n"
    } else {
        "\n"
    };
    let block = format!(
        "{newline}{BEGIN}{newline}[otel]{newline}log_user_prompt = false{newline}log_agent_responses = false{newline}log_guardian_assessments = false{newline}exporter = {{ otlp-http = {{ endpoint = \"http://127.0.0.1:4319/v1/logs\", protocol = \"json\", headers = {{ Authorization = \"Bearer {token}\" }} }} }}{newline}[otel.tool_result]{newline}max_bytes = 0{newline}{END}{newline}");
    if original.contains(BEGIN) || original.contains(END) {
        if original.matches(BEGIN).count() != 1
            || original.matches(END).count() != 1
            || !original.contains(&block)
        {
            return Err(Error::Conflict);
        }
        let unrelated = original.replacen(&block, "", 1);
        if connect {
            toml_guard::validate(&unrelated)?;
            return Ok(original.into());
        }
        return Ok(unrelated);
    }
    if !connect {
        return Ok(original.into());
    }
    toml_guard::validate(original)?;
    Ok(format!("{original}{block}"))
}

fn desired_claude(token: &str) -> BTreeMap<&'static str, String> {
    BTreeMap::from([
        ("CLAUDE_CODE_ENABLE_TELEMETRY", "1".into()),
        ("OTEL_METRICS_EXPORTER", "otlp".into()),
        ("OTEL_EXPORTER_OTLP_METRICS_PROTOCOL", "http/json".into()),
        (
            "OTEL_EXPORTER_OTLP_METRICS_ENDPOINT",
            "http://127.0.0.1:4319/v1/metrics".into(),
        ),
        (
            "OTEL_EXPORTER_OTLP_METRICS_HEADERS",
            format!("Authorization=Bearer {token}"),
        ),
        (
            "OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE",
            "cumulative".into(),
        ),
        ("OTEL_METRIC_EXPORT_INTERVAL", "60000".into()),
        ("OTEL_METRICS_INCLUDE_ACCOUNT_UUID", "true".into()),
    ])
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Receipt {
    version: u8,
    keys: BTreeMap<String, String>,
}

fn claude(
    config: &Path,
    original: Option<Vec<u8>>,
    token: &str,
    connect: bool,
    environment: &impl Fn(&str) -> Option<std::ffi::OsString>,
) -> Result<(), Error> {
    let receipt = config.with_extension("json.ai-meter-telemetry.json");
    let previous = snapshot(&receipt)?;
    let desired = desired_claude(token);
    let mut owned = match previous.as_deref() {
        None => BTreeMap::new(),
        Some(bytes) if bytes.len() <= 16_384 => {
            let stored: Receipt = serde_json::from_slice(bytes).map_err(|_| Error::Conflict)?;
            if stored.version != 1
                || stored
                    .keys
                    .iter()
                    .any(|(key, value)| !desired.contains_key(key.as_str()) || !hash_like(value))
            {
                return Err(Error::Conflict);
            }
            stored.keys
        }
        _ => return Err(Error::Conflict),
    };
    let mut bytes = original.clone().unwrap_or_else(|| b"{}\n".to_vec());
    let (root, env) = env_object(&bytes)?;
    if !connect {
        if owned.is_empty() {
            return Ok(());
        }
        for (key, digest) in owned {
            let (_, env) = env_object(&bytes)?;
            let Some(env) = env else {
                break;
            };
            if env
                .string(&key, &bytes)
                .and_then(|s| hash(&[&s]))
                .as_deref()
                == Some(&digest)
            {
                if let Some(range) = env.removal(&key) {
                    bytes.drain(range);
                }
            }
        }
        if original.as_deref().is_some_and(|old| old != bytes) {
            replace(config, original.as_deref(), &bytes)?;
        }
        remove(&receipt, previous.as_deref())?;
        return Ok(());
    }
    ensure_claude_environment(env.as_ref(), &bytes, &desired, environment)?;
    let mut added = Vec::new();
    for (key, value) in desired {
        if env.as_ref().is_some_and(|obj| obj.field(key).is_some()) {
            continue;
        }
        owned.insert(key.into(), hash(&[&value]).ok_or(Error::Write)?);
        added.push(format!("{}: {}", quote(key)?, quote(&value)?));
    }
    if added.is_empty() {
        return Ok(());
    }
    let member = added.join(",\n    ");
    let (position, addition) = if let Some(env) = env {
        (env.close, format!("{}\n    {member}\n  ", env.comma()))
    } else {
        (
            root.close,
            format!("{}\n  \"env\": {{\n    {member}\n  }}\n", root.comma()),
        )
    };
    bytes.splice(position..position, addition.bytes());
    let next = serde_json::to_vec(&Receipt {
        version: 1,
        keys: owned,
    })
    .map_err(|_| Error::Write)?;
    replace(&receipt, previous.as_deref(), &next)?;
    if let Err(error) = replace(config, original.as_deref(), &bytes) {
        let _ = match previous {
            Some(old) => replace(&receipt, Some(&next), &old),
            None => remove(&receipt, Some(&next)),
        };
        return Err(error);
    }
    Ok(())
}

fn ensure_claude_environment(
    env: Option<&Object>,
    bytes: &[u8],
    desired: &BTreeMap<&str, String>,
    environment: &impl Fn(&str) -> Option<std::ffi::OsString>,
) -> Result<(), Error> {
    let has = |key| env.is_some_and(|e| e.field(key).is_some());
    let get = |key| env.and_then(|e| e.string(key, bytes));
    for key in [
        "OTEL_EXPORTER_OTLP_ENDPOINT",
        "OTEL_EXPORTER_OTLP_HEADERS",
        "OTEL_EXPORTER_OTLP_PROTOCOL",
    ] {
        if has(key) || environment(key).is_some() {
            return Err(Error::Conflict);
        }
    }
    if get("CLAUDE_CODE_ENABLE_TELEMETRY").as_deref() != Some("1") {
        for key in ["OTEL_LOGS_EXPORTER", "OTEL_TRACES_EXPORTER"] {
            if (has(key) && get(key).as_deref() != Some("none"))
                || environment(key).is_some_and(|v| v != "none")
            {
                return Err(Error::Conflict);
            }
        }
    }
    for (key, value) in desired {
        if (has(key) && get(key).as_ref() != Some(value))
            || environment(key).is_some_and(|v| v != value.as_str())
        {
            return Err(Error::Conflict);
        }
    }
    Ok(())
}

fn quote(text: &str) -> Result<String, Error> {
    serde_json::to_string(text).map_err(|_| Error::Invalid)
}

struct Field {
    key: String,
    start: usize,
    value: Range<usize>,
}
struct Object {
    fields: Vec<Field>,
    close: usize,
}

fn env_object(bytes: &[u8]) -> Result<(Object, Option<Object>), Error> {
    let parsed: Value = serde_json::from_slice(bytes).map_err(|_| Error::Invalid)?;
    if !parsed.is_object() {
        return Err(Error::Invalid);
    }
    let root = Object::parse(bytes, 0..bytes.len())?;
    let env = root
        .field("env")
        .map(|field| Object::parse(bytes, field.value.clone()))
        .transpose()?;
    Ok((root, env))
}

impl Object {
    fn parse(bytes: &[u8], range: Range<usize>) -> Result<Self, Error> {
        let mut i = range.start;
        skip(bytes, &mut i);
        if bytes.get(i) != Some(&b'{') {
            return Err(Error::Invalid);
        }
        i += 1;
        skip(bytes, &mut i);
        let mut fields = Vec::new();
        let mut keys = BTreeSet::new();
        while bytes.get(i) != Some(&b'}') && i < range.end {
            let start = i;
            let end = string_end(bytes, i, range.end)?;
            let key: String = serde_json::from_slice(&bytes[i..end]).map_err(|_| Error::Invalid)?;
            if !keys.insert(key.clone()) {
                return Err(Error::Invalid);
            }
            i = end;
            skip(bytes, &mut i);
            if bytes.get(i) != Some(&b':') {
                return Err(Error::Invalid);
            }
            i += 1;
            skip(bytes, &mut i);
            let value = value_range(bytes, &mut i, range.end)?;
            fields.push(Field { key, start, value });
            if bytes.get(i) == Some(&b',') {
                i += 1;
                skip(bytes, &mut i);
            }
        }
        if i >= range.end {
            return Err(Error::Invalid);
        }
        Ok(Self { fields, close: i })
    }

    fn comma(&self) -> &str {
        if self.fields.is_empty() {
            ""
        } else {
            ","
        }
    }
    fn field(&self, key: &str) -> Option<&Field> {
        self.fields.iter().find(|field| field.key == key)
    }
    fn string(&self, key: &str, bytes: &[u8]) -> Option<String> {
        serde_json::from_slice(&bytes[self.field(key)?.value.clone()]).ok()
    }
    fn removal(&self, key: &str) -> Option<Range<usize>> {
        let i = self.fields.iter().position(|field| field.key == key)?;
        let field = &self.fields[i];
        if let Some(next) = self.fields.get(i + 1) {
            Some(field.start..next.start)
        } else if i > 0 {
            Some(self.fields[i - 1].value.end..field.value.end)
        } else {
            Some(field.start..field.value.end)
        }
    }
}

fn skip(bytes: &[u8], i: &mut usize) {
    while bytes.get(*i).is_some_and(|c| c.is_ascii_whitespace()) {
        *i += 1;
    }
}

fn string_end(bytes: &[u8], start: usize, end: usize) -> Result<usize, Error> {
    if bytes.get(start) != Some(&b'"') {
        return Err(Error::Invalid);
    }
    let mut i = start + 1;
    while i < end {
        match bytes[i] {
            b'\\' => i += 2,
            b'"' => return Ok(i + 1),
            _ => i += 1,
        }
    }
    Err(Error::Invalid)
}

fn value_range(bytes: &[u8], i: &mut usize, end: usize) -> Result<Range<usize>, Error> {
    let start = *i;
    let mut depth = 0i32;
    while *i < end {
        match bytes[*i] {
            b'"' => {
                *i = string_end(bytes, *i, end)?;
                continue;
            }
            b',' | b'}' if depth == 0 => break,
            b'[' | b'{' => depth += 1,
            b']' | b'}' => depth -= 1,
            _ => {}
        }
        *i += 1;
    }
    let mut value_end = *i;
    while value_end > start && bytes[value_end - 1].is_ascii_whitespace() {
        value_end -= 1;
    }
    Ok(start..value_end)
}

fn safe_path(path: &Path) -> Result<(), Error> {
    let parent = path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .ok_or(Error::UnsafeFile)?;
    if !path.is_absolute()
        || path.file_name().is_none()
        || path
            .components()
            .any(|part| matches!(part, std::path::Component::ParentDir))
    {
        return Err(Error::UnsafeFile);
    }
    for dir in parent.ancestors().filter(|p| p.has_root()) {
        let meta = fs::symlink_metadata(dir).map_err(|_| Error::UnsafeFile)?;
        if !meta.is_dir() || reparse(&meta) {
            return Err(Error::UnsafeFile);
        }
    }
    Ok(())
}

fn reparse(meta: &fs::Metadata) -> bool {
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        meta.file_attributes() & 0x400 != 0 // FILE_ATTRIBUTE_REPARSE_POINT
    }
    #[cfg(not(windows))]
    {
        meta.file_type().is_symlink()
    }
}

fn open_read(path: &Path) -> io::Result<File> {
    let mut options = OpenOptions::new();
    options.read(true);
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        options.custom_flags(0x0020_0000); // FILE_FLAG_OPEN_REPARSE_POINT
    }
    options.open(path)
}

fn snapshot(path: &Path) -> Result<Option<Vec<u8>>, Error> {
    let meta = match fs::symlink_metadata(path) {
        Ok(meta) => meta,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(_) => return Err(Error::UnsafeFile),
    };
    if !meta.is_file() || reparse(&meta) || meta.len() > MAX_BYTES as u64 {
        return Err(Error::UnsafeFile);
    }
    let file = open_read(path).map_err(|_| Error::UnsafeFile)?;
    let meta = file.metadata().map_err(|_| Error::UnsafeFile)?;
    if !meta.is_file() || reparse(&meta) {
        return Err(Error::UnsafeFile);
    }
    let mut bytes = Vec::new();
    file.take((MAX_BYTES + 1) as u64)
        .read_to_end(&mut bytes)
        .map_err(|_| Error::UnsafeFile)?;
    if bytes.len() > MAX_BYTES {
        return Err(Error::UnsafeFile);
    }
    Ok(Some(bytes))
}

fn replace(path: &Path, expected: Option<&[u8]>, content: &[u8]) -> Result<(), Error> {
    if content.len() > MAX_BYTES {
        return Err(Error::Write);
    }
    safe_path(path)?;
    let temporary = path.with_file_name(format!(".ai-meter-{}.tmp", uuid::Uuid::new_v4()));
    let result = (|| {
        let mut options = OpenOptions::new();
        options.create_new(true).write(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        let mut file = options.open(&temporary).map_err(|_| Error::Write)?;
        file.write_all(content)
            .and_then(|_| file.sync_all())
            .map_err(|_| Error::Write)?;
        drop(file);
        safe_path(path)?;
        if snapshot(path)?.as_deref() != expected {
            return Err(Error::Changed);
        }
        commit(&temporary, path, expected.is_some())
    })();
    if temporary.exists() {
        let _ = fs::remove_file(temporary);
    }
    result
}

#[cfg(windows)]
fn commit(from: &Path, to: &Path, replace: bool) -> Result<(), Error> {
    use std::{os::windows::ffi::OsStrExt, ptr};
    #[link(name = "kernel32")]
    extern "system" {
        fn ReplaceFileW(
            replaced: *const u16,
            replacement: *const u16,
            backup: *const u16,
            flags: u32,
            exclude: *const std::ffi::c_void,
            reserved: *const std::ffi::c_void,
        ) -> i32;
        fn MoveFileExW(existing: *const u16, new: *const u16, flags: u32) -> i32;
    }
    let from: Vec<_> = from.as_os_str().encode_wide().chain(Some(0)).collect();
    let to: Vec<_> = to.as_os_str().encode_wide().chain(Some(0)).collect();
    // NUL-terminated paths stay live through the synchronous call. ReplaceFile preserves the
    // original destination ACL; MoveFileEx without REPLACE_EXISTING never overwrites a new file.
    let result = unsafe {
        if replace {
            ReplaceFileW(
                to.as_ptr(),
                from.as_ptr(),
                ptr::null(),
                0,
                ptr::null(),
                ptr::null(),
            )
        } else {
            MoveFileExW(from.as_ptr(), to.as_ptr(), 8) // MOVEFILE_WRITE_THROUGH
        }
    };
    if result != 0 {
        Ok(())
    } else {
        Err(Error::Changed)
    }
}

#[cfg(not(windows))]
fn commit(from: &Path, to: &Path, replace: bool) -> Result<(), Error> {
    if replace {
        fs::rename(from, to)
    } else {
        fs::hard_link(from, to)
    }
    .map_err(|_| Error::Changed)
}

fn remove(path: &Path, expected: Option<&[u8]>) -> Result<(), Error> {
    safe_path(path)?;
    if snapshot(path)?.as_deref() != expected {
        return Err(Error::Changed);
    }
    if expected.is_some() {
        fs::remove_file(path).map_err(|_| Error::Write)?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    const TOKEN: &str = "synthetic_app_token_0123456789_abcdef";

    struct Directory(PathBuf);
    impl Directory {
        fn temporary() -> Self {
            let path =
                std::env::temp_dir().join(format!("ai-meter-setup-{}", uuid::Uuid::new_v4()));
            fs::create_dir(&path).unwrap();
            Self(fs::canonicalize(path).unwrap())
        }
    }
    impl Drop for Directory {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn codex_connect_and_disconnect_preserve_original_and_refuse_conflicts() {
        let directory = Directory::temporary();
        let path = directory.0.join("config.toml");
        let original =
            "# retain this comment\r\nmodel = 'synthetic'\r\n[features]\r\ncustom = true\r\n";
        fs::write(&path, original).unwrap();
        connect(Provider::Codex, &path, TOKEN).unwrap();
        let connected = fs::read_to_string(&path).unwrap();
        assert!(connected.starts_with(original));
        assert!(connected.contains("http://127.0.0.1:4319/v1/logs"));
        assert!(connected.contains("log_user_prompt = false"));
        assert!(connected.contains("log_agent_responses = false"));
        assert_eq!(connect(Provider::Codex, &path, TOKEN), Ok(()));
        assert_eq!(fs::read_to_string(&path).unwrap(), connected);
        assert_eq!(
            disconnect(Provider::Codex, &path, "other_app_token_0123456789_abcdef"),
            Err(Error::Conflict)
        );
        disconnect(Provider::Codex, &path, TOKEN).unwrap();
        assert_eq!(fs::read_to_string(&path).unwrap(), original);
        for conflict in [
            "[profiles.synthetic.'otel']\nexporter = 'none'\n",
            "\"o\\u0074el\".exporter = 'none'\n",
            "synthetic = { otel = { exporter = 'none' } }\n",
        ] {
            fs::write(&path, conflict).unwrap();
            assert_eq!(connect(Provider::Codex, &path, TOKEN), Err(Error::Conflict));
            assert_eq!(fs::read_to_string(&path).unwrap(), conflict);
        }
    }

    #[test]
    fn claude_disconnect_removes_only_app_owned_unchanged_fields() {
        let directory = Directory::temporary();
        let path = directory.0.join("settings.json");
        let original = r#"{ "unrelated": {"nested": ["data", {"escaped": "\"quote\""}]},
            "env": { "OTEL_METRIC_EXPORT_INTERVAL":"60000", "KEEP":"yes" } }"#;
        fs::write(&path, original).unwrap();
        assert_eq!(
            update_with(
                Provider::Claude,
                &path,
                TOKEN,
                true,
                |key| (key == "OTEL_EXPORTER_OTLP_METRICS_HEADERS").then(|| "existing".into()),
                || Ok(())
            ),
            Err(Error::Conflict)
        );
        assert_eq!(fs::read_to_string(&path).unwrap(), original);
        update_with(Provider::Claude, &path, TOKEN, true, |_| None, || Ok(())).unwrap();
        let connected = fs::read_to_string(&path).unwrap();
        assert!(
            connected.contains(r#""unrelated": {"nested": ["data", {"escaped": "\"quote\""}]}"#)
        );
        assert!(connected.contains("http://127.0.0.1:4319/v1/metrics"));
        assert!(!connected.contains("OTEL_LOGS_EXPORTER"));
        let edited = connected.replace(
            r#""CLAUDE_CODE_ENABLE_TELEMETRY": "1""#,
            r#""CLAUDE_CODE_ENABLE_TELEMETRY": "user-edited""#,
        );
        fs::write(&path, edited).unwrap();
        disconnect(Provider::Claude, &path, TOKEN).unwrap();
        let value: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
        assert_eq!(value["env"]["CLAUDE_CODE_ENABLE_TELEMETRY"], "user-edited");
        assert_eq!(value["env"]["OTEL_METRIC_EXPORT_INTERVAL"], "60000");
        assert_eq!(value["env"]["KEEP"], "yes");
        assert!(value["env"]
            .get("OTEL_EXPORTER_OTLP_METRICS_HEADERS")
            .is_none());
        assert!(!path.with_extension("json.ai-meter-telemetry.json").exists());
    }

    #[test]
    fn claude_managed_policy_blocks_connect_but_preserves_disconnect() {
        let directory = Directory::temporary();
        let config = directory.0.join("settings.json");
        let receipt = config.with_extension("json.ai-meter-telemetry.json");
        let cache = directory.0.join("remote-settings.json");
        let policy_root = directory.0.join("ClaudeCode");
        let dropins = policy_root.join("managed-settings.d");
        fs::write(&config, "{}").unwrap();
        let connect = || {
            update_with(
                Provider::Claude,
                &config,
                TOKEN,
                true,
                |_| None,
                || managed_policy::check_files(&policy_root),
            )
        };

        fs::create_dir_all(&dropins).unwrap();
        let dropin = dropins.join("10-telemetry.json");
        fs::write(&dropin, "{}").unwrap();
        assert_eq!(connect(), Err(Error::ManagedPolicy));
        assert_eq!(fs::read_to_string(&config).unwrap(), "{}");
        assert!(!receipt.exists());
        fs::remove_file(dropin).unwrap();
        let policy = policy_root.join("managed-settings.json");
        fs::write(&policy, "{}").unwrap();
        assert_eq!(connect(), Err(Error::ManagedPolicy));
        fs::remove_file(policy).unwrap();
        fs::remove_dir(&dropins).unwrap();
        fs::write(&dropins, "unexpected file").unwrap();
        assert_eq!(connect(), Err(Error::PolicyUnavailable));
        fs::remove_file(&dropins).unwrap();

        fs::write(&cache, "{}").unwrap();
        assert_eq!(connect(), Err(Error::ManagedPolicy));
        fs::remove_file(&cache).unwrap();
        connect().unwrap();
        fs::write(&cache, "{}").unwrap();
        disconnect(Provider::Claude, &config, TOKEN).unwrap();
        assert_eq!(fs::read_to_string(&cache).unwrap(), "{}");
        assert!(!fs::read_to_string(&config).unwrap().contains("TELEMETRY"));
        assert!(!receipt.exists());
    }

    #[test]
    fn setup_rejects_unreadable_or_concurrently_changed_configuration() {
        let directory = Directory::temporary();
        let path = directory.0.join("settings.json");
        fs::write(&path, r#"{"env":{},"env":{"KEEP":"duplicate"}}"#).unwrap();
        let connect =
            |path: &Path| update_with(Provider::Claude, path, TOKEN, true, |_| None, || Ok(()));
        assert_eq!(connect(&path), Err(Error::Invalid));
        fs::write(
            &path,
            r#"{"env":{"OTEL_EXPORTER_OTLP_ENDPOINT":"https://elsewhere.test"}}"#,
        )
        .unwrap();
        assert_eq!(connect(&path), Err(Error::Conflict));
        assert_eq!(
            replace(&path, Some(b"{}"), b"replacement"),
            Err(Error::Changed)
        );
        assert!(fs::read_to_string(&path)
            .unwrap()
            .contains("elsewhere.test"));
        #[cfg(unix)]
        {
            let symlink = directory.0.join("symlink.json");
            std::os::unix::fs::symlink(&path, &symlink).unwrap();
            assert_eq!(connect(&symlink), Err(Error::UnsafeFile));
        }
    }
}
