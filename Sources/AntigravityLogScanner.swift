import Foundation
import Darwin
import SQLite3

private let antigravitySQLiteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Persists non-secret Antigravity model enum-to-label mappings from live `GetUserStatus` responses
/// so offline SQLite conversation scans can resolve model identifiers cleanly.
enum AntigravityModelCatalog {
    private static let filename = "antigravity-model-map.v1.plist"
    private static let maximumBytes = 262_144

    struct Store: Codable {
        var enumStrings: [String: String] = [:]
        var enumNumbers: [Int: String] = [:]
    }

    static func fileURL(cacheDirectory: URL?) -> URL? {
        cacheDirectory?.appendingPathComponent(filename)
    }

    static func load(cacheDirectory: URL? = LocalLogScanner.defaultCacheURL) -> Store {
        guard let url = fileURL(cacheDirectory: cacheDirectory),
              let data = boundedPlistData(url: url, maximumBytes: maximumBytes),
              let store = try? ActivityCacheDecoder.decode(Store.self, from: data) else {
            return Store()
        }
        return store
    }

    @discardableResult
    static func record(userStatusData: Data, cacheDirectory: URL? = LocalLogScanner.defaultCacheURL) -> Bool {
        let extracted = extractMappings(from: userStatusData)
        guard !extracted.isEmpty else { return false }
        return merge(enumStrings: extracted, enumNumbers: [:], cacheDirectory: cacheDirectory)
    }

    @discardableResult
    static func merge(enumStrings: [String: String], enumNumbers: [Int: String],
                      cacheDirectory: URL? = LocalLogScanner.defaultCacheURL) -> Bool {
        guard !enumStrings.isEmpty || !enumNumbers.isEmpty,
              let url = fileURL(cacheDirectory: cacheDirectory) else { return false }
        var store = load(cacheDirectory: cacheDirectory)
        var changed = false
        for (key, value) in enumStrings {
            let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedVal = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedKey.isEmpty, !trimmedVal.isEmpty, store.enumStrings[trimmedKey] != trimmedVal else { continue }
            store.enumStrings[trimmedKey] = trimmedVal
            changed = true
        }
        for (key, value) in enumNumbers {
            let trimmedVal = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedVal.isEmpty, store.enumNumbers[key] != trimmedVal else { continue }
            store.enumNumbers[key] = trimmedVal
            changed = true
        }
        guard changed else { return false }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        guard let data = try? encoder.encode(store), data.count <= maximumBytes else { return false }
        return writePrivateData(data, to: url)
    }

    static func extractMappings(from userStatusData: Data) -> [String: String] {
        guard let root = try? JSONSerialization.jsonObject(with: userStatusData) as? [String: Any] else { return [:] }
        let status = (root["userStatus"] as? [String: Any]) ?? root
        let config = status["cascadeModelConfigData"] as? [String: Any]
        guard let configs = (config?["clientModelConfigs"] ?? status["models"] ?? root["models"]) as? [[String: Any]] else {
            return [:]
        }
        var mappings: [String: String] = [:]
        for item in configs {
            guard let label = (item["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !label.isEmpty else { continue }
            if let alias = item["modelOrAlias"] as? [String: Any],
               let modelEnum = (alias["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !modelEnum.isEmpty {
                mappings[modelEnum] = label
            }
            if let modelID = (item["modelId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !modelID.isEmpty {
                mappings[modelID] = label
            }
        }
        return mappings
    }
}

/// Minimal wire-format protobuf decoder that extracts only Antigravity timestamps, model IDs,
/// message IDs, and token counts while ignoring prompts, chat bodies, and credentials.
enum AntigravityProtobuf {
    struct ModelUsage: Equatable {
        var modelEnumInt: Int?
        var input: Int64 = 0
        var output: Int64 = 0
        var cacheRead: Int64 = 0
        var messageID: String?
    }

    struct StepInfo: Equatable {
        var timestamp: Date?
        var executionID: String?
        var modelUsage: ModelUsage?
    }

    struct GenInfo: Equatable {
        var executionID: String?
        var modelEnumInt: Int?
        var modelEnumString: String?
        var responseModel: String?
        var modelDisplayName: String?
        var usage: ModelUsage?
    }

    private enum WireValue {
        case varint(UInt64)
        case bytes(Data)
        case fixed
    }

    private static let minValidEpoch: TimeInterval = 1_600_000_000
    private static let maxValidEpoch: TimeInterval = 2_500_000_000
    private static let maxTokenCount: Int64 = 10_000_000_000

    static func parseStep(_ data: Data) -> StepInfo? {
        guard !data.isEmpty, let fields = decodeFields(data) else { return nil }
        var info = StepInfo()
        for (field, value) in fields {
            switch (field, value) {
            case (1, .bytes(let sub)), (6, .bytes(let sub)), (7, .bytes(let sub)), (8, .bytes(let sub)):
                if info.timestamp == nil { info.timestamp = parseTimestamp(sub) }
            case (9, .bytes(let sub)):
                info.modelUsage = parseUsage(sub)
            case (12, .bytes(let sub)):
                if let eid = utf8NonEmpty(sub) { info.executionID = eid }
            default:
                break
            }
        }
        return info
    }

    static func parseGenMetadata(_ data: Data) -> GenInfo? {
        guard !data.isEmpty, let fields = decodeFields(data) else { return nil }
        var info = GenInfo()
        for (field, value) in fields {
            switch (field, value) {
            case (4, .bytes(let sub)):
                if let eid = utf8NonEmpty(sub) { info.executionID = eid }
            case (1, .bytes(let sub)):
                parseChatModel(sub, into: &info)
            default:
                break
            }
        }
        return info
    }

    private static func parseChatModel(_ data: Data, into info: inout GenInfo) {
        guard let fields = decodeFields(data) else { return }
        for (field, value) in fields {
            switch (field, value) {
            case (3, .varint(let raw)):
                if let val = Int(exactly: raw), val > 0 { info.modelEnumInt = val }
            case (4, .bytes(let sub)):
                info.usage = parseUsage(sub)
            case (19, .bytes(let sub)):
                if let text = modelName(utf8NonEmpty(sub)) { info.responseModel = text }
            case (20, .bytes(let sub)):
                if let (key, val) = parseCustomMetadataEntry(sub), key == "model_enum", let val = modelName(val) {
                    info.modelEnumString = val
                }
            case (21, .bytes(let sub)):
                if let text = modelName(utf8NonEmpty(sub)) { info.modelDisplayName = text }
            default:
                break
            }
        }
        if info.modelEnumInt == nil, let usageEnum = info.usage?.modelEnumInt {
            info.modelEnumInt = usageEnum
        }
    }

    private static func parseCustomMetadataEntry(_ data: Data) -> (String, String)? {
        guard let fields = decodeFields(data) else { return nil }
        var key: String?
        var value: String?
        for (field, raw) in fields {
            guard case .bytes(let sub) = raw else { continue }
            if field == 1 { key = utf8NonEmpty(sub) }
            else if field == 2 { value = utf8NonEmpty(sub) }
        }
        guard let key, let value else { return nil }
        return (key, value)
    }

    private static func parseUsage(_ data: Data) -> ModelUsage? {
        guard let fields = decodeFields(data) else { return nil }
        var usage = ModelUsage()
        var fallbackID: String?
        for (field, value) in fields {
            switch (field, value) {
            case (1, .varint(let raw)):
                if let val = Int(exactly: raw), val > 0 { usage.modelEnumInt = val }
            case (2, .varint(let raw)):
                usage.input = clampCount(raw)
            case (3, .varint(let raw)):
                usage.output = clampCount(raw)
            case (5, .varint(let raw)):
                usage.cacheRead = clampCount(raw)
            case (7, .bytes(let sub)):
                if let id = utf8NonEmpty(sub) { usage.messageID = id }
            case (11, .bytes(let sub)), (12, .bytes(let sub)):
                if fallbackID == nil { fallbackID = utf8NonEmpty(sub) }
            default:
                break
            }
        }
        if usage.messageID == nil { usage.messageID = fallbackID }
        return usage
    }

    private static func parseTimestamp(_ data: Data) -> Date? {
        guard let fields = decodeFields(data) else { return nil }
        var seconds: Int64?
        var nanos: Int64 = 0
        for (field, value) in fields {
            guard case .varint(let raw) = value else { continue }
            if field == 1 {
                guard raw <= UInt64(Int64.max) else { return nil }
                seconds = Int64(raw)
            } else if field == 2 {
                guard raw < 1_000_000_000 else { continue }
                nanos = Int64(raw)
            }
        }
        guard let seconds else { return nil }
        let interval = TimeInterval(seconds) + TimeInterval(nanos) / 1_000_000_000
        guard (minValidEpoch...maxValidEpoch).contains(interval) else { return nil }
        return Date(timeIntervalSince1970: interval)
    }

    private static func decodeFields(_ data: Data) -> [(Int, WireValue)]? {
        var index = data.startIndex
        let end = data.endIndex
        var fields: [(Int, WireValue)] = []
        while index < end {
            guard let (tag, afterTag) = readVarint(data, from: index) else { return nil }
            index = afterTag
            let wireType = Int(tag & 0x7)
            let fieldNumber = Int(tag >> 3)
            guard fieldNumber > 0 else { return nil }
            switch wireType {
            case 0:
                guard let (value, next) = readVarint(data, from: index) else { return nil }
                fields.append((fieldNumber, .varint(value)))
                index = next
            case 1:
                guard end - index >= 8 else { return nil }
                fields.append((fieldNumber, .fixed))
                index += 8
            case 2:
                guard let (length, payloadStart) = readVarint(data, from: index),
                      length <= UInt64(end - payloadStart) else { return nil }
                let payloadEnd = payloadStart + Int(length)
                fields.append((fieldNumber, .bytes(data[payloadStart..<payloadEnd])))
                index = payloadEnd
            case 5:
                guard end - index >= 4 else { return nil }
                fields.append((fieldNumber, .fixed))
                index += 4
            default:
                return nil
            }
        }
        return fields
    }

    private static func readVarint(_ data: Data, from start: Int) -> (UInt64, Int)? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        var index = start
        for _ in 0..<10 {
            guard index < data.endIndex else { return nil }
            let byte = data[index]
            index += 1
            result |= UInt64(byte & 0x7f) << shift
            if byte & 0x80 == 0 { return (result, index) }
            shift += 7
        }
        return nil
    }

    /// Model labels come from inferred protobuf fields and enter caches and peer snapshots, so a
    /// long or control-bearing value (a schema change, or conversation text) is dropped and the
    /// enum label is used instead.
    static func modelName(_ text: String?) -> String? {
        guard let text, !text.isEmpty, text.utf8.count <= 128,
              !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        return text
    }

    private static func utf8NonEmpty(_ data: Data) -> String? {
        guard let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        return text
    }

    private static func clampCount(_ raw: UInt64) -> Int64 {
        raw <= UInt64(maxTokenCount) ? Int64(raw) : maxTokenCount
    }
}

/// Reads Antigravity conversation SQLite DBs locally and builds an exact `ActivityLedger` +
/// `ActivityCoverage`, storing only usage timestamps, model identifiers, project names, and hashed IDs.
final class AntigravityLogScanner {
    struct DBState: Codable {
        var modified: Date = .distantPast
        var size: Int64 = 0
        var walModified: Date = .distantPast
        var walSize: Int64 = 0
        var ledger = ActivityLedger()
        var seen: Set<UInt64> = []
    }

    struct Cache: Codable {
        static let currentVersion = 4
        var version = Cache.currentVersion
        var files: [String: DBState] = [:]
        var archive = ActivityLedger()
        var archivedSeen: Set<UInt64> = []
        var enumModels: [Int: String] = [:]
        var observedRoots: [UInt64] = []
        var coverageSince: Date?
        var coverageThrough: Date?
        var coverageEvidence: ActivityCoverage?
        var coverageCheckpointAt: Date?
    }

    private let roots: [URL]
    private let cacheDirectory: URL?
    private let summaryDatabases: [URL]
    private let horizon: TimeInterval
    private let dayContext: ActivityDayContext

    init(roots: [URL]? = nil, cacheURL: URL? = LocalLogScanner.defaultCacheURL,
         summaryDatabases: [URL]? = nil, horizon: TimeInterval = 400 * 86_400,
         dayContext: ActivityDayContext = .current) {
        let resolvedRoots = roots ?? Self.defaultRoots()
        self.roots = resolvedRoots
        self.cacheDirectory = cacheURL
        self.summaryDatabases = summaryDatabases ?? Self.summaryDatabases(for: resolvedRoots)
        self.horizon = horizon
        self.dayContext = dayContext
    }

    static func defaultRoots(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        let manager = FileManager.default
        func isRealDirectory(_ url: URL) -> Bool {
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            return values?.isDirectory == true && values?.isSymbolicLink != true
        }
        func antigravitySubroots(under geminiDir: URL) -> [URL] {
            guard isRealDirectory(geminiDir),
                  let names = try? manager.contentsOfDirectory(atPath: geminiDir.path) else { return [] }
            return names
                .filter { $0.lowercased().hasPrefix("antigravity") }
                .sorted()
                .compactMap { name -> URL? in
                    let child = geminiDir.appendingPathComponent(name, isDirectory: true)
                    guard isRealDirectory(child) else { return nil }
                    let conv = child.appendingPathComponent("conversations", isDirectory: true)
                    return isRealDirectory(conv) ? conv : nil
                }
        }

        let gemini = home.appendingPathComponent(".gemini", isDirectory: true)
        // Primary roots get the same no-symlink rule as every other root.
        var candidates = ["antigravity", "antigravity-cli"].compactMap { name -> URL? in
            let parent = gemini.appendingPathComponent(name, isDirectory: true)
            let conv = parent.appendingPathComponent("conversations", isDirectory: true)
            return isRealDirectory(gemini) && isRealDirectory(parent) && isRealDirectory(conv) ? conv : nil
        }
        candidates.append(contentsOf: antigravitySubroots(under: gemini))

        // T3 Code runs per-account Antigravity ACP instances under ~/.t3/userdata/providers/antigravity/<id>/...
        let t3Antigravity = home.appendingPathComponent(".t3/userdata/providers/antigravity", isDirectory: true)
        if isRealDirectory(t3Antigravity),
           let profiles = try? manager.contentsOfDirectory(atPath: t3Antigravity.path) {
            for profile in profiles.sorted() {
                let profileDir = t3Antigravity.appendingPathComponent(profile, isDirectory: true)
                guard isRealDirectory(profileDir) else { continue }
                let acpConversations = profileDir.appendingPathComponent("antigravity-acp/conversations", isDirectory: true)
                if isRealDirectory(acpConversations) {
                    candidates.append(acpConversations)
                }
                let usageGemini = profileDir.appendingPathComponent("usage-home/.gemini", isDirectory: true)
                candidates.append(contentsOf: antigravitySubroots(under: usageGemini))
            }
        }

        var seen = Set<String>()
        return candidates.compactMap { url in
            let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
            return seen.insert(resolved.path).inserted ? resolved : nil
        }
    }

    static func summaryDatabases(for roots: [URL]) -> [URL] {
        var seen = Set<String>()
        return roots.compactMap { root in
            // Resolve the folder only; a symlinked leaf must reach the opener unresolved so it is refused.
            let db = root.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
                .appendingPathComponent("conversation_summaries.db")
            return seen.insert(db.path).inserted ? db : nil
        }
    }

    static func defaultSummaryDatabases(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        summaryDatabases(for: defaultRoots(home: home))
    }

    func scan(now: Date = Date()) -> ActivityLedger { scanResult(now: now).ledger }

    func scanResult(now: Date = Date()) -> LocalLogScanner.ScanResult {
        let lockFD = cacheDirectory.flatMap { lockFile(at: $0.appendingPathComponent("activity-antigravity.day-v1.lock")) }
        defer { if let lockFD { flock(lockFD, LOCK_UN); close(lockFD) } }

        let loaded = loadCache()
        var cache = loaded.cache
        if cache.version != Cache.currentVersion { cache = Cache() }
        var modelCatalog = AntigravityModelCatalog.load(cacheDirectory: cacheDirectory)
        for (enumInt, model) in cache.enumModels where modelCatalog.enumNumbers[enumInt] == nil {
            modelCatalog.enumNumbers[enumInt] = model
        }

        let listed = discoverDatabases(knownRoots: Set(cache.observedRoots))
        var issues: [String] = []
        if let cacheIssue = loaded.issue { issues.append(cacheIssue) }
        issues.append(contentsOf: listed.issues)

        let anyMissingRoot = !listed.missingObservedRoots.isEmpty
        if anyMissingRoot { issues.append("Some Antigravity conversation folders are unavailable; activity coverage is partial") }

        let presentKeys = Set(listed.files.map(\.key))
        let changedFiles = listed.files.filter { file in
            guard let existing = cache.files[file.key] else { return true }
            return existing.modified != file.modified || existing.size != file.size
                || existing.walModified != file.walModified || existing.walSize != file.walSize
        }

        let projects: [String: String] = changedFiles.isEmpty ? [:] : loadConversationProjects()
        let changedKeys = Set(changedFiles.map(\.key))
        var globalSeen = cache.archivedSeen
        for (key, state) in cache.files where !changedKeys.contains(key) {
            globalSeen.formUnion(state.seen)
        }
        // Preserve already-known seen hashes from unchanged entries plus non-overwriting re-scans.
        var learnedEnums: [Int: String] = [:]
        var bytesRead: Int64 = 0
        var unreadableCount = 0

        for file in changedFiles {
            // Each file decodes many protobuf rows; release their temporaries before the next file.
            autoreleasepool {
                guard let extracted = readConversationDB(file.url) else {
                    unreadableCount += 1
                    return
                }
                bytesRead += file.size
                for (enumInt, label) in extracted.enums { learnedEnums[enumInt] = label }
                var mergedEnums = modelCatalog.enumNumbers
                for (k, v) in learnedEnums { mergedEnums[k] = v }

                let conversationID = file.url.deletingPathExtension().lastPathComponent
                let project = projects[conversationID]

                var fileLedger = ActivityLedger()
                var fileSeen = Set<UInt64>()
                var hasFutureEvent = false
                for event in extracted.events {
                    guard let date = event.date else { continue }
                    if date > now {
                        hasFutureEvent = true
                        continue
                    }
                    let hash = stableHash("ag|\(event.dedupKey)")
                    if globalSeen.contains(hash) || !fileSeen.insert(hash).inserted { continue }
                    globalSeen.insert(hash)
                    let model = resolveModelName(event: event, learnedEnums: mergedEnums, catalog: modelCatalog)
                    fileLedger.add(date, model: model, event.counts, now: now, project: project, context: dayContext)
                }
                cache.files[file.key] = DBState(
                    modified: hasFutureEvent ? .distantPast : file.modified,
                    size: file.size,
                    walModified: hasFutureEvent ? .distantPast : file.walModified,
                    walSize: file.walSize,
                    ledger: fileLedger, seen: fileSeen
                )
            }
        }

        if unreadableCount > 0 {
            issues.append("\(unreadableCount) Antigravity conversation database(s) could not be read; activity coverage is partial")
        }
        if !learnedEnums.isEmpty {
            for (k, v) in learnedEnums { cache.enumModels[k] = v }
            _ = AntigravityModelCatalog.merge(enumStrings: [:], enumNumbers: learnedEnums, cacheDirectory: cacheDirectory)
        }

        if !anyMissingRoot {
            let deletedKeys = cache.files.keys.filter { !presentKeys.contains($0) }
            for key in deletedKeys {
                if let removed = cache.files.removeValue(forKey: key) {
                    cache.archive.merge(removed.ledger)
                    cache.archivedSeen.formUnion(removed.seen)
                }
            }
        }

        for rootID in listed.observedRootIDs where !cache.observedRoots.contains(rootID) {
            cache.observedRoots.append(rootID)
        }

        trim(&cache, now: now)
        let ledger = combined(cache, now: now)
        let scanCompleted = listed.issues.isEmpty && !anyMissingRoot && unreadableCount == 0
        let holes = LocalLogScanner.timeDetailHoles(ledger.dated(context: dayContext), dayContext: dayContext, now: now)
        let oldInterval = cache.coverageSince.flatMap { since in cache.coverageThrough.map {
            ActivityCoverageInterval(since: since, through: $0)
        } }
        var evidence = cache.coverageEvidence ?? ActivityCoverage(status: "complete",
            daily: oldInterval, hourly: oldInterval, fine: oldInterval)
        let checkpoint = cache.coverageEvidence == nil ? oldInterval?.through : cache.coverageCheckpointAt
        if scanCompleted {
            evidence.recordScan(at: now, after: checkpoint,
                                dailyRetention: horizon, hourlyHoles: holes.hourly, fineHoles: holes.fine)
        } else {
            evidence.trimIntervals(at: now, dailyRetention: horizon, hourlyHoles: holes.hourly, fineHoles: holes.fine)
        }
        cache.coverageCheckpointAt = scanCompleted ? now : nil
        if ledger.hasUnresolvedDays {
            issues.append("Retained Antigravity day labels have unresolved calendar/timezone provenance")
        }
        if !holes.hourly.isEmpty || !holes.fine.isEmpty {
            issues.append("Retained Antigravity history has incomplete recent time detail; daily totals are preserved")
        }
        evidence.status = issues.isEmpty ? "complete" : "partial"
        evidence.reason = issues.first
        cache.coverageEvidence = evidence
        cache.coverageSince = evidence.dailyIntervals?.last?.since
        cache.coverageThrough = evidence.dailyIntervals?.last?.through

        if loaded.issue == nil && !saveCache(cache, destination: loaded.destination) {
            issues.append("Could not save Antigravity activity cache; prior saved history is preserved")
            evidence.status = "partial"
            evidence.reason = issues.first
        }

        return LocalLogScanner.ScanResult(
            ledger: ledger, coverage: issues.first, issues: Array(Set(issues)).sorted(),
            bytesRead: bytesRead, coverageEvidence: evidence, authoritativeDayHistory: loaded.issue == nil
        )
    }

    // MARK: - Discovery & Metadata

    private struct DatabaseFile {
        let key: String
        let url: URL
        let size: Int64
        let modified: Date
        let walSize: Int64
        let walModified: Date
    }

    private func discoverDatabases(knownRoots existingCacheRoots: Set<UInt64>) -> (files: [DatabaseFile], observedRootIDs: [UInt64], missingObservedRoots: [URL], issues: [String]) {
        let manager = FileManager.default
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        var files: [DatabaseFile] = []
        var observed: [UInt64] = []
        var missing: [URL] = []
        var issues: [String] = []
        var seenCanonicals = Set<String>()

        for root in roots {
            let resolved = root.standardizedFileURL.resolvingSymlinksInPath()
            let rootID = stableHash(resolved.path)
            guard seenCanonicals.insert(resolved.path).inserted else { continue }
            var isDir: ObjCBool = false
            guard manager.fileExists(atPath: resolved.path, isDirectory: &isDir) else {
                if existingCacheRoots.contains(rootID) { missing.append(resolved) }
                continue
            }
            guard isDir.boolValue else {
                issues.append("Antigravity conversation root is not a folder")
                continue
            }
            observed.append(rootID)
            let entries: [URL]
            do {
                entries = try manager.contentsOfDirectory(at: resolved, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
            } catch {
                issues.append("Could not inspect Antigravity conversation folder")
                continue
            }
            for url in entries where url.pathExtension == "db" {
                guard let values = try? url.resourceValues(forKeys: Set(keys)),
                      values.isSymbolicLink != true,
                      values.isRegularFile == true else { continue }
                let size = Int64(values.fileSize ?? 0)
                let modified = values.contentModificationDate ?? .distantPast
                let walURL = URL(fileURLWithPath: url.path + "-wal")
                let walVals = try? walURL.resourceValues(forKeys: Set(keys))
                let walSize = walVals?.isSymbolicLink != true ? Int64(walVals?.fileSize ?? 0) : 0
                let walModified = walVals?.isSymbolicLink != true ? (walVals?.contentModificationDate ?? .distantPast) : .distantPast
                let cacheKey = "\(String(rootID, radix: 16))/\(url.lastPathComponent)"
                files.append(DatabaseFile(key: cacheKey, url: url, size: size, modified: modified, walSize: walSize, walModified: walModified))
            }
        }
        return (files.sorted { $0.modified < $1.modified }, observed, missing, issues)
    }

    private func loadConversationProjects() -> [String: String] {
        var workspaceByID: [String: String] = [:]
        var parentByID: [String: String] = [:]
        for dbURL in summaryDatabases {
            // Resolve the folder only and keep the leaf as given, so the lstat here and the opener's
            // lstat/NOFOLLOW checks see a symlinked leaf. (`standardizedFileURL` alone resolves
            // symlinks, the leaf included, whenever the path contains `..`.)
            let leaf = dbURL.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
                .appendingPathComponent(dbURL.lastPathComponent)
            guard let values = try? leaf.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  values.isSymbolicLink != true, values.isRegularFile == true,
                  let db = Self.openSQLiteReadOnly(leaf) else { continue }
            defer { sqlite3_close(db) }
            guard sqliteTableExists("conversation_summaries", in: db) else { continue }
            var stmt: OpaquePointer?
            let sql = "SELECT conversation_id, workspace_uris, parent_conversation_id FROM conversation_summaries"
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { continue }
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let cidPtr = sqlite3_column_text(stmt, 0) else { continue }
                let cid = String(cString: cidPtr)
                if let wsPtr = sqlite3_column_text(stmt, 1) {
                    let rawWS = String(cString: wsPtr)
                    if let project = workspaceProject(fromWorkspaceURIs: rawWS) { workspaceByID[cid] = project }
                }
                if let pidPtr = sqlite3_column_text(stmt, 2) {
                    let pid = String(cString: pidPtr)
                    if !pid.isEmpty { parentByID[cid] = pid }
                }
            }
        }
        // Inherit workspace from parent conversation when child subagent omits its own URI.
        var resolvedProjects = workspaceByID
        for cid in parentByID.keys where resolvedProjects[cid] == nil {
            var current = parentByID[cid]
            var visited = Set<String>([cid])
            for _ in 0..<5 {
                guard let parent = current, visited.insert(parent).inserted else { break }
                if let project = workspaceByID[parent] { resolvedProjects[cid] = project; break }
                current = parentByID[parent]
            }
        }
        return resolvedProjects
    }

    private func workspaceProject(fromWorkspaceURIs raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("["),
           let data = trimmed.data(using: .utf8),
           let list = try? JSONSerialization.jsonObject(with: data) as? [String],
           let first = list.first {
            return workspaceProject(fromURIString: first)
        }
        return workspaceProject(fromURIString: trimmed)
    }

    private func workspaceProject(fromURIString value: String) -> String? {
        let path: String
        if let url = URL(string: value), url.isFileURL {
            path = url.path
        } else {
            path = value
        }
        return projectName(cwd: path)
    }

    // MARK: - SQLite Extraction

    private struct ExtractedEvent {
        let date: Date?
        let dedupKey: String
        let modelEnumInt: Int?
        let modelEnumString: String?
        let responseModel: String?
        let modelDisplayName: String?
        let counts: TokenCounts
    }

    private func readConversationDB(_ url: URL) -> (events: [ExtractedEvent], enums: [Int: String])? {
        guard let db = Self.openSQLiteReadOnly(url) else { return nil }
        defer { sqlite3_close(db) }

        var msgTimestamp: [String: Date] = [:]
        var execTimestamp: [String: Date] = [:]
        var stepUsages: [(idx: Int, date: Date?, usage: AntigravityProtobuf.ModelUsage)] = []

        if sqliteTableExists("steps", in: db) {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT idx, metadata FROM steps WHERE metadata IS NOT NULL", -1, &stmt, nil) == SQLITE_OK else {
                return nil
            }
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                let idx = Int(sqlite3_column_int64(stmt, 0))
                guard let blob = columnData(stmt, column: 1),
                      let step = AntigravityProtobuf.parseStep(blob) else { continue }
                if let ts = step.timestamp {
                    if let eid = step.executionID, execTimestamp[eid] == nil { execTimestamp[eid] = ts }
                    if let mid = step.modelUsage?.messageID, msgTimestamp[mid] == nil { msgTimestamp[mid] = ts }
                }
                if let usage = step.modelUsage, usage.input > 0 || usage.output > 0 || usage.cacheRead > 0 {
                    stepUsages.append((idx: idx, date: step.timestamp, usage: usage))
                }
            }
        }

        var events: [ExtractedEvent] = []
        var seenGenMessages = Set<String>()
        var enums: [Int: String] = [:]
        let dbKey = url.deletingPathExtension().lastPathComponent

        if sqliteTableExists("gen_metadata", in: db) {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT idx, data FROM gen_metadata ORDER BY idx ASC", -1, &stmt, nil) == SQLITE_OK else {
                return nil
            }
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                let idx = Int(sqlite3_column_int64(stmt, 0))
                guard let blob = columnData(stmt, column: 1),
                      let gen = AntigravityProtobuf.parseGenMetadata(blob) else { continue }
                if let enumInt = gen.modelEnumInt,
                   let canonical = preferredModelID(responseModel: gen.responseModel, displayName: gen.modelDisplayName) {
                    enums[enumInt] = canonical
                }
                guard let usage = gen.usage, usage.input > 0 || usage.output > 0 || usage.cacheRead > 0 else { continue }
                let counts = TokenCounts(input: usage.input, output: usage.output, cacheRead: usage.cacheRead, cacheWrite: 0, requests: 1)
                let mid = usage.messageID
                if let mid { seenGenMessages.insert(mid) }
                let date = mid.flatMap { msgTimestamp[$0] } ?? gen.executionID.flatMap { execTimestamp[$0] }
                let dedup = mid ?? "\(dbKey):gen:\(idx)"
                events.append(ExtractedEvent(
                    date: date, dedupKey: dedup,
                    modelEnumInt: gen.modelEnumInt ?? usage.modelEnumInt,
                    modelEnumString: gen.modelEnumString,
                    responseModel: gen.responseModel,
                    modelDisplayName: gen.modelDisplayName,
                    counts: counts
                ))
            }
        }

        // Capture any completed step with modelUsage whose messageId wasn't in gen_metadata.
        for item in stepUsages {
            let mid = item.usage.messageID
            if let mid, seenGenMessages.contains(mid) { continue }
            let counts = TokenCounts(input: item.usage.input, output: item.usage.output, cacheRead: item.usage.cacheRead, cacheWrite: 0, requests: 1)
            let dedup = mid ?? "\(dbKey):step:\(item.idx)"
            events.append(ExtractedEvent(
                date: item.date, dedupKey: dedup,
                modelEnumInt: item.usage.modelEnumInt, modelEnumString: nil,
                responseModel: nil, modelDisplayName: nil, counts: counts
            ))
        }

        return (events, enums)
    }

    private func preferredModelID(responseModel: String?, displayName: String?) -> String? {
        AntigravityProtobuf.modelName(responseModel) ?? AntigravityProtobuf.modelName(displayName)
    }

    private func resolveModelName(event: ExtractedEvent, learnedEnums: [Int: String], catalog: AntigravityModelCatalog.Store) -> String {
        if let preferred = preferredModelID(responseModel: event.responseModel, displayName: event.modelDisplayName) {
            return preferred
        }
        if let enumStr = event.modelEnumString, let mapped = AntigravityProtobuf.modelName(catalog.enumStrings[enumStr]) {
            return mapped
        }
        if let enumInt = event.modelEnumInt, let mapped = AntigravityProtobuf.modelName(learnedEnums[enumInt]) {
            return mapped
        }
        if let enumStr = AntigravityProtobuf.modelName(event.modelEnumString) { return enumStr }
        if let enumInt = event.modelEnumInt { return "antigravity-model-\(enumInt)" }
        return "antigravity"
    }

    static let maximumRowBytes = 8 * 1_024 * 1_024

    static func openSQLiteReadOnly(_ url: URL) -> OpaquePointer? {
        func canQuery(_ db: OpaquePointer) -> Bool {
            var stmt: OpaquePointer?
            let ok = sqlite3_prepare_v2(db, "SELECT 1 FROM sqlite_master LIMIT 1", -1, &stmt, nil) == SQLITE_OK
            if let stmt { sqlite3_finalize(stmt) }
            return ok
        }
        // SQLITE_OPEN_NOFOLLOW rejects a symlink in any path component (e.g. /var -> /private/var),
        // so canonicalize the parent directory only and append the leaf unresolved. The leaf must be
        // a regular file; if it is swapped for a symlink after lstat, NOFOLLOW still refuses it.
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              let canonicalParent = realpath(url.deletingLastPathComponent().path, nil) else { return nil }
        let parent = String(cString: canonicalParent)
        free(canonicalParent)
        let path = (parent as NSString).appendingPathComponent(url.lastPathComponent)
        var db: OpaquePointer?
        if sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK, let db {
            sqlite3_busy_timeout(db, 200)
            if canQuery(db) { return db }
            sqlite3_close(db)
        } else if let db {
            sqlite3_close(db)
        }
        // Fallback for WAL-mode or read-only directories where SQLite cannot open/create a -shm file in ro mode.
        var escaped = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        if !escaped.hasPrefix("/") { escaped = "/" + escaped }
        let uri = "file:\(escaped)?mode=ro&immutable=1"
        var immutableDB: OpaquePointer?
        if sqlite3_open_v2(uri, &immutableDB, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK, let immutableDB {
            if canQuery(immutableDB) { return immutableDB }
            sqlite3_close(immutableDB)
        } else if let immutableDB {
            sqlite3_close(immutableDB)
        }
        return nil
    }

    private func sqliteTableExists(_ name: String, in db: OpaquePointer) -> Bool {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT 1 FROM sqlite_master WHERE type='table' AND name=? LIMIT 1", -1, &stmt, nil) == SQLITE_OK else {
            return false
        }
        defer { sqlite3_finalize(stmt) }
        _ = name.withCString { sqlite3_bind_text(stmt, 1, $0, -1, antigravitySQLiteTransient) }
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    private func columnData(_ stmt: OpaquePointer?, column: Int32) -> Data? {
        guard let stmt else { return nil }
        let count = Int(sqlite3_column_bytes(stmt, column))
        // Real rows peak under 1 MiB; a hostile or corrupt blob near SQLite's limit would expand
        // into far more memory once decoded, so oversized rows are skipped.
        guard count > 0, count <= Self.maximumRowBytes, let ptr = sqlite3_column_blob(stmt, column) else { return nil }
        return Data(bytes: ptr, count: count)
    }

    // MARK: - Cache Persistence & Aggregation

    private func trim(_ cache: inout Cache, now: Date) {
        let firstHour = hourKey(now.addingTimeInterval(-ActivityLedger.hourRetention))
        cache.archive.trimHours(before: firstHour, now: now)
        for key in cache.files.keys {
            if !cache.files[key]!.ledger.hours.isEmpty || !cache.files[key]!.ledger.fine.isEmpty {
                cache.files[key]!.ledger.trimHours(before: firstHour, now: now)
            }
        }
    }

    private func combined(_ cache: Cache, now: Date) -> ActivityLedger {
        var result = cache.archive
        for state in cache.files.values { result.merge(state.ledger) }
        let firstHour = hourKey(now.addingTimeInterval(-ActivityLedger.hourRetention))
        result.trimHours(before: firstHour, now: now)
        return result
    }

    private func lockFile(at url: URL) -> Int32? {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = Darwin.open(url.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        if flock(fd, LOCK_EX) == 0 { return fd }
        close(fd)
        return nil
    }

    private func loadCache() -> (cache: Cache, issue: String?, destination: URL?) {
        guard let dir = cacheDirectory else { return (Cache(), nil, nil) }
        let file = dir.appendingPathComponent("activity-antigravity.day-v1.plist")
        guard FileManager.default.fileExists(atPath: file.path) else { return (Cache(), nil, file) }
        guard let data = boundedPlistData(url: file, maximumBytes: 64 * 1_024 * 1_024),
              let decoded = try? ActivityCacheDecoder.decode(Cache.self, from: data) else {
            return (Cache(), "Could not read Antigravity activity cache; preserving existing cache on disk", nil)
        }
        return (decoded, nil, file)
    }

    private func saveCache(_ cache: Cache, destination: URL?) -> Bool {
        guard let destination else { return true }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        guard let data = try? encoder.encode(cache), data.count <= 64 * 1_024 * 1_024 else { return false }
        return writePrivateData(data, to: destination)
    }
}

private func boundedPlistData(url: URL, maximumBytes: Int) -> Data? {
    guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
          values.isSymbolicLink != true,
          values.isRegularFile == true,
          (values.fileSize ?? 0) <= maximumBytes,
          let data = try? Data(contentsOf: url),
          data.count <= maximumBytes else { return nil }
    return data
}

private func writePrivateData(_ data: Data, to url: URL) -> Bool { PrivateFile.write(data, to: url) }

/// Private cache writes with no readable window: the temporary file is created 0600 with
/// O_EXCL|O_NOFOLLOW, synced, then renamed over the destination. rename(2) replaces a symlink at
/// the destination instead of following it, so no chmod or separate link check is needed.
enum PrivateFile {
    static func write(_ data: Data, to url: URL) -> Bool {
        let directory = url.deletingLastPathComponent()
        guard (try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                         attributes: [.posixPermissions: 0o700])) != nil else { return false }
        tightenDirectory(directory)
        let temporary = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { return false }
        var renamed = false
        defer {
            Darwin.close(fd)
            if !renamed { unlink(temporary.path) }
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard (try? handle.write(contentsOf: data)) != nil, fsync(fd) == 0,
              Darwin.rename(temporary.path, url.path) == 0 else { return false }
        renamed = true
        return true
    }

    /// An existing folder keeps the mode it was created with; tighten it when this user owns it.
    static func tightenDirectory(_ directory: URL) {
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == getuid(), info.st_mode & 0o077 != 0 else { return }
        _ = chmod(directory.path, 0o700)
    }
}
