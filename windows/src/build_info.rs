//! Compile-time build identity, independent of the release version and local account data.
use serde_json::{json, Value};

pub fn metadata() -> Value {
    let commit = env!("AI_METER_SOURCE_COMMIT");
    let dirty = match env!("AI_METER_SOURCE_DIRTY") {
        "true" => Some(true), "false" => Some(false), _ => None,
    };
    let timestamp = env!("AI_METER_BUILT_AT").parse::<f64>().ok().filter(|t| *t > 0.0);
    json!({
        "source_commit": (commit != "unknown").then_some(commit),
        "source_dirty": dirty,
        "built_at": timestamp.map(crate::util::iso),
        "profile": env!("AI_METER_BUILD_PROFILE"),
    })
}

pub fn summary() -> String {
    let value = metadata();
    let commit = value["source_commit"].as_str().map(|s| &s[..s.len().min(8)]).unwrap_or("unknown source");
    let dirty = if value["source_dirty"] == true { " · modified source" } else { "" };
    format!("{}{} · {}", commit, dirty, env!("AI_METER_BUILD_PROFILE"))
}
