import Foundation
import CryptoKit
import Darwin

/// Offline Claude cache repair. Parsing delegates to the application's metadata-only
/// parser; no transcript content, account identity, path or event ID enters the report.
enum RetainedDetailRecovery {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }
    struct Options {
        let current: URL
        let original: URL
        let roots: [URL]
        let output: URL
    }
    struct SourceSnapshot: Equatable {
        let size: Int64
        let inode: UInt64
        let modified: Date
        let checkpoint: UInt64
    }
    struct Candidate {
        let key: String
        let source: URL
        let original: LocalLogScanner.FileState
        let current: LocalLogScanner.FileState
        let snapshot: SourceSnapshot
    }
    struct SourceReport: Codable {
        let candidate: Int
        let tokens: Int64
        let requests: Int
        let recoveredIDs: Int
        let hours: Int
        let sourceBytes: Int64
    }
    struct Report: Encodable {
        let schema = "ai-meter.retained-detail-recovery/1"
        let source = "claude"
        let cacheVersion: Int
        let currentCacheSHA256: String
        let originalCacheSHA256: String
        let sources: [SourceReport]
        let recoveredTokens: Int64
        let recoveredHourlyTokens: Int64
        let recoveredHours: Int
        let recoveredIDs: Int
        let preservedReservedIDs: Int
        let unchangedDayModelCounts: Bool
        let unchangedProjectTotals: Bool
        let unchangedGlobalIDs: Bool
        let unchangedUnresolvedFlag: Bool
        let unchangedInputs: Bool
        let preservedRestartCursors: Bool
    }

    static func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        if try !condition() { throw Failure(message) }
    }
    static func canonical(_ url: URL) -> URL { url.standardizedFileURL.resolvingSymlinksInPath() }
    static func sha256(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    static func sameHistory(_ a: ActivityLedger, _ b: ActivityLedger) -> Bool {
        a.days == b.days && a.dailyTotalsOnly == b.dailyTotalsOnly && a.projects == b.projects
    }
    static func emptyOwnership(_ ledger: ActivityLedger) -> Bool {
        var value = ledger
        value.daySchema = 1 // An empty legacy ledger has no dates to reinterpret.
        return value == ActivityLedger()
    }
    static func combined(_ cache: LocalLogScanner.Cache) -> ActivityLedger {
        var result = cache.archive
        for key in cache.files.keys.sorted() { result.merge(cache.files[key]!.contribution) }
        return result
    }

    static func readCache(_ url: URL) throws -> (Data, LocalLogScanner.Cache) {
        let data = try Data(contentsOf: url)
        try require(data.count <= 64 * 1_024 * 1_024, "Input exceeds the scanner's cache size limit")
        return (data, try PropertyListDecoder().decode(LocalLogScanner.Cache.self, from: data))
    }

    /// Mirrors the scanner's private bounded prefix checkpoint. The integration tests
    /// generate checkpoints with the real scanner and require this implementation to match.
    static func checkpoint(_ url: URL, through offset: Int64) throws -> UInt64 {
        try require(offset > 0, "Empty source prefix cannot prove historical ownership")
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for start in [Int64(0), max(0, offset / 2 - 2_048), max(0, offset - 4_096)] {
            try handle.seek(toOffset: UInt64(start))
            let count = Int(min(4_096, offset - start))
            let bytes = try handle.read(upToCount: count) ?? Data()
            try require(bytes.count == count, "Source prefix is incomplete")
            for byte in bytes { hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3 }
        }
        return hash
    }

    static func snapshot(_ url: URL) throws -> SourceSnapshot {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber,
              let inode = attributes[.systemFileNumber] as? NSNumber,
              let modified = attributes[.modificationDate] as? Date else { throw Failure("Source is not a regular file") }
        return SourceSnapshot(size: size.int64Value, inode: inode.uint64Value, modified: modified,
                              checkpoint: try checkpoint(url, through: size.int64Value))
    }

    static func candidates(current: LocalLogScanner.Cache, original: LocalLogScanner.Cache,
                           roots: [URL]) throws -> [Candidate] {
        var result: [Candidate] = []
        for key in current.files.keys.sorted() {
            let state = current.files[key]!
            guard state.suppressUnidentified == true, emptyOwnership(state.ledger), emptyOwnership(state.fallback),
                  let old = original.files[key], !old.contribution.isEmpty, old.seenComplete != true,
                  (old.seen ?? []).isEmpty, old.contribution.hours.isEmpty, old.contribution.fine.isEmpty else { continue }
            try require((state.seen ?? []).isEmpty && state.requiresReplay != true, "Candidate has active ownership or a pending replay")
            let source = canonical(URL(fileURLWithPath: key))
            try require(roots.contains { source.path.hasPrefix($0.path + "/") }, "Candidate is outside the explicit source roots")
            let captured = try snapshot(source)
            try require(state.offset == old.offset && state.offset == captured.size, "Candidate source size or offset changed")
            try require(state.fileID == old.fileID && state.fileID == captured.inode, "Candidate source inode changed or was not recorded")
            try require(state.checkpoint == old.checkpoint && state.checkpoint == captured.checkpoint,
                        "Candidate source checkpoint changed or was not recorded")
            result.append(Candidate(key: key, source: source, original: old, current: state, snapshot: captured))
        }
        try require(!result.isEmpty, "No eligible frozen contributions; nothing was written")
        return result.sorted { ($0.snapshot.modified, $0.key) < ($1.snapshot.modified, $1.key) }
    }

    static func knownOwners(_ cache: LocalLogScanner.Cache) throws -> Set<UInt64> {
        var known = Set<UInt64>()
        for state in cache.files.values where state.seenComplete == true {
            let ids = state.seen ?? []
            try require(ids.isDisjoint(with: known), "Complete-file event ownership overlaps")
            try require(ids.isSubset(of: cache.seen), "Complete-file ownership is absent from global deduplication")
            known.formUnion(ids)
        }
        return known
    }

    /// Uses a fixed captured prefix and the real usage parser. Lines are neither stored
    /// nor printed. Unlike the live scanner, any malformed/deferred/oversized line aborts.
    static func replay(_ candidate: Candidate, seen: inout Set<UInt64>, now: Date) throws -> LocalLogScanner.FileState {
        let handle = try FileHandle(forReadingFrom: candidate.source)
        defer { try? handle.close() }
        let parser = LocalLogScanner(source: .claude, roots: [], cacheURL: nil)
        var result = LocalLogScanner.FileState(), pending = Data(), read: Int64 = 0
        while read < candidate.snapshot.size {
            let bytes = try handle.read(upToCount: Int(min(1 << 20, candidate.snapshot.size - read))) ?? Data()
            try require(!bytes.isEmpty, "Source ended before its captured offset")
            read += Int64(bytes.count)
            let segments = bytes.split(separator: 10, omittingEmptySubsequences: false)
            for segment in segments.dropLast() {
                pending.append(contentsOf: segment)
                try process(pending, parser: parser, into: &result, seen: &seen, now: now)
                pending.removeAll(keepingCapacity: true)
            }
            if let tail = segments.last { pending.append(contentsOf: tail) }
            try require(pending.count <= 8 * 1_024 * 1_024, "Source contains an oversized line")
        }
        try require(pending.isEmpty, "Captured source offset ends inside an unfinished line")
        try require(try snapshot(candidate.source) == candidate.snapshot, "Source changed during replay")
        let requests = result.ledger.days.values.flatMap { $0.values }.reduce(0) { $0 + $1.requests }
        try require(requests == (result.seen ?? []).count, "Usage without an event identity cannot be reconciled")
        result.ledger.dayBuckets = Dictionary(uniqueKeysWithValues: result.ledger.dayBuckets.values.map { bucket in
            let context = ActivityDayContext(timeZone: bucket.context.calendar.timeZone, reconstruction: true)
            let rebuilt = ActivityDayBucket(context: context, label: bucket.label, start: bucket.start, end: bucket.end,
                                            models: bucket.models, projects: bucket.projects)
            return (rebuilt.id, rebuilt)
        })
        return result
    }

    static func process(_ line: Data, parser: LocalLogScanner, into state: inout LocalLogScanner.FileState,
                        seen: inout Set<UInt64>, now: Date) throws {
        try require(line.count <= 8 * 1_024 * 1_024, "Source contains an oversized line")
        switch parser.process(line, into: &state, seen: &seen, now: now) {
        case .accepted: break
        case .malformed: throw Failure("Malformed usage metadata prevents exact reconciliation")
        case .deferred: throw Failure("Future usage metadata prevents exact reconciliation")
        }
    }

    static func removeFrozenArchive(_ expected: ActivityLedger, from archive: inout ActivityLedger) throws {
        let days = Set(expected.days.keys).union(expected.projects.keys).union(expected.dailyTotalsOnly.keys)
        for day in days {
            try require(archive.days[day] == expected.days[day] && archive.projects[day] == expected.projects[day]
                        && archive.dailyTotalsOnly[day] == expected.dailyTotalsOnly[day],
                        "Archive contains different or additional contributions on an affected day")
        }
        let timedDays = Set(archive.hours.keys.compactMap { fineDate($0 + ":00").map { dayKey($0) } })
            .union(archive.fine.keys.compactMap { fineDate($0).map { dayKey($0) } })
            .union(archive.hourModels.keys.compactMap { fineDate($0 + ":00").map { dayKey($0) } })
            .union(archive.hourProjects.keys.compactMap { fineDate($0 + ":00").map { dayKey($0) } })
            .union(archive.fineProjects.keys.compactMap { fineDate($0).map { dayKey($0) } })
        try require(days.isDisjoint(with: timedDays), "Affected archive days already contain granular detail")
        // Equality above proves the entire affected raw day is the frozen contribution.
        // Move any corresponding owned metadata with it, rather than leaving orphan buckets.
        archive.dayBuckets = archive.dayBuckets.filter { !days.contains($0.value.label) }
        archive.legacyDayLabels.subtract(days)
        for day in days {
            archive.days.removeValue(forKey: day)
            archive.projects.removeValue(forKey: day)
            archive.dailyTotalsOnly.removeValue(forKey: day)
        }
    }

    static func stage(_ options: Options, now: Date = Date()) throws -> Report {
        let currentURL = canonical(options.current), originalURL = canonical(options.original)
        let roots = options.roots.map(canonical), output = canonical(options.output)
        try require(!roots.isEmpty, "At least one explicit source root is required")
        try require(!FileManager.default.fileExists(atPath: output.path)
                    && !roots.contains { output.path.hasPrefix($0.path + "/") }, "Output must be a fresh directory outside source roots")
        let (currentBytes, current) = try readCache(currentURL)
        let (originalBytes, original) = try readCache(originalURL)
        try require([8, 9].contains(current.version) && original.version == 7 && [8, 9].contains(LocalLogScanner.Cache.version),
                    "This repair requires a current v8 or v9 cache and original v7 backup")
        let selected = try candidates(current: current, original: original, roots: roots)
        let known = try knownOwners(current), reserved = current.seen.subtracting(known)
        let partialIDs = current.files.values.filter { $0.seenComplete != true }.reduce(into: Set<UInt64>()) { $0.formUnion($1.seen ?? []) }
        let archivedIDs = (current.archivedCursors ?? [:]).values.reduce(into: Set<UInt64>()) { $0.formUnion($1.seen ?? []) }
        var seen = known, recoveredIDs = Set<UInt64>(), expected = ActivityLedger(), recovered = ActivityLedger()
        var candidateCache = current, reports: [SourceReport] = []
        for (index, candidate) in selected.enumerated() {
            let rebuilt = try replay(candidate, seen: &seen, now: now), ids = rebuilt.seen ?? []
            try require(ids.isSubset(of: reserved) && ids.isDisjoint(with: partialIDs.union(archivedIDs)),
                        "Replayed IDs are new or have another unresolved owner")
            try require(sameHistory(rebuilt.contribution, candidate.original.contribution), "Candidate history does not exactly match its v7 contribution")
            var replacement = candidate.current
            replacement.ledger = rebuilt.ledger
            replacement.seen = ids
            replacement.seenComplete = true
            candidateCache.files[candidate.key] = replacement
            expected.merge(candidate.original.contribution)
            recovered.merge(rebuilt.contribution)
            recoveredIDs.formUnion(ids)
            reports.append(SourceReport(candidate: index + 1, tokens: rebuilt.ledger.total(since: ""),
                requests: rebuilt.ledger.days.values.flatMap { $0.values }.reduce(0) { $0 + $1.requests },
                recoveredIDs: ids.count, hours: rebuilt.ledger.hours.count, sourceBytes: candidate.snapshot.size))
        }
        try require(recovered.hours.values.reduce(0, +) == recovered.total(since: ""),
                    "Reconstructed events fall outside retained hourly coverage")
        try removeFrozenArchive(expected, from: &candidateCache.archive)
        let before = combined(current), after = combined(candidateCache)
        try require(sameHistory(before, after), "Final day/model/project values changed")
        var expectedHours = before.hours, expectedFine = before.fine
        for (hour, tokens) in recovered.hours { expectedHours[hour, default: 0] += tokens }
        for (bucket, models) in recovered.fine { for (model, tokens) in models { expectedFine[bucket, default: [:]][model, default: 0] += tokens } }
        try require(after.hours == expectedHours && after.fine == expectedFine, "Granular delta does not match reconstructed events")
        for (prior, added, final) in [(before.hourModels, recovered.hourModels, after.hourModels),
                                       (before.hourProjects, recovered.hourProjects, after.hourProjects),
                                       (before.fineProjects, recovered.fineProjects, after.fineProjects)] {
            var expected = prior
            for (bucket, names) in added { for (name, tokens) in names { expected[bucket, default: [:]][name, default: 0] += tokens } }
            try require(final == expected, "Named time detail does not match reconstructed events")
        }
        try require(candidateCache.seen == current.seen && candidateCache.unresolvedHistory == current.unresolvedHistory, "Global reservations or unresolved status changed")
        _ = try knownOwners(candidateCache)
        for candidate in selected { try require(try snapshot(candidate.source) == candidate.snapshot, "Source changed before staging") }
        try require(try Data(contentsOf: currentURL) == currentBytes && Data(contentsOf: originalURL) == originalBytes, "Input cache changed during reconciliation")
        let report = Report(cacheVersion: candidateCache.version, currentCacheSHA256: sha256(currentBytes), originalCacheSHA256: sha256(originalBytes),
            sources: reports, recoveredTokens: recovered.total(since: ""), recoveredHourlyTokens: recovered.hours.values.reduce(0, +),
            recoveredHours: recovered.hours.count, recoveredIDs: recoveredIDs.count, preservedReservedIDs: reserved.subtracting(recoveredIDs).count,
            unchangedDayModelCounts: true, unchangedProjectTotals: true, unchangedGlobalIDs: true, unchangedUnresolvedFlag: true,
            unchangedInputs: true, preservedRestartCursors: true)
        candidateCache.dayStorageVersion = 1
        try publish(candidateCache, report: report, to: output)
        return report
    }

    static func publish(_ cache: LocalLogScanner.Cache, report: Report, to output: URL) throws {
        let encoder = PropertyListEncoder(); encoder.outputFormat = .binary
        let bytes = try encoder.encode(cache)
        try require(bytes.count <= 64 * 1_024 * 1_024, "Result exceeds the scanner's cache size limit")
        let decoded = try PropertyListDecoder().decode(LocalLogScanner.Cache.self, from: bytes)
        try require(combined(decoded) == combined(cache) && decoded.seen == cache.seen, "Output cache failed round-trip validation")
        try require(output.path.withCString { mkdir($0, 0o700) } == 0, "Output directory could not be created exclusively")
        let marker = output.appendingPathComponent("DO-NOT-INSTALL.txt")
        try Data("Staging did not finish. Do not install this directory.\n".utf8).write(to: marker)
        let json = JSONEncoder(); json.outputFormatting = [.prettyPrinted, .sortedKeys]
        let reportURL = output.appendingPathComponent("recovery-report.json"), cacheURL = output.appendingPathComponent("activity-claude.day-v1.plist")
        try json.encode(report).write(to: reportURL, options: .atomic)
        try bytes.write(to: cacheURL, options: .atomic)
        for url in [reportURL, cacheURL] { try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path) }
        try FileManager.default.removeItem(at: marker)
    }

    static func options(_ arguments: [String]) throws -> Options {
        var values: [String: String] = [:], roots: [URL] = []
        var index = 0
        while index < arguments.count {
            let flag = arguments[index]
            try require(index + 1 < arguments.count && ["--current-cache", "--original-cache", "--source-root", "--output"].contains(flag), "Expected explicit current/original cache, source-root and output arguments")
            let value = arguments[index + 1]
            if flag == "--source-root" { roots.append(URL(fileURLWithPath: value)) }
            else { try require(values[flag] == nil, "Duplicate path argument"); values[flag] = value }
            index += 2
        }
        guard let current = values["--current-cache"], let original = values["--original-cache"], let output = values["--output"], !roots.isEmpty else {
            throw Failure("Usage: --current-cache V8_OR_V9_FILE --original-cache V7_FILE --source-root READ_ONLY_ROOT [--source-root ROOT] --output NEW_DIRECTORY")
        }
        return Options(current: URL(fileURLWithPath: current), original: URL(fileURLWithPath: original), roots: roots, output: URL(fileURLWithPath: output))
    }
}

#if RETAINED_DETAIL_RECOVERY_TOOL
@main enum RetainedDetailRecoveryCommand {
    static func main() {
        do {
            let report = try RetainedDetailRecovery.stage(RetainedDetailRecovery.options(Array(CommandLine.arguments.dropFirst())))
            let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            print(String(decoding: try encoder.encode(report), as: UTF8.self))
        } catch let error as RetainedDetailRecovery.Failure {
            FileHandle.standardError.write(Data("Recovery refused: \(error.description)\n".utf8)); exit(1)
        } catch {
            FileHandle.standardError.write(Data("Recovery refused: unreadable input or failed staging I/O. Inputs were not modified.\n".utf8)); exit(1)
        }
    }
}
#endif
