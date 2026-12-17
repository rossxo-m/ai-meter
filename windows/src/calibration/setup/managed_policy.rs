//! Claude Code lets managed settings pin an OTLP destination above user settings.
//! Discover local policy without opening its contents or contacting the provider.

use super::Error;
use std::{fs, io, path::Path};

pub(super) fn check_cached(config: &Path) -> Result<(), Error> {
    reject_existing(&config.with_file_name("remote-settings.json"))
}

#[cfg(windows)]
pub(super) fn check_system() -> Result<(), Error> {
    // Check the documented location and Program Files roots from both process architectures.
    let mut roots =
        std::collections::BTreeSet::from([std::path::PathBuf::from(r"C:\Program Files")]);
    roots.extend(
        ["ProgramFiles", "ProgramW6432"]
            .into_iter()
            .filter_map(std::env::var_os)
            .filter(|root| !root.is_empty())
            .map(std::path::PathBuf::from),
    );
    for root in roots {
        let Some(std::path::Component::Prefix(prefix)) = root.components().next() else {
            return Err(Error::PolicyUnavailable);
        };
        if !root.is_absolute()
            || !matches!(
                prefix.kind(),
                std::path::Prefix::Disk(_) | std::path::Prefix::VerbatimDisk(_)
            )
        {
            return Err(Error::PolicyUnavailable);
        }
        check_files(&root.join("ClaudeCode"))?;
    }
    check_registry()
}

#[cfg(not(windows))]
pub(super) fn check_system() -> Result<(), Error> {
    Ok(())
}

#[cfg(any(windows, test))]
pub(super) fn check_files(directory: &Path) -> Result<(), Error> {
    if !policy_directory(directory)? {
        return Ok(());
    }
    reject_existing(&directory.join("managed-settings.json"))?;
    let dropins = directory.join("managed-settings.d");
    if !policy_directory(&dropins)? {
        return Ok(());
    }
    let entries = fs::read_dir(dropins).map_err(|_| Error::PolicyUnavailable)?;
    for (index, entry) in entries.enumerate() {
        if index >= 256 {
            return Err(Error::PolicyUnavailable);
        }
        let entry = entry.map_err(|_| Error::PolicyUnavailable)?;
        if entry
            .path()
            .extension()
            .is_some_and(|ext| ext.eq_ignore_ascii_case("json"))
        {
            return Err(Error::ManagedPolicy);
        }
    }
    Ok(())
}

#[cfg(any(windows, test))]
fn policy_directory(path: &Path) -> Result<bool, Error> {
    match metadata(path)? {
        Some(meta) if meta.is_dir() && !super::reparse(&meta) => Ok(true),
        Some(_) => Err(Error::PolicyUnavailable),
        None => Ok(false),
    }
}

fn reject_existing(path: &Path) -> Result<(), Error> {
    if metadata(path)?.is_some() {
        Err(Error::ManagedPolicy)
    } else {
        Ok(())
    }
}

fn metadata(path: &Path) -> Result<Option<fs::Metadata>, Error> {
    match fs::symlink_metadata(path) {
        Ok(meta) => Ok(Some(meta)),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(_) => Err(Error::PolicyUnavailable),
    }
}

#[cfg(windows)]
fn check_registry() -> Result<(), Error> {
    use std::{ffi::c_void, ptr};

    #[link(name = "advapi32")]
    extern "system" {
        fn RegGetValueW(
            key: isize,
            subkey: *const u16,
            value: *const u16,
            flags: u32,
            kind: *mut u32,
            data: *mut c_void,
            size: *mut u32,
        ) -> i32;
    }

    const HKEY_CURRENT_USER: isize = 0x8000_0001u32 as i32 as isize;
    const HKEY_LOCAL_MACHINE: isize = 0x8000_0002u32 as i32 as isize;
    const RRF_RT_ANY: u32 = 0x0000_ffff;
    const RRF_NOEXPAND: u32 = 0x1000_0000;
    const WOW64_VIEWS: [u32; 2] = [0x0001_0000, 0x0002_0000];
    let key: Vec<u16> = r"SOFTWARE\Policies\ClaudeCode"
        .encode_utf16()
        .chain(Some(0))
        .collect();
    let value: Vec<u16> = "Settings".encode_utf16().chain(Some(0)).collect();
    for hive in [HKEY_LOCAL_MACHINE, HKEY_CURRENT_USER] {
        for view in WOW64_VIEWS {
            let mut size = 0;
            // A null data buffer queries presence and length without reading policy content.
            let result = unsafe {
                RegGetValueW(
                    hive,
                    key.as_ptr(),
                    value.as_ptr(),
                    RRF_RT_ANY | RRF_NOEXPAND | view,
                    ptr::null_mut(),
                    ptr::null_mut(),
                    &mut size,
                )
            };
            match result {
                0 => return Err(Error::ManagedPolicy),
                2 | 3 => {} // ERROR_FILE_NOT_FOUND or ERROR_PATH_NOT_FOUND
                _ => return Err(Error::PolicyUnavailable),
            }
        }
    }
    Ok(())
}
