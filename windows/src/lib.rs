//! AI Meter for Windows: provider readers, activity scanner, snapshot contract and sync.
//! Nothing in this library touches the UI; `main.rs` wires it to Tauri.

pub mod activity;
pub mod antigravity;
pub mod burn;
pub mod build_info;
pub mod calibration;
pub mod claude;
mod claude_cooldown;
pub mod cli;
pub mod codex;
pub mod cursor;
pub mod desktop_usage;
pub mod dock;
pub mod engine;
pub mod http;
pub mod model;
pub mod official_updates;
pub mod promo;
pub mod quota_accounts;
pub mod quota_archive;
mod quota_estimate;
mod quota_recovery;
pub mod routing;
pub mod runway;
pub mod scanner;
pub mod settings;
pub mod snapshot;
pub mod sync;
pub mod typed_peer;
pub mod universal_reset;
pub mod usage_tracking;
pub mod util;
pub mod view;
pub mod visual_check;
pub mod win;

pub const APP_VERSION: &str = env!("CARGO_PKG_VERSION");
