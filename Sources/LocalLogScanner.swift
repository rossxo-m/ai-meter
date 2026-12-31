import Foundation
import Darwin

/// Reads token usage from Claude Code and Codex CLI transcripts on this Mac. Only usage metadata
/// (timestamp, model, token counts, message IDs) is kept; message text is never stored.
/// Each file is read once and then only from where the last scan stopped.
final class LocalLogScanner {
    enum Source: String { case claude, codex, antigravity }

    struct ScanResult {
        let ledger: ActivityLedger
        let coverage: String?
        var issues: [String] = []
        /// Usage-stream bytes parsed, excluding small checkpoint samples.
        var bytesRead: Int64 = 0
        var coverageEvidence: ActivityCoverage? = nil
        /// False when an unreadable/unsupported original prevents a full retained-set claim.
        var authoritativeDayHistory = true
    }

    struct FileState: Codable {
        var offset: Int64 = 0
        /// A small checkpoint of consumed bytes detects replacements even when the new file is larger.
        var checkpoint: UInt64?
        var fileID: UInt64?
        var ledger = ActivityLedger()
        /// Codex `token_count` deltas, used only for older logs without per-response records.
        var fallback = ActivityLedger()
        var usesRecords = false
        var model: String?
        var project: String?
        var lastTotal: Int64?
        /// The latest counted `token_count`, so a first record for the same response is not added again.
        var lastCount: TokenCounts?
        var lastCountAt: Date?
        /// IDs credited to this file, so a truncated transcript may safely count them again.
        var seen: Set<UInt64>?
        /// True only after reading from byte zero or reconciling the entire cached prefix.
        var seenComplete: Bool? = true
        var skippedUsageLines: Int?
        var skippedOtherLines: Int?
        var suppressUnidentified: Bool?
        var requiresReplay: Bool?

        var contribution: ActivityLedger { usesRecords || fallback.isEmpty ? ledger : fallback }
    }

    struct Cache: Codable {
        /// v9 replays retained transcripts to recover model/project time dimensions.
        static let version = 9
        var version = Cache.version
        /// Storage evolution never requests parser replay.
        var dayStorageVersion: Int? = 1
        var legacySourceHash: UInt64?
        var legacySourceModified: Date?
        var legacySourceSize: Int?
        var overlappingLegacy: ActivityLedger?
        /// An owned unresolved prefix remains subtractable after new recorded appends.
        var dayRecoveryPrefixes: [String: FileState]?
        var files: [String: FileState] = [:]
        /// Activity from files that have since been deleted (Claude Code removes transcripts after
        /// 30 days by default), so history outlives the logs.
        var archive = ActivityLedger()
        /// Stable hashes of Claude message and request IDs; resumed sessions repeat earlier messages.
        var seen: Set<UInt64> = []
        /// Decode-only marker from the old wall-clock migration; v8 replays retained logs.
        var legacyBucketsUntil: Date?
        /// Optional so caches written before root tracking still decode. Root paths stay hashed.
        var observedRoots: Set<UInt64>?
        /// Reserved file names prevent a deleted Codex transcript from being counted twice.
        var archivedFiles: Set<String>?
        var archivedSkippedUsageLines: Int?
        var unresolvedHistory: Bool?
        var archivedCursors: [String: FileState]?
        var coverageSince: Date?
        var coverageThrough: Date?
        /// Interval evidence is independent of warnings about older retained history.
        var coverageEvidence: ActivityCoverage?
        /// The last fully enumerated/consumed checkpoint. An unknown bad line can
        /// prevent extending through that scan, but cannot poison all later scans.
        var coverageCheckpointAt: Date?

        var containsPublicAccounting: Bool {
            let states = Array(files.values) + Array((archivedCursors ?? [:]).values) + Array((dayRecoveryPrefixes ?? [:]).values)
            let ledgers = [archive] + (overlappingLegacy.map { [$0] } ?? []) + states.flatMap { [$0.ledger, $0.fallback] }
            return ledgers.contains { $0.tokenAccountingBasis != nil || $0.accountingRawEvidence != nil }
        }
    }

    private static let maxLineBytes = 8 * 1_024 * 1_024
    private static let maxCacheBytes = 64 * 1_024 * 1_024

    let source: Source
    let roots: [URL]
    let cacheURL: URL?
    let horizon: TimeInterval
    private var dayContext = ActivityDayContext.current
    private var migrationSource: (url: URL, bytes: Data)?
    private var recoveryBudget: Int64 = 0
    private var recoveryReadBytes: Int64 = 0
    /// Usage before this offset of the file being read is a fork's copy of its parent's usage.
    private var copiedThrough: Int64 = 0
    private var cacheTooLarge = false
    private var codexReplaced = false
    /// Transcripts are stamped as each line is written, so lines appended while a scan runs postdate
    /// its start. The same allowance as on Windows.
    private static let futureSkew: TimeInterval = 300
    /// Codex writes both events of one response together.
    private static let sameResponse: TimeInterval = 60
    /// Encoding a cache that was too large is repeated at most this often.
    private static let tooLargeRetry: TimeInterval = 3_600

    /// Caches over the size limit, kept by this process so their logs are not read again every scan.
    private final class HeldCaches: @unchecked Sendable {
        struct Held {
            let cache: Cache
            let destination: URL?
            let migration: (url: URL, bytes: Data)?
            let retryAt: Date
        }
        private let lock = NSLock()
        private var byPath: [String: Held] = [:]
        func take(_ path: String) -> Held? { lock.lock(); defer { lock.unlock() }; return byPath.removeValue(forKey: path) }
        func keep(_ held: Held, at path: String) { lock.lock(); defer { lock.unlock() }; byPath[path] = held }
    }
    private static let heldCaches = HeldCaches()
    var recoveryProgress: ((Int64) -> Void)?
    /// Explicit recovery is bounded per invocation; normal scans never replay for day metadata.
    func recoverDays(maximumBytes: Int64 = 32 * 1_024 * 1_024, now: Date = Date()) -> ScanResult {
        recoveryBudget = max(0, maximumBytes)
        recoveryReadBytes = 0
        defer { recoveryBudget = 0 }
        return scanResult(now: now)
    }
    #if METER_TESTS
    var beforeReadingSnapshot: (() -> Void)?
    var beforePublishingDayCache: (() -> Void)?
    var dayContextForTests: ActivityDayContext?
    var afterValidatingSnapshot: ((URL) -> Void)?
    private(set) var checkpointReadCount = 0
    static var maxSavedBytesForTests: Int?
    static func forgetHeldCacheForTests(_ url: URL) { _ = heldCaches.take(url.path) }
    #endif

    init(source: Source, roots: [URL]? = nil, cacheURL: URL? = LocalLogScanner.defaultCacheURL,
         horizon: TimeInterval = 400 * 86_400) {
        self.source = source
        self.roots = roots ?? Self.defaultRoots(source)
        self.cacheURL = cacheURL?.appendingPathComponent("activity-\(source.rawValue).plist")
        self.horizon = horizon
    }

    static var defaultCacheURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("AI Meter")
    }

    static func defaultRoots(_ source: Source) -> [URL] {
        switch source {
        case .claude:
            let home = FileManager.default.homeDirectoryForCurrentUser
            return claudeRoots(home: home,
                               default: ClaudeLogin.defaultLogin.directory,
                               configured: UserDefaults.standard.stringArray(forKey: "claudeConfigDirs") ?? [],
                               desktopSessions: home.appendingPathComponent(
                                   "Library/Application Support/Claude/local-agent-mode-sessions"))
        case .codex:
            return codexRoots(default: CodexHomes.defaultHome, extra: CodexHomes.extra())
        case .antigravity:
            return AntigravityLogScanner.defaultRoots()
        }
    }

    /// Resolve and deduplicate Codex session folders while keeping default roots first,
    /// so symlinked multi-account folders sharing `~/.codex/{sessions,archived_sessions}` never
    /// double-read or pass symlink root URLs to `FileManager.enumerator` (`ENOTDIR`).
    static func codexRoots(default home: URL, extra: [URL]) -> [URL] {
        let manager = FileManager.default
        let primary = [home.appendingPathComponent("sessions"), home.appendingPathComponent("archived_sessions")]
        func resolved(_ url: URL) -> URL { url.standardizedFileURL.resolvingSymlinksInPath() }
        var roots: [URL] = []
        var seen = Set<String>()
        for folder in primary {
            let target = resolved(folder)
            var isDirectory: ObjCBool = false
            let chosen = manager.fileExists(atPath: target.path, isDirectory: &isDirectory) && isDirectory.boolValue ? target : folder
            if seen.insert(target.path).inserted { roots.append(chosen) }
        }
        for folder in extra.flatMap({ [$0.appendingPathComponent("sessions"), $0.appendingPathComponent("archived_sessions")] }) {
            let target = resolved(folder)
            var isDirectory: ObjCBool = false
            guard manager.fileExists(atPath: target.path, isDirectory: &isDirectory), isDirectory.boolValue,
                  seen.insert(target.path).inserted else { continue }
            roots.append(target)
        }
        return roots
    }

    /// Transcript discovery is independent of sign-in state and account deduplication.
    /// Inspect only immediate conventional profiles and explicitly configured directories.
    static func claudeRoots(home: URL, default directory: URL, configured: [String], desktopSessions: URL? = nil) -> [URL] {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: home.path)) ?? [])
            .filter { $0.lowercased().hasPrefix(".claude-") }.sorted()
        var folders = [home.appendingPathComponent(".claude")] + names.map { home.appendingPathComponent($0) }
        folders += configured.compactMap { value in
            let path = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !path.isEmpty else { return nil }
            if path == "~" { return home }
            if path.hasPrefix("~/") { return home.appendingPathComponent(String(path.dropFirst(2))) }
            return URL(fileURLWithPath: path)
        }
        if let desktopSessions { folders += desktopAgentFolders(desktopSessions) }
        return claudeRoots(default: directory, others: folders)
    }

    /// Claude Desktop's local agent mode gives each session its own Claude Code config folder:
    /// `local-agent-mode-sessions/<id>/<id>/[agent/]local_<id>/.claude`. Those transcripts are not
    /// copied to `~/.claude`. Links are not followed; the search stops at each `.claude` folder.
    static func desktopAgentFolders(_ sessions: URL, maxDepth: Int = 6) -> [URL] {
        // Paths are built from `sessions` as given (an enumerator may respell /var as /private/var),
        // since roots double as cache keys.
        let manager = FileManager.default
        func isRealDirectory(_ url: URL) -> Bool {
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            return values?.isDirectory == true && values?.isSymbolicLink != true
        }
        var found: [URL] = []
        var pending = [(sessions, 0)]
        while let (folder, depth) = pending.popLast() {
            guard depth < maxDepth, let names = try? manager.contentsOfDirectory(atPath: folder.path) else { continue }
            for name in names {
                let child = folder.appendingPathComponent(name, isDirectory: true)
                guard isRealDirectory(child) else { continue }
                if name == ".claude" {
                    if isRealDirectory(child.appendingPathComponent("projects", isDirectory: true)) { found.append(child) }
                } else {
                    pending.append((child, depth + 1))
                }
            }
        }
        return found.sorted { $0.path < $1.path }
    }

    /// Preserve the default spelling for existing cache keys and missing-root diagnostics.
    /// Additional profiles need a projects directory; only canonical paths are deduplicated.
    static func claudeRoots(default directory: URL, others: [URL]) -> [URL] {
        let first = directory.appendingPathComponent("projects")
        var roots = [first]
        func canonical(_ url: URL) -> String { url.standardizedFileURL.resolvingSymlinksInPath().path }
        var known = Set([canonical(first)])
        for folder in others {
            let projects = folder.appendingPathComponent("projects")
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: projects.path, isDirectory: &isDirectory), isDirectory.boolValue,
                  known.insert(canonical(projects)).inserted else { continue }
            roots.append(projects)
        }
        return roots
    }

    func scan(now: Date = Date()) -> ActivityLedger { scanResult(now: now).ledger }

    func scanResult(now: Date = Date()) -> ScanResult {
        if source == .antigravity {
            #if METER_TESTS
            let context = dayContextForTests ?? .current
            #else
            let context = ActivityDayContext.current
            #endif
            return AntigravityLogScanner(
                roots: roots,
                cacheURL: cacheURL?.deletingLastPathComponent(),
                horizon: horizon,
                dayContext: context
            ).scanResult(now: now)
        }
        let raw = scanRawResult(now: now)
        guard source == .codex else { return raw }
        let projected = raw.authoritativeDayHistory ? raw.ledger.codexAccountingProjection() : raw.ledger.unknownCodexAccounting()
        var issues = raw.issues
        if projected.tokenAccountingBasis == "codex-accounting-unknown" {
            issues.append("Codex accounting is inconsistent; original observations are retained separately")
        } else if projected.accountingDetailUnavailable == true {
            issues.append("Codex cache-write duplication corrected; project and time detail is unknown because retained write allocation is unavailable")
        }
        var evidence = raw.coverageEvidence
        if projected.accountingDetailUnavailable == true {
            evidence?.status = "partial"; evidence?.reason = issues.last
            evidence?.hourly = nil; evidence?.fine = nil
            evidence?.hourlyIntervals = []; evidence?.fineIntervals = []
            if projected.tokenAccountingBasis == "codex-accounting-unknown" { evidence?.daily = nil; evidence?.dailyIntervals = [] }
        }
        return ScanResult(ledger: projected, coverage: issues.first, issues: issues,
                          bytesRead: raw.bytesRead, coverageEvidence: evidence,
                          authoritativeDayHistory: raw.authoritativeDayHistory)
    }

    private func scanRawResult(now: Date) -> ScanResult {
        #if METER_TESTS
        checkpointReadCount = 0
        #endif
        dayContext = ActivityDayContext.current
        #if METER_TESTS
        dayContext = dayContextForTests ?? dayContext
        #endif
        guard let lock = lockCache() else {
            let retained = loadCache().cache
            let issue = "Activity cache is busy or cannot be opened for writing; prior observations are retained"
            return ScanResult(ledger: combined(retained, now: now), coverage: issue, issues: [issue], authoritativeDayHistory: false)
        }
        defer { if lock >= 0 { flock(lock, LOCK_UN); Darwin.close(lock) } }
        cacheTooLarge = false
        codexReplaced = false
        let heldPath = dayCacheURL?.path
        let held = heldPath.flatMap { Self.heldCaches.take($0) }
        let loaded: (cache: Cache, issue: String?, destination: URL?)
        if let held {
            loaded = (held.cache, nil, held.destination)
            migrationSource = held.migration
        } else { loaded = loadCache() }
        var cache = loaded.cache
        if source == .codex && cache.containsPublicAccounting {
            let issue = "Codex cache accounting basis is unsupported; original cache is preserved without appending"
            return ScanResult(ledger: combined(cache, now: now), coverage: issue, issues: [issue], authoritativeDayHistory: false)
        }
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        var files: [(url: URL, size: Int64, modified: Date)] = []
        var issues: [String] = loaded.issue.map { [$0] } ?? []
        var availableRoots = Set<UInt64>()
        var missingRoots = Set<UInt64>()
        for root in roots {
            let rootID = stableHash(root.standardizedFileURL.path)
            guard FileManager.default.fileExists(atPath: root.path) else {
                missingRoots.insert(rootID)
                continue
            }
            guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys,
                                                                   options: [.skipsHiddenFiles], errorHandler: { _, _ in
                                                                       issues.append("Unreadable log directory")
                                                                       return false
                                                                   }) else {
                issues.append("Unreadable log directory")
                continue
            }
            availableRoots.insert(rootID)
            for case let url as URL in enumerator where url.pathExtension == "jsonl" {
                guard let values = try? url.resourceValues(forKeys: Set(keys)) else {
                    issues.append("Unreadable log metadata")
                    continue
                }
                guard values.isRegularFile == true,
                      let modified = values.contentModificationDate, now.timeIntervalSince(modified) <= horizon else { continue }
                files.append((url, Int64(values.fileSize ?? 0), modified))
            }
        }
        if availableRoots.isEmpty { issues.append("No local log directory available") }
        let discovered = Set(files.map { cacheKey($0.url) })
        var observedRoots = cache.observedRoots ?? []
        // Old caches cannot identify which root supplied a missing file. Treat a missing root as
        // previously seen only when a cached file is also absent, preserving history safely.
        if cache.observedRoots == nil && cache.files.keys.contains(where: { !discovered.contains($0) }) {
            observedRoots.formUnion(missingRoots)
        }
        if !observedRoots.isDisjoint(with: missingRoots) {
            issues.append("Missing log directory previously observed")
        }
        observedRoots.formUnion(availableRoots)
        cache.observedRoots = observedRoots
        // Paths break timestamp ties, making a rebuild independent of directory enumeration order.
        files.sort { ($0.modified, $0.url.path) < ($1.modified, $1.url.path) }
        let quarantined = archivedPrefixProblems(files: files, cache: cache)
        let replayFiles = files.filter { quarantined[$0.url.path] == nil }
        var snapshots: [String: FileSnapshot] = [:]
        for file in replayFiles { snapshots[file.url.path] = snapshot(file.url, through: file.size) }
        if recoveryBudget > 0 {
            var bytesRead: Int64 = 0
            if cache.version == Cache.version {
                recoverOwnedDays(files: replayFiles, cache: &cache, now: now, bytesRead: &bytesRead, issues: &issues)
            } else { issues.append("Parser migration must finish before explicit day reconstruction") }
            if !saveCache(cache, destination: loaded.destination) {
                issues.append("Could not save reconstructed history; prior durable cache is preserved")
                hold(cache, at: heldPath, destination: loaded.destination, previous: held, now: now)
            }
            return ScanResult(ledger: combined(cache, now: now), coverage: issues.first, issues: issues,
                              bytesRead: bytesRead, coverageEvidence: cache.coverageEvidence, authoritativeDayHistory: loaded.issue == nil)
        }
        let needsReplay = cache.version < Cache.version || replayFiles.contains { cache.files[cacheKey($0.url)]?.requiresReplay == true } || (source == .claude && replayFiles.contains {
            guard let state = cache.files[cacheKey($0.url)], $0.size > 0 else { return false }
            return changed($0.url, size: $0.size, state: state, snapshot: snapshots[$0.url.path])
        })
        var original: Cache? = cache
        #if METER_TESTS
        beforeReadingSnapshot?()
        #endif
        var bytesRead: Int64 = 0
        var stable = true
        var newlySkippedUsage = false
        if needsReplay {
            stable = prepareReplay(files: replayFiles, cache: &cache, now: now, bytesRead: &bytesRead, issues: &issues)
        }
        var present = Set<String>()
        for file in files where stable {
            let key = cacheKey(file.url)
            present.insert(key)
            if let issue = quarantined[file.url.path] {
                issues.append(issue)
                continue
            }
            let entry = snapshot(file.url, through: file.size)
            guard let captured = snapshots[file.url.path], captured.id == entry.id,
                  captured.checkpoint == entry.checkpoint else {
                issues.append("Log changed during scan; recovery will retry")
                stable = false
                break
            }
            #if METER_TESTS
            afterValidatingSnapshot?(file.url)
            #endif
            // Archived contributions remain in archive. A matching retained cursor resumes only
            // new bytes; legacy tombstones without a cursor cannot safely distinguish duplicates.
            var state = cache.files[key] ?? FileState()
            if var cursor = cache.archivedCursors?[key] {
                guard file.size >= cursor.offset, cursor.checkpoint == checkpoint(file.url, through: cursor.offset) else {
                    issues.append("Archived log prefix changed; prior history is preserved")
                    stable = false
                    break
                }
                cursor.requiresReplay = nil
                cache.archivedCursors?[key] = cursor
                // The prefix still lives in archive after reactivation. Keep its cursor so
                // later replacements rebuild only the active suffix, never the archived prefix.
                if cache.files[key] == nil || changed(file.url, size: file.size, state: state) {
                    cursor.fileID = fileID(file.url)
                    state = cursor
                }
                cache.archivedFiles?.remove(key)
            } else if cache.archivedFiles?.contains(key) == true {
                issues.append("Restored archived log has no matching cursor; prior history is preserved")
                stable = false
                break
            }
            if file.size == 0 && state.offset > 0 {
                issues.append("Temporarily empty log file")
                if needsReplay { stable = false }
                continue
            }
            let observedID = entry.id
            if state.offset > 0 && prefixCheckpoint(file.url, through: min(file.size, state.offset), snapshot: entry) == nil {
                issues.append("Unreadable log checkpoint")
                stable = false
                break
            }
            if changed(file.url, size: file.size, state: state, snapshot: entry) {
                if source == .codex { codexReplaced = true }
                preserveUnowned(state, in: &cache)
                cache.dayRecoveryPrefixes?[key] = nil
                if state.seenComplete == true { cache.seen.subtract(state.seen ?? []) }
                state = FileState()
            }
            if file.size > state.offset {
                if cache.dayRecoveryPrefixes?[key] == nil, state.offset > 0,
                   state.contribution.hasUnresolvedDays, state.ledger.dayBuckets.isEmpty, state.fallback.dayBuckets.isEmpty,
                   state.seenComplete == true, cache.archivedCursors?[key] == nil {
                    if cache.dayRecoveryPrefixes == nil { cache.dayRecoveryPrefixes = [:] }
                    cache.dayRecoveryPrefixes?[key] = state
                }
                // Until a log has usage of its own it can still be inside the copy a fork starts with.
                if source == .codex, state.ledger.isEmpty, state.fallback.isEmpty {
                    guard let copied = copiedPrefix(file.url, size: file.size, files: files, cache: cache) else {
                        issues.append("Unreadable log file")
                        stable = false
                        break
                    }
                    copiedThrough = copied
                }
                // Logs saved by a version that did not keep the last token count.
                if source == .codex, !state.usesRecords, !state.fallback.isEmpty, state.lastCount == nil,
                   let last = lastTokenCount(file.url, before: state.offset) {
                    state.lastCount = last.counts
                    state.lastCountAt = last.at
                }
                let readResult = read(file.url, through: file.size, into: &state, seen: &cache.seen, now: now)
                copiedThrough = 0
                bytesRead += readResult.bytes
                if !readResult.complete { issues.append("Unreadable log file"); stable = false; break }
                if readResult.oversizedTail { issues.append("Oversized unfinished log line") }
                if readResult.deferredUsage { issues.append("Usage timestamp is ahead of scan time; retry pending") }
                newlySkippedUsage = newlySkippedUsage || readResult.skippedUsageLines > 0
            }
            // Appends beyond the captured size are intentionally left for the next scan.
            let after = snapshot(file.url, through: file.size)
            guard after.id == observedID, entry.checkpoint == after.checkpoint else {
                issues.append("Log changed during scan; recovery will retry")
                stable = false
                break
            }
            state.checkpoint = prefixCheckpoint(file.url, through: state.offset, snapshot: after)
            state.fileID = observedID
            cache.files[key] = state
        }
        if !stable, let rollback = original { cache = rollback }
        original = nil
        // Missing/unreadable roots do not establish that a transcript was deleted.
        if stable && issues.isEmpty {
            for (key, state) in cache.files where !present.contains(key) {
                cache.archive.merge(state.contribution)
                cache.dayRecoveryPrefixes?[key] = nil
                cache.archivedSkippedUsageLines = (cache.archivedSkippedUsageLines ?? 0) + (state.skippedUsageLines ?? 0)
                if source == .codex {
                    cache.archivedFiles = (cache.archivedFiles ?? []).union([key])
                    var cursor = state
                    cursor.ledger = ActivityLedger()
                    cursor.fallback = ActivityLedger()
                    cursor.skippedUsageLines = 0
                    cursor.requiresReplay = nil
                    if cache.archivedCursors == nil { cache.archivedCursors = [:] }
                    cache.archivedCursors?[key] = cursor
                }
            }
            cache.files = cache.files.filter { present.contains($0.key) }
        }
        if stable { cache.version = Cache.version }
        trim(&cache, now: now)
        let ledger = combined(cache, now: now)
        let scanCompleted = stable && issues.isEmpty
        let oldInterval = cache.coverageSince.flatMap { since in cache.coverageThrough.map {
            ActivityCoverageInterval(since: since, through: $0)
        } }
        var evidence = cache.coverageEvidence ?? ActivityCoverage(status: "complete",
            daily: oldInterval, hourly: oldInterval, fine: oldInterval)
        let checkpoint = cache.coverageEvidence == nil ? oldInterval?.through : cache.coverageCheckpointAt
        let holes = Self.timeDetailHoles(ledger.dated(context: dayContext), dayContext: dayContext, now: now)
        if scanCompleted && !newlySkippedUsage {
            evidence.recordScan(at: now, after: checkpoint,
                                dailyRetention: horizon, hourlyHoles: holes.hourly, fineHoles: holes.fine)
        } else {
            evidence.trimIntervals(at: now, dailyRetention: horizon, hourlyHoles: holes.hourly, fineHoles: holes.fine)
        }
        // Never use a failed enumeration/read as a zero-usage checkpoint. A consumed
        // malformed line has an unknown event time; only later clean scans qualify.
        cache.coverageCheckpointAt = scanCompleted ? now : nil
        let skipped = cache.files.values.reduce(cache.archivedSkippedUsageLines ?? 0) { $0 + ($1.skippedUsageLines ?? 0) }
        if skipped > 0 { issues.append("\(skipped) usage log line(s) skipped; retained history is incomplete") }
        if cache.overlappingLegacy != nil { issues.append("An older app advanced its separate cache; potentially overlapping history is retained separately") }
        if ledger.hasUnresolvedDays { issues.append("Retained day labels have unresolved calendar/timezone provenance") }
        if cache.unresolvedHistory == true { issues.append("Legacy history preserved; retained log ownership could not be fully reconciled") }
        if !holes.hourly.isEmpty || !holes.fine.isEmpty {
            issues.append("Retained history has incomplete recent time detail; daily totals are preserved")
        }
        evidence.status = issues.isEmpty ? "complete" : "partial"
        evidence.reason = issues.first
        cache.coverageEvidence = evidence
        cache.coverageSince = evidence.dailyIntervals?.last?.since
        cache.coverageThrough = evidence.dailyIntervals?.last?.through
        let waiting = held.map { $0.retryAt > now && $0.retryAt.timeIntervalSince(now) <= Self.tooLargeRetry } ?? false
        let saved = stable && !waiting && saveCache(cache, destination: loaded.destination)
        if stable && !saved { issues.append("Could not save activity cache (64 MiB capacity limit or write failure); prior saved history is preserved") }
        if !saved { hold(cache, at: heldPath, destination: loaded.destination, previous: held, now: now) }
        // A replaced Codex log is counted again from its start, so an older note no longer applies.
        if codexReplaced, let url = dayCacheURL?.deletingPathExtension().appendingPathExtension("unsaved.json") {
            try? FileManager.default.removeItem(at: url)
        }
        let missing = checkUnsaved(ledger, held: held != nil || cacheTooLarge, saved: saved)
        if missing > 0 && saved {
            issues.append("\(missing) usage message(s) could not be saved before a restart and their logs are gone; retained history is incomplete")
        }
        evidence.status = issues.isEmpty ? "complete" : "partial"
        evidence.reason = issues.first
        return ScanResult(ledger: ledger, coverage: issues.first, issues: Array(Set(issues)).sorted(), bytesRead: bytesRead,
                          coverageEvidence: evidence, authoritativeDayHistory: loaded.issue == nil)
    }

    /// Keeps a cache that is newer than the saved file. Another kind of failed write keeps only what
    /// was already held, and is tried again by the next scan as before.
    private func hold(_ cache: Cache, at path: String?, destination: URL?, previous: HeldCaches.Held?, now: Date) {
        guard let path, cacheTooLarge || previous != nil else { return }
        let retryAt = cacheTooLarge ? now.addingTimeInterval(Self.tooLargeRetry) : previous?.retryAt ?? now
        Self.heldCaches.keep(.init(cache: cache, destination: destination, migration: migrationSource, retryAt: retryAt), at: path)
    }

    /// Messages counted per day while the cache could not be saved. After a restart, logs that are
    /// gone by then leave fewer messages than this, which would otherwise look like complete history.
    private struct UnsavedCounts: Codable, Equatable {
        var zone: String
        var requests: [String: Int]

        /// Another time zone moves messages between days, so then only the sum can be compared.
        func missing(from other: UnsavedCounts) -> Int {
            guard zone == other.zone else {
                return max(0, requests.values.reduce(0, +) - other.requests.values.reduce(0, +))
            }
            return requests.reduce(0) { $0 + max(0, $1.value - (other.requests[$1.key] ?? 0)) }
        }
    }

    /// Notes what only memory holds, and returns how many messages an earlier run held that are not
    /// in this scan. The note is removed once a saved cache contains all of them.
    private func checkUnsaved(_ ledger: ActivityLedger, held: Bool, saved: Bool) -> Int {
        guard let url = dayCacheURL?.deletingPathExtension().appendingPathExtension("unsaved.json") else { return 0 }
        let known = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(UnsavedCounts.self, from: $0) }
        guard known != nil || (held && !saved) else { return 0 }
        let current = UnsavedCounts(zone: dayContext.calendar.timeZone.identifier,
                                    requests: ledger.days.mapValues { $0.values.reduce(0) { $0 + $1.requests } })
        let missing = known?.missing(from: current) ?? 0
        if held && !saved {
            var next = known ?? current
            if next.zone == current.zone {
                next.requests.merge(current.requests) { max($0, $1) }
            } else if current.requests.values.reduce(0, +) >= next.requests.values.reduce(0, +) {
                next = current
            }
            if next != known { try? JSONEncoder().encode(next).write(to: url, options: .atomic) }
        } else if saved && missing == 0 {
            try? FileManager.default.removeItem(at: url)
        }
        return missing
    }

    /// A permanently replaced archived prefix is isolated before replay. Its cached contribution
    /// stays intact while unrelated files advance; a later matching prefix can resume normally.
    private func archivedPrefixProblems(files: [(url: URL, size: Int64, modified: Date)], cache: Cache) -> [String: String] {
        var problems: [String: String] = [:]
        for file in files {
            let key = cacheKey(file.url)
            if let cursor = cache.archivedCursors?[key] {
                if file.size < cursor.offset || cursor.checkpoint != checkpoint(file.url, through: cursor.offset) {
                    problems[file.url.path] = "Archived log prefix changed; prior history is preserved"
                }
            } else if cache.archivedFiles?.contains(key) == true {
                problems[file.url.path] = "Restored archived log has no matching cursor; prior history is preserved"
            }
        }
        return problems
    }

    /// Observations are local to one scan phase. Never reuse a hash for a different prefix:
    /// its middle/end samples depend on the offset, even when the file has only appended.
    private struct FileSnapshot {
        let offset: Int64
        let id: UInt64?
        let checkpoint: UInt64?
    }

    private func snapshot(_ url: URL, through offset: Int64) -> FileSnapshot {
        FileSnapshot(offset: offset, id: fileID(url), checkpoint: checkpoint(url, through: offset))
    }

    private func prefixCheckpoint(_ url: URL, through offset: Int64, snapshot: FileSnapshot?) -> UInt64? {
        if let snapshot, snapshot.offset == offset { return snapshot.checkpoint }
        return checkpoint(url, through: offset)
    }

    private func changed(_ url: URL, size: Int64, state: FileState, snapshot: FileSnapshot? = nil) -> Bool {
        if size < state.offset { return true }
        let observedID: UInt64?
        if let snapshot { observedID = snapshot.id }
        else { observedID = fileID(url) }
        if state.fileID != nil && observedID.map({ $0 != state.fileID }) == true { return true }
        return state.checkpoint != nil &&
            prefixCheckpoint(url, through: state.offset, snapshot: snapshot).map { $0 != state.checkpoint } == true
    }

    /// Replay is a transaction: old archive/missing files remain, and a read or replacement race
    /// abandons the entire candidate. Legacy ownership must be reconciled before IDs are released.
    private func prepareReplay(files: [(url: URL, size: Int64, modified: Date)], cache: inout Cache,
                               now: Date, bytesRead: inout Int64, issues: inout [String]) -> Bool {
        if cache.version < Cache.version {
            for key in cache.files.keys { cache.files[key]?.requiresReplay = true }
        }
        if cache.version == 6 {
            cache.archive.hours.removeAll()
            cache.archive.fine.removeAll()
            cache.archive.hourModels.removeAll()
            cache.archive.hourProjects.removeAll()
            cache.archive.fineProjects.removeAll()
            for key in cache.files.keys {
                cache.files[key]?.ledger.hours.removeAll()
                cache.files[key]?.ledger.fine.removeAll()
                cache.files[key]?.fallback.hours.removeAll()
                cache.files[key]?.fallback.fine.removeAll()
                cache.files[key]?.ledger.hourModels.removeAll()
                cache.files[key]?.ledger.hourProjects.removeAll()
                cache.files[key]?.ledger.fineProjects.removeAll()
                cache.files[key]?.fallback.hourModels.removeAll()
                cache.files[key]?.fallback.hourProjects.removeAll()
                cache.files[key]?.fallback.fineProjects.removeAll()
            }
        }
        var released = Set<UInt64>()
        for file in files {
            let key = cacheKey(file.url)
            guard let old = cache.files[key] else { continue }
            guard file.size > 0 || old.offset == 0 else {
                issues.append("Temporarily empty log file; recovery will retry")
                return false
            }
            var suppressUnidentified = old.suppressUnidentified == true
            if source == .codex || old.seenComplete == true || old.contribution.isEmpty {
                released.formUnion(old.seen ?? [])
            } else {
                // Old per-file IDs may be absent or incomplete. Parse the original consumed
                // prefix and require its metadata to match the saved contribution exactly.
                var probe = FileState()
                var probeSeen = Set<UInt64>()
                let before = checkpoint(file.url, through: min(file.size, old.offset))
                let result = read(file.url, through: min(file.size, old.offset), into: &probe, seen: &probeSeen, now: now)
                bytesRead += result.bytes
                if result.deferredUsage {
                    issues.append("Usage timestamp is ahead of scan time; retry pending")
                    return false
                }
                guard result.complete, before == checkpoint(file.url, through: min(file.size, old.offset)) else {
                    issues.append("Unreadable or changing legacy log; recovery will retry")
                    return false
                }
                if file.size >= old.offset &&
                    (old.checkpoint == nil || old.checkpoint == before) && sameHistory(probe.contribution, old.contribution) &&
                    (probe.skippedUsageLines ?? 0) == 0 && probeSeen.isSubset(of: cache.seen) {
                    released.formUnion(probeSeen)
                } else {
                    // Ownership cannot be proved. Freeze the saved contribution, retaining
                    // the global IDs, and count only genuinely unseen usage during replay.
                    cache.archive.merge(old.contribution)
                    cache.unresolvedHistory = true
                    suppressUnidentified = true
                    cache.archivedSkippedUsageLines = (cache.archivedSkippedUsageLines ?? 0) + (old.skippedUsageLines ?? 0)
                }
            }
            cache.files.removeValue(forKey: key)
            if suppressUnidentified {
                var fresh = FileState()
                fresh.suppressUnidentified = true
                cache.files[key] = fresh
            }
        }
        // Missing files and archived history retain their global dedup reservation.
        cache.seen.subtract(released)
        cache.legacyBucketsUntil = nil
        return true
    }

    private func sameHistory(_ lhs: ActivityLedger, _ rhs: ActivityLedger) -> Bool {
        lhs.days == rhs.days && lhs.dailyTotalsOnly == rhs.dailyTotalsOnly && lhs.projects == rhs.projects
    }

    private func preserveUnowned(_ state: FileState, in cache: inout Cache) {
        if state.seenComplete != true {
            cache.archive.merge(state.contribution)
            cache.unresolvedHistory = true
        }
    }

    private func trim(_ cache: inout Cache, now: Date) {
        // Saved day labels lack their original calendar/timezone. Preserve their raw
        // evidence; comparing them with today's calendar cannot prove an expiry date.
        let cutoff = hourKey(now.addingTimeInterval(-ActivityLedger.hourRetention))
        cache.archive.trimHours(before: cutoff, now: now)
        for key in cache.files.keys {
            cache.files[key]?.ledger.trimHours(before: cutoff, now: now)
            cache.files[key]?.fallback.trimHours(before: cutoff, now: now)
        }
    }

    private func combined(_ cache: Cache, now: Date) -> ActivityLedger {
        var ledger = cache.archive
        for key in cache.files.keys.sorted() { ledger.merge(cache.files[key]!.contribution) }
        ledger.trimHours(before: hourKey(now.addingTimeInterval(-ActivityLedger.hourRetention)), now: now)
        if let overlapping = cache.overlappingLegacy {
            ledger.overlappingLegacyDays.merge(overlapping.days) { _, new in new }
            ledger.overlappingLegacyProjects.merge(overlapping.projects) { _, new in new }
            ledger.overlappingLegacyTotals.merge(overlapping.dailyTotalsOnly) { _, new in new }
        }
        return ledger
    }

    static func timeDetailHoles(_ ledger: ActivityLedger, dayContext: ActivityDayContext, now: Date) -> (hourly: [ActivityCoverageInterval], fine: [ActivityCoverageInterval]) {
        // Compare full local days only; the first retention day can legitimately be partial.
        let firstDay = dayKey(now.addingTimeInterval(-ActivityLedger.hourRetention + 86_400), calendar: dayContext.calendar)
        var timed: [DayKey: Int64] = [:]
        for (key, tokens) in ledger.hours {
            if let date = fineDate(key + ":00") { timed[dayKey(date, calendar: dayContext.calendar), default: 0] += tokens }
        }
        let fineFirstDay = dayKey(now.addingTimeInterval(-ActivityLedger.fineRetention + 86_400), calendar: dayContext.calendar)
        var fineTimed: [DayKey: Int64] = [:]
        for (key, models) in ledger.fine {
            if let date = fineDate(key) { fineTimed[dayKey(date, calendar: dayContext.calendar), default: 0] += models.values.reduce(0, +) }
        }
        func holes(since first: DayKey, counts: [DayKey: Int64]) -> [ActivityCoverageInterval] {
            Dictionary(grouping: ledger.dayBuckets.values, by: \.label).compactMap { day, buckets in
                guard day >= first, let firstBucket = buckets.first,
                      buckets.reduce(Int64(0), { $0 + $1.total }) > (counts[day] ?? 0) else { return nil }
                return ActivityCoverageInterval(since: firstBucket.start, through: firstBucket.end)
            }
        }
        return (holes(since: firstDay, counts: timed), holes(since: fineFirstDay, counts: fineTimed))
    }

    /// Codex moves finished sessions from `sessions/` to `archived_sessions/` under the same name;
    /// keying by name keeps a move from being read (and counted) twice.
    private func cacheKey(_ url: URL) -> String {
        source == .codex ? url.lastPathComponent : url.path
    }

    private struct ReadResult {
        var complete = true
        var oversizedTail = false
        var deferredUsage = false
        var bytes: Int64 = 0
        var skippedUsageLines = 0
    }

    /// Consume a bounded snapshot. Complete bad lines advance; an unfinished tail or valid
    /// future usage remains at its original boundary. Oversized lines never retain message text.
    private func read(_ url: URL, through limit: Int64, into state: inout FileState,
                      seen: inout Set<UInt64>, now: Date) -> ReadResult {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return ReadResult(complete: false) }
        defer { try? handle.close() }
        do { try handle.seek(toOffset: UInt64(state.offset)) } catch { return ReadResult(complete: false) }
        var result = ReadResult()
        var position = state.offset
        var pending = Data()
        var oversized = false
        var relevant = false
        var markerTail = Data()
        while position < limit {
            let chunk: Data
            do { chunk = try handle.read(upToCount: Int(min(1 << 20, limit - position))) ?? Data() }
            catch { result.complete = false; return result }
            guard !chunk.isEmpty else { result.complete = false; return result }
            result.bytes += Int64(chunk.count)
            if recoveryBudget > 0 {
                let prior = recoveryReadBytes
                recoveryReadBytes += Int64(chunk.count)
                if prior / (16 * 1_024 * 1_024) != recoveryReadBytes / (16 * 1_024 * 1_024) { recoveryProgress?(recoveryReadBytes) }
            }
            var start = chunk.startIndex
            while start < chunk.endIndex {
                let newline = chunk[start...].firstIndex(of: 0x0A)
                if let newline, pending.isEmpty, !oversized, !relevant, markerTail.isEmpty {
                    let segment = chunk[start..<newline]
                    if segment.count > Self.maxLineBytes {
                        if hasMarker(segment) {
                            state.skippedUsageLines = (state.skippedUsageLines ?? 0) + 1
                            result.skippedUsageLines += 1
                        } else {
                            state.skippedOtherLines = (state.skippedOtherLines ?? 0) + 1
                        }
                    } else {
                        switch consume(segment, into: &state, seen: &seen, now: now) {
                        case .accepted: break
                        case .malformed:
                            state.skippedUsageLines = (state.skippedUsageLines ?? 0) + 1
                            result.skippedUsageLines += 1
                        case .deferred:
                            result.deferredUsage = true
                            return result
                        }
                    }
                    position += Int64(newline - start) + 1
                    state.offset = position
                    start = chunk.index(after: newline)
                    continue
                }
                let end = newline ?? chunk.endIndex
                let segment = chunk[start..<end]
                var markerData = markerTail
                markerData.append(segment)
                relevant = relevant || hasMarker(markerData)
                markerTail = Data(markerData.suffix(32))
                if !oversized {
                    if pending.count + segment.count > Self.maxLineBytes { oversized = true; pending.removeAll(keepingCapacity: false) }
                    else { pending.append(segment) }
                }
                position += Int64(end - start)
                if newline != nil {
                    position += 1
                    if oversized {
                        if relevant {
                            state.skippedUsageLines = (state.skippedUsageLines ?? 0) + 1
                            result.skippedUsageLines += 1
                        }
                        else { state.skippedOtherLines = (state.skippedOtherLines ?? 0) + 1 }
                    } else {
                        switch consume(pending, into: &state, seen: &seen, now: now) {
                        case .accepted: break
                        case .malformed:
                            state.skippedUsageLines = (state.skippedUsageLines ?? 0) + 1
                            result.skippedUsageLines += 1
                        case .deferred:
                            // The line has not touched counts, IDs or its cursor. A fresh scan
                            // clock can accept it without replaying the already committed prefix.
                            result.deferredUsage = true
                            return result
                        }
                    }
                    state.offset = position
                    pending.removeAll(keepingCapacity: true)
                    oversized = false
                    relevant = false
                    markerTail.removeAll(keepingCapacity: true)
                }
                start = newline.map { chunk.index(after: $0) } ?? chunk.endIndex
            }
        }
        result.oversizedTail = oversized
        return result
    }

    /// `state.offset` is still the start of this line.
    private func consume(_ line: Data, into state: inout FileState, seen: inout Set<UInt64>, now: Date) -> ProcessResult {
        if state.offset < copiedThrough, let usage = codexUsage(line) {
            // The next event can repeat the inherited total without any new usage.
            if let total = usage.total { state.lastTotal = total }
            return .accepted
        }
        return process(line, into: &state, seen: &seen, now: now)
    }

    private func hasMarker(_ line: Data) -> Bool {
        source == .claude ? line.range(of: Self.claudeMarker) != nil
            : Self.codexMarkers.contains { line.range(of: $0) != nil }
    }

    /// Hash only bounded samples of the already processed region. Append-only writes leave this
    /// checkpoint unchanged; a transcript rewritten at the same path usually changes it.
    private func checkpoint(_ url: URL, through offset: Int64) -> UInt64? {
        #if METER_TESTS
        checkpointReadCount += 1
        #endif
        guard offset > 0, let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for start in [Int64(0), max(0, offset / 2 - 2_048), max(0, offset - 4_096)] {
            do {
                try handle.seek(toOffset: UInt64(start))
                let sample = try handle.read(upToCount: Int(min(4_096, offset - start))) ?? Data()
                guard sample.count == Int(min(4_096, offset - start)) else { return nil }
                for byte in sample { hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3 }
            } catch { return nil }
        }
        return hash
    }

    private func fileID(_ url: URL) -> UInt64? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let number = attributes[.systemFileNumber] as? NSNumber else { return nil }
        return number.uint64Value
    }

    private static let claudeMarker = Data(#""usage""#.utf8)
    private static let codexMarkers = ["token_usage_record", "turn_context", "token_count", "session_meta"].map { Data($0.utf8) }

    enum ProcessResult { case accepted, malformed, deferred }

    @discardableResult
    func process(_ line: Data, into state: inout FileState, seen: inout Set<UInt64>, now: Date = Date()) -> ProcessResult {
        guard hasMarker(line) else { return .accepted }
        switch source {
        case .claude:
            guard line.range(of: Self.claudeMarker) != nil,
                  let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return .malformed }
            guard object["type"] as? String == "assistant" else { return .accepted }
            guard
                  let message = object["message"] as? [String: Any],
                  let usage = message["usage"] as? [String: Any],
                  let model = message["model"] as? String,
                  let time = parseTimestamp(object["timestamp"]), validCounts(usage) else { return .malformed }
            if model.hasPrefix("<") { return .accepted }
            guard time <= now.timeIntervalSince1970 + Self.futureSkew else { return .deferred }
            if let id = message["id"] as? String {
                let hash = stableHash("\(id)|\(object["requestId"] as? String ?? "")")
                guard seen.insert(hash).inserted else { return .accepted }
                if state.seen == nil { state.seen = [] }
                state.seen?.insert(hash)
            } else if state.suppressUnidentified == true { return .malformed }
            let counts = TokenCounts(input: count(usage["input_tokens"]), output: count(usage["output_tokens"]),
                                     cacheRead: count(usage["cache_read_input_tokens"]),
                                     cacheWrite: count(usage["cache_creation_input_tokens"]), requests: 1)
            let date = Date(timeIntervalSince1970: time)
            // A line written during the scan keeps its hourly and 5-minute detail.
            state.ledger.add(date, model: model, counts,
                             now: max(now, date), project: projectName(cwd: object["cwd"] as? String), context: dayContext)
        case .codex:
            guard Self.codexMarkers.contains(where: { line.range(of: $0) != nil }),
                  let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  let payload = object["payload"] as? [String: Any] else { return .malformed }
            let type = object["type"] as? String
            guard ["turn_context", "session_meta", "token_usage_record", "event_msg"].contains(type ?? "") else { return .accepted }
            if type == "event_msg" {
                guard payload["type"] as? String == "token_count" else { return .accepted }
                // A quota-only heartbeat explicitly has no token usage.
                if payload["info"] is NSNull { return .accepted }
            }
            if type == "turn_context" || type == "session_meta" {
                if let model = payload["model"] as? String, !model.isEmpty { state.model = model }
                if let project = projectName(cwd: payload["cwd"] as? String) { state.project = project }
                return .accepted
            }
            guard let time = parseTimestamp(object["timestamp"]) else { return .malformed }
            let date = Date(timeIntervalSince1970: time)
            if type == "token_usage_record", let usage = payload["usage"] as? [String: Any] {
                guard validCodexCounts(usage) else { return .malformed }
                guard time <= now.timeIntervalSince1970 + Self.futureSkew else { return .deferred }
                let counts = codexStoredCounts(usage)
                if !state.usesRecords {
                    // Records start here; usage from before them exists only as token counts.
                    state.usesRecords = true
                    state.ledger = state.fallback
                    state.fallback = ActivityLedger()
                    let last = state.lastCount, lastAt = state.lastCountAt
                    state.lastCount = nil; state.lastCountAt = nil
                    // `token_count` may omit cache writes, which the raw input already includes.
                    if let last, let lastAt, abs(date.timeIntervalSince(lastAt)) <= Self.sameResponse,
                       last.input == counts.input, last.cacheRead == counts.cacheRead, last.output == counts.output { return .accepted }
                }
                state.ledger.add(date, model: state.model ?? "unknown", counts, now: max(now, date), project: state.project, context: dayContext)
            } else if type == "event_msg", payload["type"] as? String == "token_count",
                      let info = payload["info"] as? [String: Any],
                      let last = info["last_token_usage"] as? [String: Any] {
                guard validCodexCounts(last) else { return .malformed }
                // Totals repeat when nothing new was used; count each change once.
                let rawTotal = (info["total_token_usage"] as? [String: Any])?["total_tokens"]
                guard let number = jsonNumber(rawTotal), number >= 0, number < Double(Int64.max) / 8 else { return .malformed }
                guard time <= now.timeIntervalSince1970 + Self.futureSkew else { return .deferred }
                let total = Int64(number)
                guard total != state.lastTotal else { return .accepted }
                state.lastTotal = total
                let counts = codexStoredCounts(last)
                if !state.usesRecords { state.lastCount = counts; state.lastCountAt = date }
                state.fallback.add(date, model: state.model ?? "unknown", counts, now: max(now, date), project: state.project, context: dayContext)
            } else { return .malformed }
        case .antigravity:
            return .accepted
        }
        return .accepted
    }

    private func validCodexCounts(_ usage: [String: Any]) -> Bool {
        let fields = ["input_tokens", "cached_input_tokens", "cache_write_input_tokens", "output_tokens"]
        return validCounts(usage) && fields.compactMap { usage[$0] }.allSatisfy {
            guard let value = jsonNumber($0) else { return false }
            return value.rounded(.towardZero) == value
        } && count(usage["cached_input_tokens"]) + count(usage["cache_write_input_tokens"]) <= count(usage["input_tokens"])
    }

    /// Frozen raw-cache basis: input excludes reads but includes writes. Public results subtract
    /// writes once. Keep storage stable for missing logs, exact day recovery and old readers.
    private func codexStoredCounts(_ usage: [String: Any]) -> TokenCounts {
        let cached = count(usage["cached_input_tokens"])
        return TokenCounts(input: count(usage["input_tokens"]) - cached, output: count(usage["output_tokens"]),
                           cacheRead: cached, cacheWrite: count(usage["cache_write_input_tokens"]), requests: 1)
    }

    private func validCounts(_ usage: [String: Any]) -> Bool {
        let names = ["input_tokens", "output_tokens", "cached_input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens", "cache_write_input_tokens"]
        let supplied = names.compactMap { usage[$0] }
        return !supplied.isEmpty && supplied.allSatisfy { value in
            guard let number = jsonNumber(value) else { return false }
            return number >= 0 && number < Double(Int64.max) / 8
        }
    }

    private func count(_ value: Any?) -> Int64 {
        guard let number = jsonNumber(value), number >= 0, number < Double(Int64.max) / 8 else { return 0 }
        return Int64(number)
    }

    /// Coordinate normal app scans and explicit recovery processes. Never wait on
    /// the UI or consume log bytes using a cache snapshot another writer may replace.
    private func lockCache() -> Int32? {
        guard let url = dayCacheURL?.deletingPathExtension().appendingPathExtension("lock") else { return -1 }
        do { try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true) }
        catch { return nil }
        let descriptor = Darwin.open(url.path, O_RDWR | O_CREAT, mode_t(0o600))
        guard descriptor >= 0 else { return nil }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { Darwin.close(descriptor); return nil }
        return descriptor
    }

    private var dayCacheURL: URL? {
        cacheURL?.deletingPathExtension().appendingPathExtension("day-v1.plist")
    }

    private func loadCache() -> (cache: Cache, issue: String?, destination: URL?) {
        migrationSource = nil
        guard let target = dayCacheURL else { return (Cache(), nil, nil) }
        if FileManager.default.fileExists(atPath: target.path) {
            guard var cache = decodeCache(target), cache.dayStorageVersion == 1,
                  (6...Cache.version).contains(cache.version) else {
                let recovery = target.appendingPathExtension("recovered.plist")
                let saved = decodeCache(recovery).flatMap { $0.dayStorageVersion == 1 && $0.version == Cache.version ? $0 : nil }
                var candidate = saved ?? cacheURL.flatMap(decodeCache) ?? Cache()
                candidate.dayStorageVersion = 1
                return (candidate, "Unsupported day cache is preserved; using a separate recovery cache", recovery)
            }
            if let legacy = cacheURL,
               let attributes = try? legacy.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
               attributes.contentModificationDate != cache.legacySourceModified || attributes.fileSize != cache.legacySourceSize,
               let bytes = boundedData(legacy) {
                // A rollback may have advanced a separate writer. Keep its evidence
                // separate: archived ownership cannot be inferred from matching labels.
                if cache.legacySourceHash != hashBytes(bytes), let older = try? ActivityCacheDecoder.decode(Cache.self, from: bytes) {
                    let incoming = combined(older, now: Date())
                    var overlap = cache.overlappingLegacy ?? ActivityLedger()
                    overlap.days.merge(incoming.days) { _, new in new }
                    overlap.projects.merge(incoming.projects) { _, new in new }
                    overlap.dailyTotalsOnly.merge(incoming.dailyTotalsOnly) { _, new in new }
                    cache.overlappingLegacy = overlap
                    cache.legacySourceHash = hashBytes(bytes)
                }
                cache.legacySourceModified = attributes.contentModificationDate
                cache.legacySourceSize = attributes.fileSize
            }
            return (cache, nil, target)
        }
        guard let legacy = cacheURL, FileManager.default.fileExists(atPath: legacy.path) else { return (Cache(), nil, target) }
        guard let bytes = boundedData(legacy), var cache = try? ActivityCacheDecoder.decode(Cache.self, from: bytes),
              (6...Cache.version).contains(cache.version) else {
            let recovery = target.appendingPathExtension("recovered.plist")
            let saved = decodeCache(recovery).flatMap { $0.dayStorageVersion == 1 && $0.version == Cache.version ? $0 : nil }
            return (saved ?? Cache(), "Activity cache cannot be read or is unsupported; saved history is preserved", recovery)
        }
        do {
            for prior in try ActivityMigrationBackup.priorSources(legacy, excluding: bytes) {
                let old = try ActivityCacheDecoder.decode(Cache.self, from: prior)
                let retained = combined(old, now: Date())
                var overlap = cache.overlappingLegacy ?? ActivityLedger()
                overlap.days.merge(retained.days) { _, new in new }
                overlap.projects.merge(retained.projects) { _, new in new }
                overlap.dailyTotalsOnly.merge(retained.dailyTotalsOnly) { _, new in new }
                cache.overlappingLegacy = overlap
            }
        } catch {
            return (cache, "Activity migration backups cannot be verified within capacity; original history is preserved", nil)
        }
        migrationSource = (legacy, bytes)
        cache.dayStorageVersion = 1
        cache.legacySourceHash = hashBytes(bytes)
        let attributes = try? legacy.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        cache.legacySourceModified = attributes?.contentModificationDate
        cache.legacySourceSize = attributes?.fileSize
        return (cache, nil, target)
    }

    private func boundedData(_ url: URL) -> Data? {
        guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
              size <= Self.maxCacheBytes else { return nil }
        return try? Data(contentsOf: url)
    }

    private func decodeCache(_ url: URL) -> Cache? {
        boundedData(url).flatMap { try? ActivityCacheDecoder.decode(Cache.self, from: $0) }
    }

    private func hashBytes(_ bytes: Data) -> UInt64 {
        bytes.reduce(UInt64(0xcbf2_9ce4_8422_2325)) { ($0 ^ UInt64($1)) &* 0x0000_0100_0000_01b3 }
    }

    private func saveCache(_ cache: Cache, destination: URL?) -> Bool {
        guard let target = destination else { return cacheURL == nil }
        let encoder = PropertyListEncoder(); encoder.outputFormat = .binary
        guard let data = try? encoder.encode(cache) else { return false }
        var limit = Self.maxCacheBytes
        #if METER_TESTS
        limit = Self.maxSavedBytesForTests ?? limit
        #endif
        guard data.count <= limit else { cacheTooLarge = true; return false }
        do {
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let source = migrationSource {
                #if METER_TESTS
                beforePublishingDayCache?()
                #endif
                try ActivityMigrationBackup.preserve(source.url, bytes: source.bytes)
                guard try ActivityMigrationBackup.read(source.url) == source.bytes else { return false }
                try data.write(to: target, options: .withoutOverwriting)
                guard try ActivityMigrationBackup.read(source.url) == source.bytes else {
                    try? FileManager.default.removeItem(at: target)
                    return false
                }
                migrationSource = nil
            } else {
                try data.write(to: target, options: .atomic)
            }
            return true
        } catch { return false }
    }

    /// Explicit bounded recovery. Only fully owned, stable consumed prefixes are
    /// eligible; no archived prefix or global ID reservation is released here.
    private func recoverOwnedDays(files: [(url: URL, size: Int64, modified: Date)], cache: inout Cache,
                                  now: Date, bytesRead: inout Int64, issues: inout [String]) {
        var remaining = recoveryBudget
        var overBudget = 0
        let captured = dayContext
        dayContext = ActivityDayContext(timeZone: captured.calendar.timeZone, reconstruction: true)
        defer { dayContext = captured }
        for file in files {
            let key = cacheKey(file.url)
            guard let current = cache.files[key] else { continue }
            let old = cache.dayRecoveryPrefixes?[key] ?? current
            guard old.offset > 0, old.contribution.hasUnresolvedDays,
                  old.ledger.dayBuckets.isEmpty, old.fallback.dayBuckets.isEmpty,
                  cache.archivedCursors?[key] == nil,
                  old.seenComplete == true, old.suppressUnidentified != true,
                  (old.skippedUsageLines ?? 0) == 0, file.size >= old.offset,
                  !changed(file.url, size: file.size, state: old) else { continue }
            guard old.offset <= remaining else { overBudget += 1; continue }
            var probe = FileState()
            var reserved = cache.seen.subtracting(old.seen ?? [])
            let result = read(file.url, through: old.offset, into: &probe, seen: &reserved, now: now)
            remaining -= result.bytes; bytesRead += result.bytes
            guard result.complete, !result.deferredUsage, probe.offset == old.offset,
                  (probe.skippedUsageLines ?? 0) == 0, !changed(file.url, size: file.size, state: old),
                  probe.usesRecords == old.usesRecords, probe.lastTotal == old.lastTotal,
                  (source == .codex || probe.seen == old.seen),
                  conserved(probe.ledger, old.ledger), conserved(probe.fallback, old.fallback),
                  canReplaceDays(old.ledger, in: current.ledger), canReplaceDays(old.fallback, in: current.fallback) else {
                issues.append("Owned history reconstruction could not prove conservation; original observations are retained")
                continue
            }
            var replacement = current
            replacement.ledger = reconstructedDays(probe.ledger, replacing: old.ledger, retaining: current.ledger)
            replacement.fallback = reconstructedDays(probe.fallback, replacing: old.fallback, retaining: current.fallback)
            cache.files[key] = replacement
            cache.dayRecoveryPrefixes?[key] = nil
        }
        if overBudget > 0 { issues.append("\(overBudget) eligible prefix(es) exceed the remaining byte budget; no partial prefix was replayed. A larger explicit recovery budget is required.") }
        let unresolved = cache.files.values.filter { $0.contribution.hasUnresolvedDays }.count
        if unresolved > 0 { issues.append("\(unresolved) file(s) still have unresolved day history; recovery is bounded and requires complete ownership") }
    }

    private func conserved(_ lhs: ActivityLedger, _ rhs: ActivityLedger) -> Bool {
        func models(_ ledger: ActivityLedger) -> [String: TokenCounts] {
            var result: [String: TokenCounts] = [:]
            for names in ledger.days.values { for (name, count) in names { result[name, default: TokenCounts()].add(count) } }
            return result
        }
        func projects(_ ledger: ActivityLedger) -> [String: Int64] {
            var result: [String: Int64] = [:]
            for names in ledger.projects.values { for (name, count) in names { result[name, default: 0] += count } }
            return result
        }
        return models(lhs) == models(rhs) && projects(lhs) == projects(rhs) && lhs.dailyTotalsOnly == rhs.dailyTotalsOnly
    }

    /// A saved ownership checkpoint must still be wholly represented in today's
    /// raw ledger. A corrupt or externally corrected checkpoint cannot subtract it.
    private func canReplaceDays(_ prefix: ActivityLedger, in ledger: ActivityLedger) -> Bool {
        let current = ledger.unresolved
        for (label, models) in prefix.days {
            for (model, count) in models {
                guard let raw = current.days[label]?[model],
                      raw.input >= count.input, raw.output >= count.output,
                      raw.cacheRead >= count.cacheRead, raw.cacheWrite >= count.cacheWrite,
                      raw.requests >= count.requests, raw.cents + 1e-8 >= count.cents else { return false }
            }
        }
        for (label, projects) in prefix.projects {
            for (project, count) in projects {
                guard let raw = current.projects[label]?[project], raw >= count else { return false }
            }
        }
        return true
    }

    private func reconstructedDays(_ reconstructed: ActivityLedger, replacing prefix: ActivityLedger,
                                   retaining current: ActivityLedger) -> ActivityLedger {
        var value = current
        for (day, models) in prefix.days {
            for (model, counts) in models {
                guard var saved = value.days[day]?[model] else { continue }
                saved.input -= counts.input; saved.output -= counts.output
                saved.cacheRead -= counts.cacheRead; saved.cacheWrite -= counts.cacheWrite
                saved.requests -= counts.requests; saved.cents -= counts.cents
                if abs(saved.cents) < 1e-8 { saved.cents = 0 }
                value.days[day]?[model] = saved == TokenCounts() ? nil : saved
            }
            if value.days[day]?.isEmpty == true { value.days[day] = nil }
        }
        for (day, projects) in prefix.projects {
            for (project, count) in projects {
                let remaining = (value.projects[day]?[project] ?? 0) - count
                value.projects[day]?[project] = remaining == 0 ? nil : remaining
            }
            if value.projects[day]?.isEmpty == true { value.projects[day] = nil }
        }
        var days = reconstructed
        days.hours = [:]; days.fine = [:]; days.hourModels = [:]; days.hourProjects = [:]; days.fineProjects = [:]
        value.merge(days)
        value.daySchema = 1
        value.legacyDayLabels.subtract(prefix.legacyDayLabels)
        return value
    }

}

/// A forked or subagent Codex log can begin with a copy of its parent's usage. That usage is already
/// counted from the parent, so only a copy that can be matched to it is left out.
extension LocalLogScanner {
    private struct CodexUsage {
        let record: Bool
        let total: Int64?
        let time: TimeInterval
        let counts: TokenCounts
        let thread: String?

        func same(_ other: CodexUsage) -> Bool {
            record == other.record && total == other.total && counts == other.counts
        }
    }

    private struct CodexFork {
        let id: String
        let parent: String
        let created: TimeInterval
        let written: TimeInterval
    }

    /// The usage event on a line, whichever of the two formats it has.
    private func codexUsage(_ line: Data) -> CodexUsage? {
        guard hasMarker(line), let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let payload = object["payload"] as? [String: Any], let time = parseTimestamp(object["timestamp"]) else { return nil }
        if object["type"] as? String == "token_usage_record" {
            guard let usage = payload["usage"] as? [String: Any], validCodexCounts(usage) else { return nil }
            return CodexUsage(record: true, total: nil, time: time, counts: codexStoredCounts(usage), thread: payload["thread_id"] as? String)
        }
        guard object["type"] as? String == "event_msg", payload["type"] as? String == "token_count",
              let info = payload["info"] as? [String: Any], let last = info["last_token_usage"] as? [String: Any], validCodexCounts(last),
              let total = jsonNumber((info["total_token_usage"] as? [String: Any])?["total_tokens"]),
              total >= 0, total < Double(Int64.max) / 8 else { return nil }
        return CodexUsage(record: false, total: Int64(total), time: time, counts: codexStoredCounts(last), thread: nil)
    }

    /// Visits complete lines with the offset after each; the visitor returns false to stop. False
    /// means the file could not be read. Lines too long for the scanner are left out here as well.
    private func eachLine(_ url: URL, through limit: Int64, _ visit: (Data, Int64) -> Bool) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        var position: Int64 = 0
        var pending = Data()
        var oversized = false
        while position < limit {
            guard let chunk = try? handle.read(upToCount: Int(min(1 << 20, limit - position))), !chunk.isEmpty else { return false }
            var start = chunk.startIndex
            while let newline = chunk[start...].firstIndex(of: 0x0A) {
                if !oversized { pending.append(chunk[start..<newline]) }
                position += Int64(newline - start) + 1
                start = chunk.index(after: newline)
                if !oversized && pending.count <= Self.maxLineBytes && !visit(pending, position) { return true }
                pending = Data()
                oversized = false
            }
            position += Int64(chunk.endIndex - start)
            if !oversized { pending.append(chunk[start...]) }
            if pending.count > Self.maxLineBytes { oversized = true; pending = Data() }
        }
        return true
    }

    /// Visits usage in order, repeated totals included: a copy can start at one.
    private func eachUsage(_ url: URL, through limit: Int64, _ visit: (CodexUsage, Int64) -> Bool) -> Bool {
        eachLine(url, through: limit) { line, end in
            guard let usage = codexUsage(line) else { return true }
            return visit(usage, end)
        }
    }

    /// The last token count before `offset`, for a log whose earlier part was read by another run.
    private func lastTokenCount(_ url: URL, before offset: Int64) -> (counts: TokenCounts, at: Date)? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let start = max(0, offset - 256 * 1_024)
        guard (try? handle.seek(toOffset: UInt64(start))) != nil,
              let tail = try? handle.read(upToCount: Int(offset - start)) else { return nil }
        for line in tail.split(separator: 0x0A).reversed() {
            guard let usage = codexUsage(line) else { continue }
            return usage.record ? nil : (counts: usage.counts, at: Date(timeIntervalSince1970: usage.time))
        }
        return nil
    }

    /// The first line describes the log itself. Later `session_meta` lines can be copied ones.
    private func codexFork(_ line: Data) -> CodexFork? {
        guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              object["type"] as? String == "session_meta", let meta = object["payload"] as? [String: Any],
              let id = meta["id"] as? String else { return nil }
        let spawn = ((meta["source"] as? [String: Any])?["subagent"] as? [String: Any])?["thread_spawn"] as? [String: Any]
        let parents = [meta["forked_from_id"], meta["parent_thread_id"], spawn?["parent_thread_id"]].compactMap { $0 as? String }
        guard let parent = parents.first(where: { !$0.isEmpty }), parent != id,
              let written = parseTimestamp(object["timestamp"]) ?? parseTimestamp(meta["timestamp"]) else { return nil }
        return CodexFork(id: id, parent: parent, created: parseTimestamp(meta["timestamp"]) ?? written, written: written)
    }

    /// How far into the log its usage is a copy that is already counted; 0 for any other log. Nil when
    /// a log needed for the comparison could not be read, so the scan retries instead of guessing.
    /// A copy stays counted when neither the parent's log nor its saved totals exist: it is then the
    /// only evidence of that usage.
    private func copiedPrefix(_ url: URL, size: Int64, files: [(url: URL, size: Int64, modified: Date)], cache: Cache) -> Int64? {
        var declared: CodexFork?
        guard eachLine(url, through: size, { line, _ in declared = codexFork(line); return false }) else { return nil }
        guard let fork = declared else { return 0 }
        // Nothing to compare until the log has usage, or when its first usage is its own.
        var firstUsage: CodexUsage?
        guard eachUsage(url, through: size, { usage, _ in firstUsage = usage; return false }) else { return nil }
        guard let leading = firstUsage, !(leading.record && leading.thread == fork.id) else { return 0 }
        // Codex writes the whole copy at once when it creates the fork's log.
        let copyTime: TimeInterval = 10, uncomparedCopyTime: TimeInterval = 2
        // Codex log names end in the thread ID.
        func named(_ key: String, _ thread: String) -> Bool { !thread.isEmpty && key.contains(thread) }
        var threads: [String: Bool] = [:]
        func known(_ thread: String) -> Bool {
            if let known = threads[thread] { return known }
            let found = files.contains { named(cacheKey($0.url), thread) } || cache.files.keys.contains { named($0, thread) }
                || (cache.archivedFiles ?? []).contains { named($0, thread) } || (cache.archivedCursors ?? [:]).keys.contains { named($0, thread) }
            threads[thread] = found
            return found
        }
        // What each parent log held when the fork was created.
        var parents: [[CodexUsage]] = []
        for file in files where file.url != url && named(cacheKey(file.url), fork.parent) {
            var held: [CodexUsage] = []
            // The parent can answer and fork after it was listed, so read it to its current end.
            let current = ((try? FileManager.default.attributesOfItem(atPath: file.url.path))?[.size] as? NSNumber)?.int64Value ?? file.size
            let complete = eachUsage(file.url, through: current) { usage, _ in
                guard usage.time <= max(fork.created, fork.written) else { return false }
                held.append(usage)
                return true
            }
            guard complete else { return nil }
            parents.append(held)
        }
        var gone: Int64?
        if parents.isEmpty {
            for states in [cache.files, cache.archivedCursors ?? [:]] {
                for (key, state) in states where named(key, fork.parent) { gone = max(gone ?? 0, state.lastTotal ?? 0) }
            }
        }
        // Every place in a parent's log where the copy could continue. It can start in the middle.
        var next: [(log: Int, index: Int)] = []
        for (log, held) in parents.enumerated() { for index in held.indices { next.append((log: log, index: index)) } }
        var copied: Int64 = 0, compared = 0, late = false
        let complete = eachUsage(url, through: size) { usage, end in
            if usage.record && usage.thread == fork.id { return false }
            next = next.filter { $0.index < parents[$0.log].count && parents[$0.log][$0.index].same(usage) }
                .map { (log: $0.log, index: $0.index + 1) }
            let foreign = usage.record && usage.thread.map(known) == true
            var uncompared = false
            if let gone, usage.time <= fork.written + uncomparedCopyTime {
                uncompared = usage.total.map { $0 <= gone } ?? (usage.thread == nil)
            }
            guard !next.isEmpty || foreign || uncompared else { return false }
            if !next.isEmpty && !foreign {
                compared += 1
                // One equal response long after the fork was created can be a coincidence.
                if compared == 1 && usage.time > fork.written + copyTime { late = true }
            }
            if !(late && compared == 1) { copied = end }
            return true
        }
        return complete ? copied : nil
    }
}

/// FNV-1a: stable across launches, unlike Swift's randomized `hashValue`.
func stableHash(_ text: String) -> UInt64 {
    var hash: UInt64 = 0xcbf2_9ce4_8422_2325
    for byte in text.utf8 {
        hash ^= UInt64(byte)
        hash = hash &* 0x0000_0100_0000_01b3
    }
    return hash
}
