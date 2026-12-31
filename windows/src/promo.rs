//! Reset announcements for Claude and Codex from claude-resets.com (curated posts by @ClaudeDevs,
//! Claude Code team members and @thsottiaux). Recent resets are informational news; a public
//! announcement cannot establish this account's eligibility or remaining reset count.

use crate::http;
use crate::model::{PromoKind, Promotion, Provider, ReadError};
use crate::universal_reset::UniversalReset;
use crate::util::parse_timestamp;
use serde_json::Value;

pub const ENDPOINT: &str = "https://claude-resets.com/api/resets";

#[derive(Clone, Debug, PartialEq)]
pub struct FeedResponse {
    pub promotions: Vec<Promotion>,
    pub universal_resets: Vec<UniversalReset>,
}

pub fn fetch() -> Result<Vec<Promotion>, ReadError> {
    fetch_feed(crate::util::now_secs()).map(|r| r.promotions)
}

pub fn fetch_feed(now: f64) -> Result<FeedResponse, ReadError> {
    let response = http::get(ENDPOINT, &[("Accept", "application/json")], 1 << 20).map_err(|_| ReadError::network("claude-resets.com"))?;
    if response.status != 200 {
        return Err(ReadError::failed("claude-resets.com"));
    }
    parse_feed(&response.body, now)
}

pub fn parse_feed(data: &[u8], now: f64) -> Result<FeedResponse, ReadError> {
    let promotions = parse(data, now)?;
    let universal_resets = UniversalReset::parse(data, now);
    Ok(FeedResponse { promotions, universal_resets })
}

pub fn parse(data: &[u8], now: f64) -> Result<Vec<Promotion>, ReadError> {
    let root: Value = serde_json::from_slice(data).map_err(|_| ReadError::invalid("claude-resets.com"))?;
    let providers = root.get("providers").filter(|p| p.is_object()).ok_or_else(|| ReadError::invalid("claude-resets.com"))?;
    let mut items = Vec::new();
    for (key, provider) in [("claude", Provider::Claude), ("codex", Provider::Codex)] {
        let feed = providers.get(key);
        let account = feed.and_then(|f| f.get("account")).and_then(Value::as_str);
        for event in feed.and_then(|f| f.get("events")).and_then(Value::as_array).into_iter().flatten() {
            let (Some(id), Some(time)) = (event.get("id").and_then(Value::as_str), event.get("date").and_then(parse_timestamp)) else { continue };
            let age = now - time;
            let banked = event.get("resetType").and_then(Value::as_str) == Some("banked");
            let horizon = if banked { 30.0 } else { 14.0 } * 86_400.0;
            if age < 0.0 || age > horizon {
                continue;
            }
            let scope = event.get("scope").and_then(Value::as_str).filter(|s| *s != "all");
            let handle = event.get("account").and_then(Value::as_str).or(account);
            let mut note = strip_links(event.get("note").and_then(Value::as_str).unwrap_or(""));
            if note.chars().count() > 140 {
                note = note.chars().take(137).collect::<String>() + "…";
            }
            let mut title = if banked { "Banked reset" } else { "Limits reset" }.to_string();
            if let Some(scope) = scope {
                title += &format!(" · {scope}");
            }
            let value = if note.is_empty() { handle.map(|h| format!("Posted by @{h}")).unwrap_or_else(|| "Announced".into()) } else { note };
            items.push(Promotion {
                id: format!("{key}/feed/{id}"),
                provider,
                kind: if banked { PromoKind::Reset } else { PromoKind::Announcement },
                title,
                value,
                expires: None,
                date: Some(time),
                url: event.get("url").and_then(Value::as_str).filter(|u| u.starts_with("https://")).map(str::to_string),
                actionable: false,
            });
        }
    }
    items.sort_by(|a, b| b.date.partial_cmp(&a.date).unwrap_or(std::cmp::Ordering::Equal));
    Ok(items)
}

fn strip_links(text: &str) -> String {
    text.split_whitespace().filter(|w| !(w.starts_with("http://") || w.starts_with("https://"))).collect::<Vec<_>>().join(" ")
}

#[cfg(test)]
mod tests {
    use super::*;

    /// RUSTSEC-2026-0650: each level restarted serde_json's depth limit, so about 70 KB from the
    /// feed overflowed the stack and ended the app. Tauri turns on the `raw_value` feature it needs.
    #[test]
    fn a_deeply_nested_feed_is_rejected_without_crashing() {
        let mut nested = String::from("0");
        for _ in 0..14 {
            nested = format!("{}{{\"$serde_json::private::RawValue\":{}}}{}", "[".repeat(120), serde_json::to_string(&nested).unwrap(), "]".repeat(120));
        }
        for document in [format!("{{\"providers\":{nested}}}"), "[".repeat(100_000)] {
            assert!(parse_feed(document.as_bytes(), 0.0).is_err());
            assert!(UniversalReset::parse(document.as_bytes(), 0.0).is_empty());
        }
    }

    #[test]
    fn feed_items_newest_first_and_banked_informational() {
        let now = crate::util::parse_timestamp_str("2026-09-26T20:00:00Z").unwrap();
        let items = parse(include_bytes!("../fixtures/resets-feed.json"), now).unwrap();
        assert_eq!(items.iter().map(|i| i.id.as_str()).collect::<Vec<_>>(), ["codex/feed/3", "claude/feed/1"]);
        assert_eq!(items[1].kind, PromoKind::Reset);
        assert!(!items[1].actionable, "public reset news cannot establish account eligibility");
        assert_eq!(items[1].title, "Banked reset · Pro, Max + Team");
        assert_eq!(items[1].value, "Banked reset until October 22.");
        assert_eq!(items[0].kind, PromoKind::Announcement);
        assert!(!items[0].actionable);
        assert!(parse(b"{}", now).is_err());

        let feed_res = parse_feed(include_bytes!("../fixtures/resets-feed.json"), now).unwrap();
        assert_eq!(feed_res.promotions.len(), 2);
        assert_eq!(feed_res.universal_resets.len(), 1);
        assert_eq!(feed_res.universal_resets[0].id, "3");
        assert_eq!(feed_res.universal_resets[0].provider, Provider::Codex);
        assert_eq!(feed_res.universal_resets[0].note, "Resets all propagated.");
    }
}
