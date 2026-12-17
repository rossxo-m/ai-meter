use std::{env, path::PathBuf, process::Command, time::{SystemTime, UNIX_EPOCH}};

fn git(root: &PathBuf, args: &[&str]) -> Option<String> {
    let output = Command::new("git").args(args).current_dir(root).output().ok()?;
    output.status.success().then(|| String::from_utf8_lossy(&output.stdout).trim().to_owned())
}

fn main() {
    let root = PathBuf::from(env::var_os("CARGO_MANIFEST_DIR").unwrap()).join("..");
    let commit = git(&root, &["rev-parse", "--verify", "HEAD"])
        .filter(|s| s.len() == 40 && s.bytes().all(|b| b.is_ascii_hexdigit()));
    let dirty = commit.as_ref().and_then(|_| git(&root, &["status", "--porcelain", "--untracked-files=no"]))
        .map(|s| if s.is_empty() { "false" } else { "true" }).unwrap_or("unknown");
    println!("cargo:rustc-env=AI_METER_SOURCE_COMMIT={}", commit.as_deref().unwrap_or("unknown"));
    println!("cargo:rustc-env=AI_METER_SOURCE_DIRTY={dirty}");
    println!("cargo:rustc-env=AI_METER_BUILD_PROFILE={}", env::var("PROFILE").unwrap_or_else(|_| "unknown".into()));
    println!("cargo:rustc-env=AI_METER_BUILT_AT={}", SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_secs());
    // Git's HEAD/ref live outside the worktree; make a new commit invalidate an incremental build.
    for path in ["HEAD", "refs", "packed-refs", "index"] {
        if let Some(file) = git(&root, &["rev-parse", "--git-path", path]) {
            println!("cargo:rerun-if-changed={}", root.join(file).display());
        }
    }
    for path in ["src", "ui", "resources", "build.rs", "Cargo.toml", "Cargo.lock", "tauri.conf.json", "../VERSION"] {
        println!("cargo:rerun-if-changed={path}");
    }
    tauri_build::build();
    if env::var("TARGET").is_ok_and(|target| target.ends_with("-windows-msvc")) {
        // Tauri links its Common Controls v6 manifest into binaries only. The WebView2
        // example needs the same resource to resolve TaskDialogIndirect at startup.
        let resource = PathBuf::from(env::var_os("OUT_DIR").expect("Cargo must set OUT_DIR"))
            .join("resource.lib");
        assert!(resource.is_file(), "Tauri did not generate the Windows example resource: {}", resource.display());
        println!("cargo:rustc-link-arg-examples={}", resource.display());
    }
}
