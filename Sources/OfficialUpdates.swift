import Foundation
import Combine

/// Product news comes from provider-owned feeds. Reset announcements remain a separate source.
enum UpdateSource: String, CaseIterable, Codable, Identifiable {
    case claudeCode, codex, cursor, antigravity

    var id: String { rawValue }
    var provider: Provider {
        switch self {
        case .claudeCode: .claude
        case .codex: .codex
        case .cursor: .cursor
        case .antigravity: .antigravity
        }
    }
    var title: String {
        switch self {
        case .claudeCode: "Claude Code"
        case .codex: "Codex"
        case .cursor: "Cursor"
        case .antigravity: "Antigravity"
        }
    }
    var attribution: String {
        switch self {
        case .claudeCode: "Anthropic releases"
        case .codex: "OpenAI Codex releases"
        case .cursor: "Cursor changelog"
        case .antigravity: "Google Antigravity blog"
        }
    }
    var feedURL: URL {
        switch self {
        case .claudeCode: URL(string: "https://raw.githubusercontent.com/anthropics/claude-code/main/feed.xml")!
        case .codex: URL(string: "https://github.com/openai/codex/releases.atom")!
        case .cursor: URL(string: "https://cursor.com/changelog/rss.xml")!
        case .antigravity: URL(string: "https://antigravity.google/blog/rss.xml")!
        }
    }
    var historyURL: URL {
        switch self {
        case .claudeCode: URL(string: "https://github.com/anthropics/claude-code/releases")!
        case .codex: URL(string: "https://github.com/openai/codex/releases")!
        case .cursor: URL(string: "https://cursor.com/changelog")!
        case .antigravity: URL(string: "https://www.antigravity.google/changelog")!
        }
    }
    /// GitHub release feeds are Atom; the vendor changelogs are RSS.
    var isAtom: Bool { self == .claudeCode || self == .codex }

    func accepts(_ url: URL) -> Bool {
        guard url.scheme == "https", url.user == nil, url.password == nil, url.port == nil else { return false }
        let host = url.host?.lowercased()
        switch self {
        case .claudeCode: return host == "github.com" && url.path.hasPrefix("/anthropics/claude-code/releases/")
        case .codex: return host == "github.com" && url.path.hasPrefix("/openai/codex/releases/")
        case .cursor: return host == "cursor.com" && url.path.hasPrefix("/changelog/")
        case .antigravity: return host == "antigravity.google" && url.path.hasPrefix("/blog/")
        }
    }
}

struct ProductUpdate: Codable, Equatable, Identifiable {
    let id: String
    let source: UpdateSource
    let title: String
    let summary: String?
    let detail: String?
    let date: Date
    let url: URL
    let category: String?

    var isFeature: Bool {
        if category?.lowercased() == "model" { return true }
        let lead = (summary ?? title).trimmingCharacters(in: CharacterSet(charactersIn: "•-–— \t\n")).lowercased()
        return ["added", "introducing", "introduced", "launched", "new "].contains { lead.hasPrefix($0) }
    }
}

enum OfficialUpdateParser {
    static let maximumBytes = 512 * 1_024

    static func parse(_ data: Data, from source: UpdateSource, now: Date = Date()) throws -> [ProductUpdate] {
        guard data.count <= maximumBytes, let xml = String(data: data, encoding: .utf8),
              !xml.localizedCaseInsensitiveContains("<!DOCTYPE"),
              !xml.localizedCaseInsensitiveContains("<!ENTITY") else { throw URLError(.cannotParseResponse) }
        let reader = FeedReader()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = reader
        guard parser.parse(), reader.root == (source.isAtom ? "feed" : "rss") else {
            throw URLError(.cannotParseResponse)
        }
        var seen = Set<String>()
        return reader.items.compactMap { item -> ProductUpdate? in
            let rawURL = item["link"] ?? item["id"] ?? item["guid"] ?? ""
            guard let url = URL(string: rawURL), source.accepts(url),
                  let date = date(item[source.isAtom ? "updated" : "pubDate"], atom: source.isAtom),
                  date <= now.addingTimeInterval(300), now.timeIntervalSince(date) <= 180 * 86_400,
                  let title = clean(item["title"], limit: 120), !title.isEmpty else { return nil }
            let id = "\(source.rawValue):\(item["id"] ?? item["guid"] ?? url.absoluteString)"
            guard seen.insert(id).inserted else { return nil }
            let description = clean(item["description"], limit: 220)
            let content = clean(item["content:encoded"] ?? item["content"], limit: 900)
            let summary = description ?? content.map { String($0.prefix(220)) }
            return ProductUpdate(id: id, source: source, title: title, summary: summary,
                                 detail: content == summary ? nil : content, date: date, url: url,
                                 category: clean(item["category"], limit: 36))
        }.sorted { $0.date == $1.date ? $0.id < $1.id : $0.date > $1.date }
    }

    private static func date(_ raw: String?, atom: Bool) -> Date? {
        guard let raw else { return nil }
        if atom {
            let formatter = ISO8601DateFormatter()
            return formatter.date(from: raw) ?? {
                formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                return formatter.date(from: raw)
            }()
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        return formatter.date(from: raw)
    }

    private static func clean(_ raw: String?, limit: Int) -> String? {
        guard var text = raw else { return nil }
        text = text.replacingOccurrences(of: "<[^>]*>", with: " ", options: .regularExpression)
        for (entity, value) in ["&nbsp;": " ", "&#39;": "'", "&quot;": "\"", "&lt;": "<", "&gt;": ">", "&amp;": "&"] {
            text = text.replacingOccurrences(of: entity, with: value)
        }
        text = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !text.isEmpty else { return nil }
        return text.count > limit ? String(text.prefix(limit - 1)) + "…" : text
    }
}

private final class FeedReader: NSObject, XMLParserDelegate {
    var root: String?
    var items: [[String: String]] = []
    private var item: [String: String]?
    private var field: String?
    private var value = ""

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        if root == nil { root = name }
        if name == "entry" || name == "item" { item = [:]; return }
        guard item != nil else { return }
        if name == "link", let href = attributes["href"] { item?["link"] = href }
        if ["id", "guid", "title", "updated", "pubDate", "link", "description", "content", "content:encoded", "category"].contains(name) {
            field = name
            value = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { if field != nil { value += string } }
    func parser(_ parser: XMLParser, foundCDATA data: Data) {
        if field != nil, let string = String(data: data, encoding: .utf8) { value += string }
    }
    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if name == "entry" || name == "item" {
            if let item { items.append(item) }
            item = nil
        } else if name == field {
            if !value.isEmpty { item?[name] = value.trimmingCharacters(in: .whitespacesAndNewlines) }
            field = nil
        }
    }
}

struct UpdateFeedState: Codable {
    var items: [ProductUpdate] = []
    var lastAttempt: Date?
    var lastSuccess: Date?
    var failed = false
    var loading = false

    func shouldFetch(at now: Date, force: Bool = false) -> Bool {
        guard !loading else { return false }
        if force { return true }
        let delay: TimeInterval = failed ? 30 * 60 : 6 * 3_600
        return lastAttempt.map { now.timeIntervalSince($0) < 0 || now.timeIntervalSince($0) >= delay } ?? true
    }

    mutating func accept(_ incoming: [ProductUpdate], at now: Date) {
        var byID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { _, newer in newer })
        for item in incoming { byID[item.id] = item }
        items = byID.values.filter { now.timeIntervalSince($0.date) <= 180 * 86_400 }
            .sorted { $0.date == $1.date ? $0.id < $1.id : $0.date > $1.date }
        if items.count > 80 { items = Array(items.prefix(80)) }
        lastAttempt = now
        lastSuccess = now
        failed = false
        loading = false
    }

    mutating func reject(at now: Date) {
        lastAttempt = now
        failed = true
        loading = false
    }
}

@MainActor
final class OfficialUpdates: ObservableObject {
    @Published private(set) var states: [UpdateSource: UpdateFeedState]
    private let cacheURL: URL?
    private let fetch: (UpdateSource) async throws -> Data

    init(cacheURL: URL? = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
        .appendingPathComponent("AI Meter/official-updates.json"),
         initialStates: [UpdateSource: UpdateFeedState]? = nil,
         fetch: ((UpdateSource) async throws -> Data)? = nil) {
        self.cacheURL = cacheURL
        let saved = cacheURL.flatMap { url -> Data? in
            guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  size <= 512 * 1_024 else { return nil }
            return try? Data(contentsOf: url)
        }.flatMap { try? JSONDecoder().decode([UpdateSource: UpdateFeedState].self, from: $0) }
        states = initialStates ?? saved ?? [:]
        self.fetch = fetch ?? { source in
            let (data, status) = try await ProviderHTTP.get(source.feedURL, headers: ["Accept": "application/xml, application/rss+xml"],
                                                            service: source.attribution, maximumBytes: OfficialUpdateParser.maximumBytes)
            guard status == 200 else { throw URLError(.badServerResponse) }
            return data
        }
        for source in UpdateSource.allCases {
            guard var state = states[source] else { continue }
            state.loading = false // An interrupted fetch must never prevent future refreshes.
            state.items = Array(state.items.filter {
                $0.source == source && source.accepts($0.url) && $0.title.count <= 120 &&
                Date().timeIntervalSince($0.date) <= 180 * 86_400 && $0.date <= Date().addingTimeInterval(300)
            }.sorted { $0.date > $1.date }.prefix(80))
            states[source] = state
        }
    }

    func state(_ source: UpdateSource) -> UpdateFeedState { states[source] ?? UpdateFeedState() }

    func refreshIfDue(enabled: Set<Provider>, force: Bool = false, now: Date = Date()) {
        for source in UpdateSource.allCases where enabled.contains(source.provider) {
            var current = state(source)
            guard current.shouldFetch(at: now, force: force) else { continue }
            current.loading = true
            current.lastAttempt = now
            states[source] = current
            Task { [weak self] in
                guard let self else { return }
                do {
                    let parsed = try OfficialUpdateParser.parse(try await fetch(source), from: source)
                    var next = state(source)
                    next.accept(parsed, at: Date())
                    states[source] = next
                } catch {
                    var next = state(source)
                    next.reject(at: Date())
                    states[source] = next
                }
                save()
            }
        }
    }

    private func save() {
        guard let cacheURL, let data = try? JSONEncoder().encode(states), data.count <= 512 * 1_024 else { return }
        do {
            try FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: cacheURL, options: .atomic)
        } catch { /* The visible feed remains usable for this run. */ }
    }
}
