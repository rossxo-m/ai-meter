//! Product news from provider-owned feeds (Sources/OfficialUpdates.swift on macOS). Metadata only:
//! titles, dates, links and short summaries from the official Atom/RSS feeds. Each feed is read at
//! most every 6 hours, or 30 minutes after a failure. Reset announcements remain a separate source.

use crate::http;
use crate::model::Provider;
use crate::util::{app_data_dir, atomic_write};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};
use std::path::PathBuf;

pub const MAX_BYTES: usize = 512 * 1_024;
/// Items older than this are dropped from the feed and the cache.
const HORIZON: f64 = 180.0 * 86_400.0;
const TTL: f64 = 6.0 * 3_600.0;
const RETRY: f64 = 30.0 * 60.0;
const KEEP: usize = 80;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum UpdateSource {
    ClaudeCode,
    Codex,
    Cursor,
    Antigravity,
}

impl UpdateSource {
    pub const ALL: [UpdateSource; 4] = [UpdateSource::ClaudeCode, UpdateSource::Codex, UpdateSource::Cursor, UpdateSource::Antigravity];

    pub fn id(self) -> &'static str {
        match self {
            UpdateSource::ClaudeCode => "claudeCode",
            UpdateSource::Codex => "codex",
            UpdateSource::Cursor => "cursor",
            UpdateSource::Antigravity => "antigravity",
        }
    }

    pub fn provider(self) -> Provider {
        match self {
            UpdateSource::ClaudeCode => Provider::Claude,
            UpdateSource::Codex => Provider::Codex,
            UpdateSource::Cursor => Provider::Cursor,
            UpdateSource::Antigravity => Provider::Antigravity,
        }
    }

    pub fn title(self) -> &'static str {
        match self {
            UpdateSource::ClaudeCode => "Claude Code",
            UpdateSource::Codex => "Codex",
            UpdateSource::Cursor => "Cursor",
            UpdateSource::Antigravity => "Antigravity",
        }
    }

    pub fn attribution(self) -> &'static str {
        match self {
            UpdateSource::ClaudeCode => "Anthropic releases",
            UpdateSource::Codex => "OpenAI Codex releases",
            UpdateSource::Cursor => "Cursor changelog",
            UpdateSource::Antigravity => "Google Antigravity blog",
        }
    }

    pub fn feed_url(self) -> &'static str {
        match self {
            UpdateSource::ClaudeCode => "https://raw.githubusercontent.com/anthropics/claude-code/main/feed.xml",
            UpdateSource::Codex => "https://github.com/openai/codex/releases.atom",
            UpdateSource::Cursor => "https://cursor.com/changelog/rss.xml",
            UpdateSource::Antigravity => "https://antigravity.google/blog/rss.xml",
        }
    }

    pub fn history_url(self) -> &'static str {
        match self {
            UpdateSource::ClaudeCode => "https://github.com/anthropics/claude-code/releases",
            UpdateSource::Codex => "https://github.com/openai/codex/releases",
            UpdateSource::Cursor => "https://cursor.com/changelog",
            UpdateSource::Antigravity => "https://www.antigravity.google/changelog",
        }
    }

    /// GitHub release feeds are Atom; the vendor changelogs are RSS.
    fn is_atom(self) -> bool {
        matches!(self, UpdateSource::ClaudeCode | UpdateSource::Codex)
    }

    /// Only the provider's own post pages: https, no credentials or port, the expected host and path.
    pub fn accepts(self, url: &str) -> bool {
        let Some(rest) = url.strip_prefix("https://") else { return false };
        let (authority, path) = rest.split_at(rest.find('/').unwrap_or(rest.len()));
        if authority.contains(['@', ':']) || url.contains(char::is_whitespace) {
            return false;
        }
        let host = authority.to_ascii_lowercase();
        let (want_host, prefix) = match self {
            UpdateSource::ClaudeCode => ("github.com", "/anthropics/claude-code/releases/"),
            UpdateSource::Codex => ("github.com", "/openai/codex/releases/"),
            UpdateSource::Cursor => ("cursor.com", "/changelog/"),
            UpdateSource::Antigravity => ("antigravity.google", "/blog/"),
        };
        host == want_host && path.starts_with(prefix)
    }
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct ProductUpdate {
    pub id: String,
    pub source: UpdateSource,
    pub title: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub summary: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
    pub date: f64,
    pub url: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub category: Option<String>,
}

impl ProductUpdate {
    pub fn is_feature(&self) -> bool {
        if self.category.as_deref().is_some_and(|c| c.eq_ignore_ascii_case("model")) {
            return true;
        }
        let lead = self.summary.as_deref().unwrap_or(&self.title).trim_start_matches(['•', '-', '–', '—', ' ', '\t', '\n']).to_lowercase();
        ["added", "introducing", "introduced", "launched", "new "].iter().any(|p| lead.starts_with(p))
    }

    pub fn is_model(&self) -> bool {
        self.category.as_deref().is_some_and(|c| c.eq_ignore_ascii_case("model"))
    }
}

/// Parses one official feed. Refuses oversized, non-UTF-8, DTD-bearing or wrong-format documents.
pub fn parse(data: &[u8], source: UpdateSource, now: f64) -> Option<Vec<ProductUpdate>> {
    if data.len() > MAX_BYTES {
        return None;
    }
    let xml = std::str::from_utf8(data).ok()?;
    let lower = xml.to_ascii_lowercase();
    if lower.contains("<!doctype") || lower.contains("<!entity") {
        return None;
    }
    if root_name(xml)? != if source.is_atom() { "feed" } else { "rss" } {
        return None;
    }
    let tag = if source.is_atom() { "entry" } else { "item" };
    let mut seen = BTreeSet::new();
    let mut items = Vec::new();
    for body in elements(xml, tag) {
        let field = |name: &str| element_text(body, name);
        let Some(url) = link(body).or_else(|| field("id")).or_else(|| field("guid")) else { continue };
        if !source.accepts(&url) {
            continue;
        }
        let Some(date) = field(if source.is_atom() { "updated" } else { "pubDate" }).and_then(|d| parse_date(&d, source.is_atom())) else { continue };
        if date > now + 300.0 || now - date > HORIZON {
            continue;
        }
        let Some(title) = clean(field("title").as_deref(), 120) else { continue };
        let id = format!("{}:{}", source.id(), field("id").or_else(|| field("guid")).unwrap_or_else(|| url.clone()));
        if !seen.insert(id.clone()) {
            continue;
        }
        let description = clean(field("description").as_deref(), 220);
        let content = clean(field("content:encoded").or_else(|| field("content")).as_deref(), 900);
        let summary = description.or_else(|| content.as_ref().map(|c| c.chars().take(220).collect()));
        let detail = content.filter(|c| Some(c) != summary.as_ref());
        items.push(ProductUpdate { id, source, title, summary, detail, date, url, category: clean(field("category").as_deref(), 36) });
    }
    sort(&mut items);
    Some(items)
}

fn sort(items: &mut [ProductUpdate]) {
    items.sort_by(|a, b| b.date.partial_cmp(&a.date).unwrap_or(std::cmp::Ordering::Equal).then_with(|| a.id.cmp(&b.id)));
}

/// The document element's name, past the declaration, comments and processing instructions.
fn root_name(xml: &str) -> Option<&str> {
    let mut rest = xml.trim_start_matches('\u{feff}');
    loop {
        rest = rest.trim_start();
        if let Some(after) = rest.strip_prefix("<?") {
            rest = &after[after.find("?>")? + 2..];
        } else if let Some(after) = rest.strip_prefix("<!--") {
            rest = &after[after.find("-->")? + 3..];
        } else {
            let after = rest.strip_prefix('<')?;
            let end = after.find(|c: char| c.is_whitespace() || c == '>' || c == '/')?;
            return Some(&after[..end]);
        }
    }
}

/// Where a start tag `<name` begins in `xml` at or after `from`, with the tag's attributes and body
/// range: (tag start, attributes, body start, body end, end of element). Self-closing tags have an
/// empty body.
fn find_element<'a>(xml: &'a str, name: &str, from: usize) -> Option<(usize, &'a str, usize, usize, usize)> {
    let open = format!("<{name}");
    let close = format!("</{name}>");
    let mut at = from;
    loop {
        let start = at + xml[at..].find(&open)?;
        let after = start + open.len();
        let next = xml[after..].chars().next()?;
        if !(next.is_whitespace() || next == '>' || next == '/') {
            at = after;
            continue;
        }
        let tag_end = after + xml[after..].find('>')?;
        let attrs = &xml[after..tag_end];
        if let Some(attrs) = attrs.strip_suffix('/') {
            return Some((start, attrs, tag_end + 1, tag_end + 1, tag_end + 1));
        }
        let body_start = tag_end + 1;
        let body_end = body_start + skip_cdata_find(&xml[body_start..], &close)?;
        return Some((start, attrs, body_start, body_end, body_end + close.len()));
    }
}

/// The first `needle` outside CDATA sections, so a quoted `</item>` in a post body cannot end it.
fn skip_cdata_find(text: &str, needle: &str) -> Option<usize> {
    let mut at = 0;
    loop {
        let hit = text[at..].find(needle).map(|i| at + i);
        let cdata = text[at..].find("<![CDATA[").map(|i| at + i);
        match (hit, cdata) {
            (Some(h), Some(c)) if c < h => at = c + 9 + text[c + 9..].find("]]>")? + 3,
            (hit, _) => return hit,
        }
    }
}

fn elements<'a>(xml: &'a str, name: &str) -> Vec<&'a str> {
    let mut out = Vec::new();
    let mut at = 0;
    while let Some((_, _, body_start, body_end, end)) = find_element(xml, name, at) {
        out.push(&xml[body_start..body_end]);
        at = end;
    }
    out
}

fn element_text(xml: &str, name: &str) -> Option<String> {
    let (_, _, start, end, _) = find_element(xml, name, 0)?;
    let text = unescape(&xml[start..end]);
    let text = text.trim();
    (!text.is_empty()).then(|| text.to_string())
}

/// Atom's alternate `<link href>` (or the first with an href), else RSS's `<link>` text.
fn link(xml: &str) -> Option<String> {
    let mut at = 0;
    let mut first = None;
    while let Some((_, attrs, start, end, next)) = find_element(xml, "link", at) {
        if let Some(href) = attribute(attrs, "href") {
            let rel = attribute(attrs, "rel");
            if rel.is_none() || rel.as_deref() == Some("alternate") {
                return Some(href);
            }
            first.get_or_insert(href);
        } else if first.is_none() {
            let text = unescape(&xml[start..end]).trim().to_string();
            if !text.is_empty() {
                first = Some(text);
            }
        }
        at = next;
    }
    first
}

fn attribute(attrs: &str, name: &str) -> Option<String> {
    let mut rest = attrs;
    while let Some(i) = rest.find(name) {
        let before_ok = i == 0 || rest[..i].ends_with(char::is_whitespace);
        let after = rest[i + name.len()..].trim_start();
        if before_ok {
            if let Some(value) = after.strip_prefix('=') {
                let value = value.trim_start();
                let quote = value.chars().next().filter(|q| *q == '"' || *q == '\'')?;
                let inner = &value[1..];
                return Some(unescape(&inner[..inner.find(quote)?]));
            }
        }
        rest = &rest[i + name.len()..];
    }
    None
}

/// XML text: CDATA sections verbatim, everything else with XML entities decoded.
fn unescape(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    let mut rest = raw;
    while let Some(i) = rest.find("<![CDATA[") {
        out += &decode_entities(&rest[..i], false);
        let inner = &rest[i + 9..];
        let end = inner.find("]]>").unwrap_or(inner.len());
        out += &inner[..end];
        rest = &inner[(end + 3).min(inner.len())..];
    }
    out + &decode_entities(rest, false)
}

fn decode_entities(text: &str, html: bool) -> String {
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(i) = rest.find('&') {
        out += &rest[..i];
        rest = &rest[i..];
        let Some(end) = rest.bytes().take(12).position(|b| b == b';') else {
            out.push('&');
            rest = &rest[1..];
            continue;
        };
        let entity = &rest[1..end];
        let decoded = match entity {
            "lt" => Some('<'),
            "gt" => Some('>'),
            "amp" => Some('&'),
            "quot" => Some('"'),
            "apos" => Some('\''),
            "nbsp" if html => Some(' '),
            _ => entity
                .strip_prefix("#x")
                .or_else(|| entity.strip_prefix("#X"))
                .and_then(|hex| u32::from_str_radix(hex, 16).ok())
                .or_else(|| entity.strip_prefix('#').and_then(|n| n.parse().ok()))
                .and_then(char::from_u32),
        };
        match decoded {
            Some(c) => {
                out.push(c);
                rest = &rest[end + 1..];
            }
            None => {
                out.push('&');
                rest = &rest[1..];
            }
        }
    }
    out + rest
}

/// Display text: markup removed, HTML entities decoded, whitespace collapsed, at most `limit` characters.
fn clean(raw: Option<&str>, limit: usize) -> Option<String> {
    let raw = raw?;
    let mut stripped = String::with_capacity(raw.len());
    let mut in_tag = false;
    for c in raw.chars() {
        match c {
            '<' => {
                in_tag = true;
                stripped.push(' ');
            }
            '>' if in_tag => in_tag = false,
            _ if !in_tag => stripped.push(c),
            _ => {}
        }
    }
    let text = decode_entities(&stripped, true).split_whitespace().collect::<Vec<_>>().join(" ");
    if text.is_empty() {
        return None;
    }
    Some(if text.chars().count() > limit { text.chars().take(limit - 1).collect::<String>() + "…" } else { text })
}

fn parse_date(raw: &str, atom: bool) -> Option<f64> {
    let parsed = if atom { chrono::DateTime::parse_from_rfc3339(raw.trim()) } else { chrono::DateTime::parse_from_rfc2822(raw.trim()) };
    parsed.ok().map(|d| d.timestamp_millis() as f64 / 1000.0)
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct FeedState {
    #[serde(default)]
    pub items: Vec<ProductUpdate>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_attempt: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_success: Option<f64>,
    #[serde(default)]
    pub failed: bool,
    /// A fetch is in flight (never saved: an interrupted fetch must not block later ones).
    #[serde(skip)]
    pub loading: bool,
}

impl FeedState {
    pub fn should_fetch(&self, now: f64, force: bool) -> bool {
        if self.loading {
            return false;
        }
        if force {
            return true;
        }
        let delay = if self.failed { RETRY } else { TTL };
        self.last_attempt.map_or(true, |t| now < t || now - t >= delay)
    }

    pub fn accept(&mut self, incoming: Vec<ProductUpdate>, now: f64) {
        let mut by_id: BTreeMap<String, ProductUpdate> = self.items.drain(..).map(|i| (i.id.clone(), i)).collect();
        for item in incoming {
            by_id.insert(item.id.clone(), item);
        }
        self.items = by_id.into_values().filter(|i| now - i.date <= HORIZON).collect();
        sort(&mut self.items);
        self.items.truncate(KEEP);
        self.last_attempt = Some(now);
        self.last_success = Some(now);
        self.failed = false;
        self.loading = false;
    }

    pub fn reject(&mut self, now: f64) {
        self.last_attempt = Some(now);
        self.failed = true;
        self.loading = false;
    }
}

/// Every source's feed state, saved to `official-updates.json`.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Updates {
    pub states: BTreeMap<UpdateSource, FeedState>,
    /// The next run ignores the TTL (the panel's refresh button).
    pub forced: bool,
}

impl Updates {
    pub fn state(&self, source: UpdateSource) -> FeedState {
        self.states.get(&source).cloned().unwrap_or_default()
    }

    pub fn sources(enabled: &[Provider]) -> impl Iterator<Item = UpdateSource> + '_ {
        UpdateSource::ALL.into_iter().filter(|s| enabled.contains(&s.provider()))
    }

    pub fn any_due(&self, enabled: &[Provider], now: f64) -> bool {
        Self::sources(enabled).any(|s| self.states.get(&s).map_or(true, |st| st.should_fetch(now, self.forced)))
    }

    /// Marks the due sources loading and returns them; the caller fetches and then calls `finish`.
    pub fn begin(&mut self, enabled: &[Provider], now: f64) -> Vec<UpdateSource> {
        let force = std::mem::take(&mut self.forced);
        let due: Vec<UpdateSource> = Self::sources(enabled).filter(|s| self.state(*s).should_fetch(now, force)).collect();
        for source in &due {
            let state = self.states.entry(*source).or_default();
            state.loading = true;
            state.last_attempt = Some(now);
        }
        due
    }

    pub fn finish(&mut self, source: UpdateSource, result: Option<Vec<ProductUpdate>>, now: f64) {
        let state = self.states.entry(source).or_default();
        match result {
            Some(items) => state.accept(items, now),
            None => state.reject(now),
        }
    }

    /// Drops anything a saved file should not have held: another source's posts, foreign links,
    /// overlong titles, expired or future dates.
    fn sanitized(mut self, now: f64) -> Self {
        for (source, state) in self.states.iter_mut() {
            state.loading = false;
            state.items.retain(|i| {
                i.source == *source && source.accepts(&i.url) && i.title.chars().count() <= 120 && now - i.date <= HORIZON && i.date <= now + 300.0
            });
            sort(&mut state.items);
            state.items.truncate(KEEP);
        }
        self
    }

    pub fn from_json(data: &[u8], now: f64) -> Self {
        if data.len() > MAX_BYTES {
            return Self::default();
        }
        let states = serde_json::from_slice::<BTreeMap<UpdateSource, FeedState>>(data).unwrap_or_default();
        Self { states, forced: false }.sanitized(now)
    }

    pub fn load(now: f64) -> Self {
        std::fs::read(cache_path()).map(|data| Self::from_json(&data, now)).unwrap_or_default()
    }

    pub fn save(&self) {
        if let Ok(data) = serde_json::to_vec(&self.states) {
            if data.len() <= MAX_BYTES {
                let _ = atomic_write(&cache_path(), &data);
            }
        }
    }
}

fn cache_path() -> PathBuf {
    app_data_dir().join("official-updates.json")
}

/// Reads one feed over the network: no cookies or redirects, bounded size.
pub fn fetch(source: UpdateSource, now: f64) -> Option<Vec<ProductUpdate>> {
    let response = http::get(source.feed_url(), &[("Accept", "application/xml, application/atom+xml, application/rss+xml")], MAX_BYTES).ok()?;
    if response.status != 200 {
        return None;
    }
    parse(&response.body, source, now)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ts(text: &str) -> f64 {
        chrono::DateTime::parse_from_rfc3339(text).unwrap().timestamp() as f64
    }

    const ATOM: &str = r#"<?xml version="1.0" encoding="UTF-8"?>
<feed xmlns="http://www.w3.org/2005/Atom">
  <title>Release notes from codex</title>
  <link rel="alternate" href="https://github.com/openai/codex/releases"/>
  <entry>
    <id>tag:github.com,2008:Repository/1/rust-v0.50.0</id>
    <updated>2026-10-28T18:00:00Z</updated>
    <link rel="alternate" type="text/html" href="https://github.com/openai/codex/releases/tag/rust-v0.50.0"/>
    <title>0.50.0</title>
    <content type="html">&lt;ul&gt;&lt;li&gt;Added &lt;code&gt;/review&lt;/code&gt; &amp;amp; more&lt;/li&gt;&lt;/ul&gt;</content>
  </entry>
  <entry>
    <id>tag:github.com,2008:Repository/1/evil</id>
    <updated>2026-10-27T18:00:00Z</updated>
    <link rel="alternate" href="https://evil.example/openai/codex/releases/tag/x"/>
    <title>Not ours</title>
  </entry>
  <entry>
    <id>tag:github.com,2008:Repository/1/old</id>
    <updated>2025-01-01T00:00:00Z</updated>
    <link rel="alternate" href="https://github.com/openai/codex/releases/tag/old"/>
    <title>Too old</title>
  </entry>
</feed>"#;

    const RSS: &str = r#"<?xml version="1.0"?>
<!-- generated -->
<rss version="2.0" xmlns:content="http://purl.org/rss/1.0/modules/content/">
<channel><title>Cursor</title><link>https://cursor.com/changelog</link>
<item>
  <title><![CDATA[Cursor 2.0 & </item> agents]]></title>
  <link>https://cursor.com/changelog/2-0</link>
  <guid>https://cursor.com/changelog/2-0</guid>
  <pubDate>Wed, 28 Oct 2026 12:00:00 GMT</pubDate>
  <category>Model</category>
  <description><![CDATA[<p>Introducing Composer,&nbsp;our model.</p>]]></description>
</item>
<item>
  <title>Dup</title>
  <link>https://cursor.com/changelog/2-0</link>
  <guid>https://cursor.com/changelog/2-0</guid>
  <pubDate>Wed, 28 Oct 2026 12:00:00 +0000</pubDate>
</item>
<item>
  <title>Port</title>
  <link>https://cursor.com:8443/changelog/x</link>
  <pubDate>Wed, 28 Oct 2026 12:00:00 +0000</pubDate>
</item>
</channel></rss>"#;

    #[test]
    fn atom_keeps_official_recent_posts() {
        let now = ts("2026-10-29T12:00:00Z");
        let items = parse(ATOM.as_bytes(), UpdateSource::Codex, now).unwrap();
        assert_eq!(items.len(), 1);
        let item = &items[0];
        assert_eq!(item.id, "codex:tag:github.com,2008:Repository/1/rust-v0.50.0");
        assert_eq!(item.url, "https://github.com/openai/codex/releases/tag/rust-v0.50.0");
        assert_eq!(item.title, "0.50.0");
        assert_eq!(item.summary.as_deref(), Some("Added /review & more"));
        assert_eq!(item.detail, None);
        assert_eq!(item.date, ts("2026-10-28T18:00:00Z"));
        assert!(item.is_feature());
        // The wrong format, a DTD or an oversized body is refused outright.
        assert!(parse(ATOM.as_bytes(), UpdateSource::Cursor, now).is_none());
        assert!(parse(b"<!DOCTYPE feed [<!ENTITY x \"y\">]><feed></feed>", UpdateSource::Codex, now).is_none());
        assert!(parse(&vec![b' '; MAX_BYTES + 1], UpdateSource::Codex, now).is_none());
    }

    #[test]
    fn rss_reads_cdata_dedupes_and_rejects_ports() {
        let now = ts("2026-10-29T12:00:00Z");
        let items = parse(RSS.as_bytes(), UpdateSource::Cursor, now).unwrap();
        assert_eq!(items.len(), 1, "{items:?}");
        assert_eq!(items[0].title, "Cursor 2.0 & agents");
        assert_eq!(items[0].summary.as_deref(), Some("Introducing Composer, our model."));
        assert_eq!(items[0].category.as_deref(), Some("Model"));
        assert!(items[0].is_model());
        assert_eq!(items[0].date, ts("2026-10-28T12:00:00Z"));
    }

    #[test]
    fn accepts_only_provider_post_pages() {
        assert!(UpdateSource::ClaudeCode.accepts("https://github.com/anthropics/claude-code/releases/tag/v2.0.0"));
        assert!(UpdateSource::ClaudeCode.accepts("https://GitHub.com/anthropics/claude-code/releases/tag/v2"));
        assert!(!UpdateSource::ClaudeCode.accepts("http://github.com/anthropics/claude-code/releases/tag/v2"));
        assert!(!UpdateSource::ClaudeCode.accepts("https://user@github.com/anthropics/claude-code/releases/tag/v2"));
        assert!(!UpdateSource::ClaudeCode.accepts("https://github.com/openai/codex/releases/tag/v2"));
        assert!(UpdateSource::Antigravity.accepts("https://antigravity.google/blog/launch"));
        assert!(!UpdateSource::Antigravity.accepts("https://antigravity.google.evil/blog/launch"));
    }

    #[test]
    fn fetch_schedule_waits_six_hours_or_thirty_minutes_after_failure() {
        let now = 1_000_000.0;
        let enabled = [Provider::Codex];
        let mut updates = Updates::default();
        assert!(updates.any_due(&enabled, now));
        assert_eq!(updates.begin(&enabled, now), [UpdateSource::Codex]);
        assert!(!updates.any_due(&enabled, now), "a fetch in flight is not repeated");
        updates.finish(UpdateSource::Codex, None, now);
        assert!(!updates.any_due(&enabled, now + RETRY - 1.0));
        assert!(updates.any_due(&enabled, now + RETRY));
        let later = now + RETRY;
        updates.begin(&enabled, later);
        let item = ProductUpdate { id: "codex:1".into(), source: UpdateSource::Codex, title: "1".into(), summary: None, detail: None,
            date: later - 60.0, url: "https://github.com/openai/codex/releases/tag/1".into(), category: None };
        updates.finish(UpdateSource::Codex, Some(vec![item.clone()]), later);
        assert!(!updates.any_due(&enabled, later + TTL - 1.0));
        assert!(updates.any_due(&enabled, later + TTL));
        updates.forced = true;
        assert!(updates.any_due(&enabled, later + 1.0));
        assert_eq!(updates.begin(&enabled, later + 1.0).len(), 1);
        assert!(!updates.forced);
        // A failed refresh keeps the saved posts; a disabled provider is never fetched.
        updates.finish(UpdateSource::Codex, None, later + 2.0);
        assert_eq!(updates.state(UpdateSource::Codex).items, [item.clone()]);
        assert!(!updates.any_due(&[], later));

        // The cache round-trips without the in-flight flag and drops foreign links.
        let mut saved = updates.clone();
        saved.states.get_mut(&UpdateSource::Codex).unwrap().loading = true;
        let mut bad = item.clone();
        bad.id = "codex:2".into();
        bad.url = "https://evil.example/x".into();
        saved.states.get_mut(&UpdateSource::Codex).unwrap().items.push(bad);
        let data = serde_json::to_vec(&saved.states).unwrap();
        let loaded = Updates::from_json(&data, later + 3.0);
        let state = loaded.state(UpdateSource::Codex);
        assert!(!state.loading);
        assert!(state.failed);
        assert_eq!(state.items, [item]);
    }
}
