import Foundation
import Darwin

@main enum ActivityDayProvenanceTests {
    static let manager = FileManager.default
    static let now = ISO8601DateFormatter().date(from: "2026-10-13T18:00:00Z")!
    static let counts = TokenCounts(input: 7, output: 3, cacheRead: 2, cacheWrite: 1, requests: 1, cents: 0.25)
    static func date(_ string: String) -> Date { ISO8601DateFormatter().date(from: string)! }
    static func check(_ value: @autoclosure () -> Bool, _ message: String) { precondition(value(), message) }
    static func context(_ zone: String, reconstructed: Bool = false) -> ActivityDayContext {
        ActivityDayContext(timeZone: TimeZone(identifier: zone)!, reconstruction: reconstructed)
    }
    static func record(_ date: Date, context: ActivityDayContext) -> ActivityLedger {
        var ledger = ActivityLedger()
        ledger.add(date, model: "synthetic", counts, now: now, project: "Synthetic", context: context)
        return ledger
    }
    static func legacy(_ ledger: ActivityLedger) throws -> ActivityLedger {
        let encoded = try PropertyListEncoder().encode(ledger)
        var object = try PropertyListSerialization.propertyList(from: encoded, format: nil) as! [String: Any]
        for key in ["daySchema", "dayBuckets", "legacyDayLabels"] { object[key] = nil }
        return try PropertyListDecoder().decode(ActivityLedger.self,
            from: PropertyListSerialization.data(fromPropertyList: object, format: .binary, options: 0))
    }
    static func calendars() throws {
        let cases: [(String, String, String, Double)] = [
            ("America/New_York", "2026-03-08T16:00:00Z", "2026-03-08", 23),
            ("America/New_York", "2025-11-02T16:00:00Z", "2025-11-02", 25),
            ("America/Sao_Paulo", "2018-11-04T15:00:00Z", "2018-11-04", 23),
            ("Pacific/Apia", "2011-12-30T12:00:00Z", "2011-12-31", 24),
            ("Asia/Kathmandu", "2026-10-12T12:00:00Z", "2026-10-12", 24)
        ]
        for (zone, stamp, label, hours) in cases {
            let basis = context(zone), ledger = record(date(stamp), context: context(zone))
            let bucket = ledger.dayBuckets.values.first!
            check(bucket.label == label && bucket.valid, "Gregorian civil labels and actual intervals")
            check(bucket.end.timeIntervalSince(bucket.start) == hours * 3600, "real DST/skipped-day duration")
            check(ledger.dated(context: basis).observedTotal == 13, "matching context retains all counts")
            check(ledger.dated(context: context("UTC")).isEmpty, "coarse buckets never get apportioned into another zone")
            let decoded = try PropertyListDecoder().decode(ActivityLedger.self, from: PropertyListEncoder().encode(ledger))
            check(decoded == ledger && decoded.dayBuckets == ledger.dayBuckets, "restart retains immutable bounds")
        }
        var mixed = record(date("2026-10-12T12:00:00Z"), context: context("Asia/Kathmandu"))
        mixed.merge(record(date("2026-10-12T13:00:00Z"), context: context("America/New_York")))
        check(mixed.dayBuckets.count == 2 && mixed.observedTotal == 26, "contexts remain distinct")
        let projected = mixed.dated(context: context("America/New_York"))
        check(projected.dayBuckets.count == 1 && !projected.hasUnresolvedDays && projected.hasValidDayEvidence,
              "projection remains internally coherent")
    }
    static func unresolved() throws {
        var raw = ActivityLedger()
        let labels = ["2569-10-12", "0008-10-12", "0043-05-01", "2026-02-30", "9999-12-31", "unparseable"]
        for label in labels { raw.days[label] = ["synthetic": counts]; raw.projects[label] = ["Synthetic": 13] }
        raw.days["zero"] = ["synthetic": TokenCounts()]
        raw.dailyTotalsOnly["provider-label"] = 17
        let saved = try legacy(raw)
        check(saved.dated().isEmpty && saved.unresolved.days == raw.days, "ambiguous raw labels remain undated and byte-equivalent in meaning")
        check(saved.dailyTotalsOnly == raw.dailyTotalsOnly && saved.projects == raw.projects, "total-only and project evidence remains")
        var sharingZero = try legacy(record(date("2026-10-12T12:00:00Z"), context: context("UTC")))
        sharingZero.days["2026-10-12"] = ["synthetic": TokenCounts()]
        sharingZero.add(date("2026-10-12T12:00:00Z"), model: "synthetic", counts, now: now, context: context("UTC"))
        let wire = ActivityLedger.decodeDayHistory(sharingZero.dayHistoryWire)!
        check(wire.unresolved.days["2026-10-12"]?["synthetic"] == TokenCounts(), "wire promotion preserves legacy explicit zeros")
        check(wire.unresolved.days == sharingZero.unresolved.days, "wire has identical unresolved evidence")
        var invalid = record(now, context: context("UTC"))
        invalid.days = [:]
        check(!invalid.hasValidDayEvidence && invalid.dayHistoryWire is NSNull, "owned counts exceeding raw maps cannot publish")
        var tooLarge = ActivityLedger()
        tooLarge.days["raw"] = ["a": TokenCounts(input: Int64.max / 2), "b": TokenCounts(input: Int64.max / 2)]
        check(!tooLarge.hasValidDayEvidence, "aggregate bounds reject overflow before summation")
    }
    static func replacement() {
        let old = record(date("2026-10-12T05:00:00Z"), context: context("America/New_York"))
        let cutoff = date("2026-10-12T06:00:00Z")
        let fetched = record(date("2026-10-12T12:00:00Z"), context: context("Asia/Kathmandu"))
        var ledger = old
        ledger.replaceDays(since: cutoff, with: fetched)
        check(ledger.overlappingDayBuckets == old.dayBuckets, "straddling coarse bucket survives with its original bounds")
        check(ledger.dated(context: context("America/New_York")).isEmpty, "overlap cannot certify a dated total")
        ledger.replaceDays(since: cutoff, with: fetched)
        check(ledger.overlappingDayBuckets == old.dayBuckets, "repeat fetch does not double-count overlap")
    }
    static func line(_ id: String, timestamp: String = "2026-10-12T12:00:00Z") -> Data {
        Data("{\"type\":\"assistant\",\"timestamp\":\"\(timestamp)\",\"cwd\":\"/synthetic/project\",\"message\":{\"id\":\"\(id)\",\"model\":\"synthetic\",\"usage\":{\"input_tokens\":7,\"output_tokens\":3,\"cache_read_input_tokens\":2,\"cache_creation_input_tokens\":1}}}\n".utf8)
    }
    static func migrationAndRecovery(_ root: URL) throws {
        let logs = root.appendingPathComponent("logs"), cache = root.appendingPathComponent("cache")
        try manager.createDirectory(at: logs, withIntermediateDirectories: true)
        let transcript = logs.appendingPathComponent("synthetic.jsonl")
        try line("one").write(to: transcript)
        let scanner = LocalLogScanner(source: .claude, roots: [logs], cacheURL: cache)
        scanner.dayContextForTests = context("America/New_York")
        _ = scanner.scanResult(now: now)
        let current = cache.appendingPathComponent("activity-claude.day-v1.plist")
        let original = cache.appendingPathComponent("activity-claude.plist")
        var state = try PropertyListDecoder().decode(LocalLogScanner.Cache.self, from: Data(contentsOf: current))
        check(state.files.count == 1, "synthetic scan owns exactly one file")
        let key = state.files.keys.first!
        state.files[key]!.ledger = try legacy(state.files[key]!.ledger)
        state.files[key]!.ledger.days = ["2569-10-12": ["synthetic": state.files[key]!.ledger.days.values.first!["synthetic"]!]]
        state.files[key]!.ledger.projects = ["2569-10-12": ["project": 13]]
        state.files[key]!.ledger.legacyDayLabels = ["2569-10-12"]
        state.dayStorageVersion = nil
        let bytes = try PropertyListEncoder().encode(state)
        try bytes.write(to: original)
        try manager.removeItem(at: current)
        let migrated = scanner.scanResult(now: now)
        check(migrated.bytesRead == 0 && migrated.ledger.dayBuckets.isEmpty, "schema migration never replays parser bytes")
        check((try? Data(contentsOf: original)) == bytes, "original canonical bytes remain untouched")
        check((try? Data(contentsOf: original.appendingPathExtension("original-day-migration"))) == bytes, "verified immutable backup exists")
        let afterMigration = try PropertyListDecoder().decode(LocalLogScanner.Cache.self, from: Data(contentsOf: current))
        check(afterMigration.version == 9 && afterMigration.files[key]?.offset == state.files[key]?.offset, "parser revision and offset stay unchanged")
        let handle = try FileHandle(forWritingTo: transcript); try handle.seekToEnd(); try handle.write(contentsOf: line("two")); try handle.close()
        scanner.dayContextForTests = context("Asia/Kathmandu")
        let appended = scanner.scanResult(now: now)
        check(appended.ledger.observedTotal == 26 && appended.ledger.dayBuckets.count == 1, "append preserves unresolved prefix and new context")
        let budgeted = scanner.recoverDays(maximumBytes: 1, now: now)
        check(budgeted.issues.contains { $0.contains("exceed the remaining byte budget") }, "over-budget eligible prefix is explicitly deferred")
        check(budgeted.bytesRead == 0 && budgeted.ledger.observedTotal == 26, "recovery budget does not trigger normal ingestion/replay")
        scanner.dayContextForTests = context("UTC")
        let recovered = scanner.recoverDays(maximumBytes: 1_024 * 1_024, now: now)
        check(recovered.ledger.observedTotal == 26 && !recovered.ledger.hasUnresolvedDays, "owned prefix reconstructs exactly once")
        check(Set(recovered.ledger.dayBuckets.values.map { $0.context.timeZone }) == Set([context("UTC").timeZone, "Asia/Kathmandu"]), "newly recorded context is not rewritten by legacy reconstruction")
        check(recovered.ledger.dayBuckets.values.contains { $0.context.reconstruction }, "reconstruction never claims original timezone")
        let restarted = LocalLogScanner(source: .claude, roots: [logs], cacheURL: cache).scanResult(now: now)
        check(restarted.bytesRead == 0 && restarted.ledger.observedTotal == 26, "warm restart usage reads stay zero")
        check((try? Data(contentsOf: original)) == bytes, "later writes never touch immutable original")
    }
    static func codexRecovery(_ root: URL) throws {
        for records in [false, true] {
            let directory = root.appendingPathComponent(records ? "codex-records" : "codex-fallback")
            let logs = directory.appendingPathComponent("logs"), cache = directory.appendingPathComponent("cache")
            try manager.createDirectory(at: logs, withIntermediateDirectories: true)
            let file = logs.appendingPathComponent("synthetic.jsonl")
            func event(_ input: Int, record: Bool) throws -> Data {
                let usage = ["input_tokens": input, "output_tokens": 3, "cached_input_tokens": 2, "cache_write_input_tokens": 1]
                let payload: [String: Any] = record ? ["usage": usage] : ["type": "token_count", "info": ["last_token_usage": usage, "total_token_usage": ["total_tokens": input]]]
                var bytes = try JSONSerialization.data(withJSONObject: ["type": record ? "token_usage_record" : "event_msg", "timestamp": "2026-10-12T12:00:00Z", "payload": payload])
                bytes.append(10); return bytes
            }
            var bytes = try event(20, record: false)
            if records { bytes += try event(7, record: true) }
            try bytes.write(to: file)
            let scanner = LocalLogScanner(source: .codex, roots: [logs], cacheURL: cache)
            scanner.dayContextForTests = context("America/New_York")
            let initial = scanner.scanResult(now: now)
            let canonical = cache.appendingPathComponent("activity-codex.day-v1.plist")
            var state = try PropertyListDecoder().decode(LocalLogScanner.Cache.self, from: Data(contentsOf: canonical))
            let key = file.lastPathComponent
            check(state.files.count == 1 && state.files[key] != nil, "Codex owns the synthetic session by its stable file name")
            let originalState = state.files[key]!
            for fallback in [false, true] {
                var raw = try legacy(fallback ? originalState.fallback : originalState.ledger)
                if let models = raw.days.values.first { raw.days = ["2569-10-12": models]; raw.legacyDayLabels = ["2569-10-12"] }
                if fallback { state.files[key]!.fallback = raw } else { state.files[key]!.ledger = raw }
            }
            state.dayStorageVersion = nil
            let original = cache.appendingPathComponent("activity-codex.plist")
            let originalBytes = try PropertyListEncoder().encode(state); try originalBytes.write(to: original)
            try manager.removeItem(at: canonical)
            check(scanner.scanResult(now: now).bytesRead == 0, "Codex day migration retains consumed offsets")
            scanner.dayContextForTests = context("Asia/Kathmandu")
            let recovered = scanner.recoverDays(maximumBytes: 1_024 * 1_024, now: now)
            let after = try PropertyListDecoder().decode(LocalLogScanner.Cache.self, from: Data(contentsOf: canonical))
            let owned = after.files[key]!
            check(recovered.ledger.observedTotal == initial.ledger.observedTotal && !recovered.ledger.hasUnresolvedDays,
                  "Codex record selection and fallback reconstruct exactly")
            check(owned.offset == originalState.offset && owned.checkpoint == originalState.checkpoint
                  && owned.fileID == originalState.fileID && owned.lastTotal == originalState.lastTotal
                  && owned.usesRecords == originalState.usesRecords && after.seen == state.seen,
                  "Day recovery preserves Codex cursor, selection, cumulative baseline and reservations")
            check(owned.fallback.dayBuckets.values.allSatisfy { $0.context.reconstruction }, "Fallback ownership is reconstructed independently")
            let handle = try FileHandle(forWritingTo: file); try handle.seekToEnd()
            try handle.write(contentsOf: event(9, record: records)); try handle.close()
            let appended = scanner.scanResult(now: now)
            check(appended.ledger.observedTotal == initial.ledger.observedTotal + 12, "Append after recovery counts inclusive input plus output once")
            check(appended.ledger.accountingRawEvidence?.first?.observedTotal == (initial.ledger.accountingRawEvidence?.first?.observedTotal ?? 0) + 13,
                  "Frozen raw accounting preserves the original observation while projection removes the duplicated write")
            try manager.removeItem(at: file)
            let missing = scanner.scanResult(now: now)
            check(missing.ledger.observedTotal == appended.ledger.observedTotal, "Removed reconstructed source retains archived observations")
            check(scanner.recoverDays(maximumBytes: 1_024 * 1_024, now: now).bytesRead == 0, "Unavailable archived ownership is not invented")
            check((try? Data(contentsOf: original)) == originalBytes, "Codex original bytes remain immutable")
        }
    }
    static func migrationFailure(_ root: URL) throws {
        let directory = root.appendingPathComponent("failed"), logs = root.appendingPathComponent("empty")
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        try manager.createDirectory(at: logs, withIntermediateDirectories: true)
        var cache = LocalLogScanner.Cache(); cache.archive.days["unresolved"] = ["synthetic": counts]
        let original = directory.appendingPathComponent("activity-claude.plist")
        let bytes = try PropertyListEncoder().encode(cache); try bytes.write(to: original)
        let scanner = LocalLogScanner(source: .claude, roots: [logs], cacheURL: directory)
        scanner.beforePublishingDayCache = { try! Data("race".utf8).write(to: original) }
        let result = scanner.scanResult(now: now)
        check(result.issues.contains { $0.contains("Could not save") }, "source race refuses publication")
        check(!manager.fileExists(atPath: directory.appendingPathComponent("activity-claude.day-v1.plist").path), "failed migration does not publish canonical")
        check((try? Data(contentsOf: original)) == Data("race".utf8), "racing source is never overwritten")
    }
    static func migrationRetries(_ root: URL) throws {
        for source in [LocalLogScanner.Source.claude, .codex] {
            for restart in [false, true] {
                for publicationFailure in [false, true] {
                    let directory = root.appendingPathComponent("retry-\(source.rawValue)-\(restart)-\(publicationFailure)")
                    let logs = directory.appendingPathComponent("logs")
                    try manager.createDirectory(at: logs, withIntermediateDirectories: true)
                    let original = directory.appendingPathComponent("activity-\(source.rawValue).plist")
                    let target = directory.appendingPathComponent("activity-\(source.rawValue).day-v1.plist")
                    var first = LocalLogScanner.Cache(); first.archive.days["first"] = ["synthetic": counts]
                    var next = LocalLogScanner.Cache(); next.archive.days["next"] = ["synthetic": counts]
                    var latest = LocalLogScanner.Cache(); latest.archive.days["latest"] = ["synthetic": counts]
                    let a = try PropertyListEncoder().encode(first), b = try PropertyListEncoder().encode(next)
                    let c = try PropertyListEncoder().encode(latest)
                    try a.write(to: original)
                    var scanner = LocalLogScanner(source: source, roots: [logs], cacheURL: directory)
                    scanner.beforePublishingDayCache = {
                        if publicationFailure { try! manager.createDirectory(at: target, withIntermediateDirectories: true) }
                        else { try! b.write(to: original) }
                    }
                    check(scanner.scanResult(now: now).issues.contains { $0.contains("Could not save") }, "initial publication failure is explicit")
                    if publicationFailure { try manager.removeItem(at: target); try b.write(to: original) }
                    scanner.beforePublishingDayCache = { try! c.write(to: original) }
                    check(scanner.scanResult(now: now).issues.contains { $0.contains("Could not save") }, "second source generation also remains unpublished during a race")
                    if restart { scanner = LocalLogScanner(source: source, roots: [logs], cacheURL: directory) }
                    else { scanner.beforePublishingDayCache = nil }
                    let result = scanner.scanResult(now: now)
                    check(!result.issues.contains { $0.contains("Could not save") } && result.bytesRead == 0, "changed-source migration retries without replay")
                    let retained = result.ledger.accountingRawEvidence?.first ?? result.ledger
                    check(retained.days["latest"]?["synthetic"] == counts && retained.overlappingLegacyDays["first"]?["synthetic"] == counts
                          && retained.overlappingLegacyDays["next"]?["synthetic"] == counts,
                          "prior source remains separate when ownership is uncertain")
                    check((try? Data(contentsOf: original)) == c, "migration never changes current legacy bytes")
                    check((try? Data(contentsOf: original.appendingPathExtension("original-day-migration"))) == a, "first backup is immutable")
                    check((try? Data(contentsOf: ActivityMigrationBackup.generationURL(original, bytes: b))) == b, "advanced generation has verified immutable bytes")
                    check((try? Data(contentsOf: ActivityMigrationBackup.generationURL(original, bytes: c))) == c, "latest generation has verified immutable bytes")
                    let warm = LocalLogScanner(source: source, roots: [logs], cacheURL: directory)
                    check(warm.scanResult(now: now).bytesRead == 0, "warm migrated restart reads no usage bytes")
                    let recovered = warm.recoverDays(maximumBytes: 1, now: now)
                    check((recovered.ledger.accountingRawEvidence?.first ?? recovered.ledger).overlappingLegacyDays["first"]?["synthetic"] == counts, "recovery early return includes retained overlap")
                    let lock = Darwin.open(directory.appendingPathComponent("activity-\(source.rawValue).day-v1.lock").path, O_RDWR)
                    check(lock >= 0 && flock(lock, LOCK_EX | LOCK_NB) == 0, "synthetic cache lock acquired")
                    let busy = warm.scanResult(now: now)
                    flock(lock, LOCK_UN); Darwin.close(lock)
                    check(!busy.authoritativeDayHistory && (busy.ledger.accountingRawEvidence?.first ?? busy.ledger).overlappingLegacyDays["first"]?["synthetic"] == counts,
                          "busy-cache early return includes retained overlap")
                }
            }
        }
        let collision = root.appendingPathComponent("collision.plist")
        let a = Data("original".utf8), b = Data("advanced".utf8), conflicting = Data("collision".utf8)
        try ActivityMigrationBackup.preserve(collision, bytes: a)
        let target = ActivityMigrationBackup.generationURL(collision, bytes: b)
        try conflicting.write(to: target)
        do { try ActivityMigrationBackup.preserve(collision, bytes: b); check(false, "digest collision must refuse") }
        catch { }
        check((try? Data(contentsOf: target)) == conflicting && (try? Data(contentsOf: collision.appendingPathExtension("original-day-migration"))) == a,
              "collision refusal preserves both existing backup files")
        let bounded = root.appendingPathComponent("bounded-generations.plist")
        for generation in 0..<ActivityMigrationBackup.maximumGenerations {
            try ActivityMigrationBackup.preserve(bounded, bytes: Data("generation-\(generation)".utf8))
        }
        do {
            try ActivityMigrationBackup.preserve(bounded, bytes: Data("one-too-many".utf8))
            check(false, "migration generation capacity must refuse explicitly")
        } catch { }
        check((try? Data(contentsOf: bounded.appendingPathExtension("original-day-migration"))) == Data("generation-0".utf8),
              "capacity refusal never replaces the first backup")
    }

    @MainActor static func cursorMigrationRetries(_ root: URL) async throws {
        struct SavedCursor: Codable {
            var ledger: ActivityLedger
            var fetchedThrough: Date? = nil
            var coveredSince: Date? = nil
            var bucketVersion: Int? = 3
        }
        for restart in [false, true] {
            for publicationFailure in [false, true] {
                let directory = root.appendingPathComponent("cursor-retry-\(restart)-\(publicationFailure)")
                try manager.createDirectory(at: directory, withIntermediateDirectories: true)
                let original = directory.appendingPathComponent("activity-cursor.plist")
                let target = directory.appendingPathComponent("activity-cursor.day-v1.plist")
                var first = ActivityLedger(); first.days["first"] = ["synthetic": counts]
                var next = ActivityLedger(); next.days["next"] = ["synthetic": counts]
                var latest = ActivityLedger(); latest.days["latest"] = ["synthetic": counts]
                let a = try PropertyListEncoder().encode(SavedCursor(ledger: first))
                let b = try PropertyListEncoder().encode(SavedCursor(ledger: next))
                let c = try PropertyListEncoder().encode(SavedCursor(ledger: latest))
                try a.write(to: original)
                func makeStore() -> ActivityStore {
                    let preferences = UserDefaults(suiteName: "cursor-migration-\(UUID().uuidString)")!
                    return ActivityStore(accounts: AccountCache(preferences: preferences), preferences: preferences, cacheDirectory: directory,
                        readCursor: { _ in fatalError("Legacy migration fixture must never request provider activity") })
                }
                var store = makeStore()
                await store.waitForCursorHistoryForTests()
                store.beforePublishingCursorDayCacheForTests = {
                    if publicationFailure { try! FileManager.default.createDirectory(at: target, withIntermediateDirectories: true) }
                    else { try! b.write(to: original) }
                }
                store.saveCursorCacheForTests(); await store.waitForCursorCacheForTests()
                check(store.cursorPersistenceWarning != nil, "Cursor failed publication remains explicit")
                if publicationFailure { try manager.removeItem(at: target); try b.write(to: original) }
                store.beforePublishingCursorDayCacheForTests = { try! c.write(to: original) }
                store.saveCursorCacheForTests(); await store.waitForCursorCacheForTests()
                check(store.cursorPersistenceWarning != nil, "Cursor preserves an intermediate generation during a second source race")
                if restart { store = makeStore(); await store.waitForCursorHistoryForTests() }
                else { store.beforePublishingCursorDayCacheForTests = nil }
                store.saveCursorCacheForTests(); await store.waitForCursorCacheForTests()
                check(store.cursorPersistenceWarning == nil, "Cursor migration can retry after source advancement")
                let raw = restart ? "latest" : "first", overlap = restart ? "first" : "latest"
                check(store.cursor.days[raw]?["synthetic"] == counts && store.cursor.overlappingLegacyDays[overlap]?["synthetic"] == counts
                      && store.cursor.overlappingLegacyDays["next"]?["synthetic"] == counts,
                      "Cursor changed source remains separate from loaded and fetched history")
                check((try? Data(contentsOf: original)) == c && (try? Data(contentsOf: original.appendingPathExtension("original-day-migration"))) == a,
                      "Cursor retry preserves source and first backup bytes")
                check((try? Data(contentsOf: ActivityMigrationBackup.generationURL(original, bytes: b))) == b, "Cursor advanced generation is verified")
                let warm = makeStore(); await warm.waitForCursorHistoryForTests()
                check(warm.cursor.days[raw]?["synthetic"] == counts && warm.cursor.overlappingLegacyDays[overlap]?["synthetic"] == counts
                      && warm.cursor.overlappingLegacyDays["next"]?["synthetic"] == counts,
                      "Cursor migrated evidence survives a fresh process")
            }
        }
    }

    @MainActor static func queuedCursorMigration(_ root: URL) async throws {
        struct SavedCursor: Codable { var ledger: ActivityLedger; var bucketVersion = 3 }
        let directory = root.appendingPathComponent("cursor-queued-migration")
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let original = directory.appendingPathComponent("activity-cursor.plist")
        var old = ActivityLedger(); old.days["original"] = ["synthetic": counts]
        var advanced = ActivityLedger(); advanced.days["advanced"] = ["synthetic": counts]
        advanced.projects["advanced"] = ["Synthetic": 13]; advanced.dailyTotalsOnly["raw-zero"] = 0
        let a = try PropertyListEncoder().encode(SavedCursor(ledger: old))
        let b = try PropertyListEncoder().encode(SavedCursor(ledger: advanced))
        try a.write(to: original)
        let preferences = UserDefaults(suiteName: "cursor-queued-\(UUID().uuidString)")!
        let store = ActivityStore(accounts: AccountCache(preferences: preferences), preferences: preferences, cacheDirectory: directory,
                        readCursor: { _ in fatalError("Legacy migration fixture must never request provider activity") })
        await store.waitForCursorHistoryForTests()
        try b.write(to: original)
        let started = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        store.beforePublishingCursorDayCacheForTests = {
            started.signal()
            precondition(release.wait(timeout: .now() + 30) == .success, "queued migration barrier timed out")
        }
        store.saveCursorCacheForTests()
        let reachedBarrier = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: started.wait(timeout: .now() + 30) == .success)
            }
        }
        check(reachedBarrier, "first queued migration reached publication barrier")
        store.beforePublishingCursorDayCacheForTests = nil
        // Capture a second generation before the first can publish or deliver its
        // MainActor completion. Its fetched ledger must remain the newest one.
        var newest = old; newest.days["new-fetched"] = ["synthetic": counts]
        store.load(local: [:], cursor: newest, at: now)
        store.saveCursorCacheForTests()
        release.signal()
        await store.waitForCursorCacheForTests()
        func verify(_ ledger: ActivityLedger) {
            check(ledger.days["new-fetched"]?["synthetic"] == counts, "queued carry-forward never replaces the newest fetched ledger")
            check(ledger.overlappingLegacyDays["advanced"]?["synthetic"] == counts
                && ledger.overlappingLegacyProjects["advanced"]?["Synthetic"] == 13
                && ledger.overlappingLegacyTotals["raw-zero"] == 0,
                  "queued save retains all successfully published legacy overlap dimensions")
        }
        check(store.cursorPersistenceWarning == nil, "latest queued save reports its own successful publication")
        verify(store.cursor)
        let restarted = ActivityStore(accounts: AccountCache(preferences: preferences), preferences: preferences, cacheDirectory: directory,
                        readCursor: { _ in fatalError("Legacy migration fixture must never request provider activity") })
        await restarted.waitForCursorHistoryForTests()
        verify(restarted.cursor)
        check((try? Data(contentsOf: original)) == b && (try? Data(contentsOf: original.appendingPathExtension("original-day-migration"))) == a,
              "queued publication preserves current source and original migration bytes")
    }

    static func changedOwnership(_ root: URL) throws {
        let logs = root.appendingPathComponent("changed-owner-logs"), cache = root.appendingPathComponent("changed-owner-cache")
        try manager.createDirectory(at: logs, withIntermediateDirectories: true)
        try line("owned").write(to: logs.appendingPathComponent("synthetic.jsonl"))
        let scanner = LocalLogScanner(source: .claude, roots: [logs], cacheURL: cache)
        _ = scanner.scanResult(now: now)
        let canonical = cache.appendingPathComponent("activity-claude.day-v1.plist")
        var saved = try PropertyListDecoder().decode(LocalLogScanner.Cache.self, from: Data(contentsOf: canonical))
        let key = saved.files.keys.first!
        saved.files[key]!.ledger = try legacy(saved.files[key]!.ledger)
        saved.dayRecoveryPrefixes = [key: saved.files[key]!]
        let label = saved.files[key]!.ledger.days.keys.first!
        saved.files[key]!.ledger.days[label]!["synthetic"] = TokenCounts()
        saved.files[key]!.ledger.projects = [:]
        try PropertyListEncoder().encode(saved).write(to: canonical)
        let result = scanner.recoverDays(maximumBytes: 1_024 * 1_024, now: now)
        check(result.issues.contains { $0.contains("could not prove conservation") }, "A stale ownership checkpoint cannot subtract changed raw evidence")
        check(result.ledger.dayBuckets.isEmpty && result.ledger.observedTotal == 0 && result.ledger.hasUnresolvedDays,
              "Failed owned replacement preserves explicit raw zero evidence")
    }
    static func competingRecovery(_ root: URL) throws {
        let logs = root.appendingPathComponent("lock-logs"), cache = root.appendingPathComponent("lock-cache")
        try manager.createDirectory(at: logs, withIntermediateDirectories: true)
        try line("lock-one").write(to: logs.appendingPathComponent("synthetic.jsonl"))
        let scanner = LocalLogScanner(source: .claude, roots: [logs], cacheURL: cache)
        _ = scanner.scanResult(now: now)
        let url = cache.appendingPathComponent("activity-claude.day-v1.plist")
        let bytes = try Data(contentsOf: url)
        let lock = Darwin.open(cache.appendingPathComponent("activity-claude.day-v1.lock").path, O_RDWR)
        check(lock >= 0 && flock(lock, LOCK_EX | LOCK_NB) == 0, "synthetic competing cache writer acquired")
        defer { flock(lock, LOCK_UN); Darwin.close(lock) }
        let result = scanner.recoverDays(now: now)
        check(result.bytesRead == 0 && !result.authoritativeDayHistory && result.issues.contains { $0.contains("busy") }, "competing recovery defers without usage replay")
        check((try? Data(contentsOf: url)) == bytes, "competing recovery preserves canonical bytes")
    }
    static func scanContextCapture(_ root: URL) throws {
        let logs = root.appendingPathComponent("capture-logs"), cache = root.appendingPathComponent("capture-cache")
        try manager.createDirectory(at: logs, withIntermediateDirectories: true)
        try (line("capture-one") + line("capture-two")).write(to: logs.appendingPathComponent("synthetic.jsonl"))
        let scanner = LocalLogScanner(source: .claude, roots: [logs], cacheURL: cache)
        scanner.dayContextForTests = context("America/New_York")
        scanner.beforeReadingSnapshot = { scanner.dayContextForTests = context("Asia/Kathmandu") }
        let first = scanner.scanResult(now: now)
        check(Set(first.ledger.dayBuckets.values.map { $0.context.timeZone }) == ["America/New_York"], "context is captured once before scan parsing")
        scanner.beforeReadingSnapshot = nil
        let next = scanner.scanResult(now: now.addingTimeInterval(60))
        check(next.bytesRead == 0 && next.ledger.dayBuckets == first.ledger.dayBuckets, "changed preferences never replay or reinterpret prior metadata")
    }
    static func cursorContextCapture() async throws {
        let payload = Data(#"{"sub":"synthetic|context-test"}"#.utf8).base64EncodedString()
        let session = CursorSession(accessToken: "synthetic.\(payload).synthetic")!
        var basis = context("America/New_York"), pages = 0, captures = 0
        var client = CursorClient()
        client.loadSession = { _ in session }
        client.activityDayContextForTests = { captures += 1; return basis }
        client.activityTransport = { _, _, _ in
            pages += 1; basis = context("Asia/Kathmandu")
            let event: [String: Any] = ["timestamp": now.addingTimeInterval(Double(-pages * 60)).timeIntervalSince1970,
                "model": "synthetic", "tokenUsage": ["inputTokens": 7]]
            return (try JSONSerialization.data(withJSONObject: ["totalUsageEventsCount": 2, "usageEventsDisplay": [event]]), 200)
        }
        let result = try await client.readActivity(since: now.addingTimeInterval(-3600), now: now)
        check(pages == 2 && captures == 1 && result.observedTotal == 14, "paged fetch captures one grouping context")
        check(Set(result.dayBuckets.values.map { $0.context.timeZone }) == ["America/New_York"], "midfetch timezone change does not split the transaction")
    }
    @MainActor static func readerIntegration() throws {
        let preferences = UserDefaults(suiteName: "day-context-\(UUID().uuidString)")!
        let store = ActivityStore(accounts: AccountCache(preferences: preferences), preferences: preferences, cacheDirectory: nil)
        let recorded = record(now, context: .current)
        let bucket = recorded.dayBuckets.values.first!
        store.deviceScope = "local"
        store.load(local: [.claude: recorded], cursor: ActivityLedger(), at: now)
        let bars = store.burnBars(enabled: [.claude], since: bucket.start, bucketMinutes: 1440, byModel: false)
        check(bars.count == 1 && bars[0].start == bucket.start && bars[0].tokens == 13,
              "actual daily bars use recorded absolute bounds")
        var raw = try legacy(recorded)
        raw.days["2026-02-30"] = ["synthetic": TokenCounts()]
        let run = ActivityCoverageInterval(since: bucket.start, through: now)
        store.load(local: [.claude: raw], cursor: ActivityLedger(), at: now,
                   coverage: [.claude: ActivityCoverage(status: "complete", daily: run, hourly: run, fine: run)])
        check(store.daily(enabled: [.claude]).isEmpty && store.knownDays(enabled: [.claude], now: now, days: 7).isEmpty,
              "raw legacy labels cannot certify dates or idle days through the actual store")
        check(store.coverage(enabled: [.claude], since: bucket.start, through: now, bucketMinutes: 60, now: now).contains(since: bucket.start, through: now),
              "independent UTC evidence survives unresolved days")
        check(store.retainedDayRows(enabled: [.claude]).contains { $0.label == "2026-02-30" }, "raw zero label remains inspectable")

        func packet(_ activity: [String: Any]) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["schema": "ai-meter.snapshot/1", "generated_at": "2026-10-13T18:00:00Z",
                "device": ["id": "synthetic", "name": "Synthetic", "platform": "macos"], "providers": [], "activity": activity])
        }
        let client = SyncClient(ownID: "receiver", cacheDirectory: nil)
        let old = try packet(["device": ["legacy": ["claude": ["synthetic": ["input": 5]]]]])
        check(client.ingest(old, from: "synthetic.example.ts.net", fetchedAt: now), "legacy peer accepted as unresolved")
        let good = try packet(["day_history_version": 1, "device_day_history": ["claude": recorded.dayHistoryWire]])
        check(client.ingest(good, from: "synthetic.example.ts.net", fetchedAt: now), "qualified peer accepted")
        check(client.peers["synthetic"]?.ledgers[.claude]?.priorPublisherDays["legacy"]?["synthetic"]?.input == 5,
              "receiver-only older publisher evidence survives upgrade separately")
        for field in ["device_hours", "device_fine", "device_hour_models", "device_hour_projects", "device_fine_projects"] {
            let key = (field.contains("fine") ? fineKey(now) : hourKey(now)) + "Z"
            let value: Any = field == "device_hours" ? 7 : ["synthetic": 7]
            let partial = try packet(["day_history_version": 1, "device_day_history": [:], field: [key: ["claude": value]]])
            check(client.ingest(partial, from: "synthetic.example.ts.net", fetchedAt: now), "UTC-only qualified packet accepted")
            check(client.peers["synthetic"]?.ledgers[.claude]?.dayBuckets == recorded.dayBuckets,
                  "Omitted provider full set never retracts retained civil data")
        }
        let downgraded = try packet(["device": ["downgraded": ["claude": ["synthetic": ["input": 9]]]],
                                     "device_projects": ["project-only": ["claude": ["Synthetic": 4]]]])
        check(client.ingest(downgraded, from: "synthetic.example.ts.net", fetchedAt: now), "Downgraded publisher observation retained")
        check(client.ingest(good, from: "synthetic.example.ts.net", fetchedAt: now), "Publisher re-upgrade accepted")
        check(client.peers["synthetic"]?.ledgers[.claude]?.priorPublisherDays["downgraded"]?["synthetic"]?.input == 9
              && client.peers["synthetic"]?.ledgers[.claude]?.priorPublisherProjects["project-only"]?["Synthetic"] == 4,
              "Re-upgrade cannot erase independent receiver observations")
        var malformed: [[String: Any]] = [["daySchema": 1]]
        for field in ["days", "projects", "dailyTotalsOnly", "dayBuckets"] {
            var missing = recorded.dayHistoryWire as! [String: Any]; missing[field] = nil; malformed.append(missing)
            missing = recorded.dayHistoryWire as! [String: Any]; missing[field] = NSNull(); malformed.append(missing)
            missing = recorded.dayHistoryWire as! [String: Any]; missing[field] = []; malformed.append(missing)
        }
        for history in malformed {
            let invalid = try packet(["day_history_version": 1, "device_day_history": ["claude": history]])
            check(!client.ingest(invalid, from: "synthetic.example.ts.net", fetchedAt: now), "Truncated/null/wrong-shaped authoritative sets are refused")
            check(client.peers["synthetic"]?.ledgers[.claude]?.dayBuckets == recorded.dayBuckets, "Malformed set preserves last-good history")
        }
        let malformedAccount = try packet(["day_history_version": 1, "device_day_history": [:],
                                           "account_day_history": ["cursor": ["daySchema": 1]]])
        check(!client.ingest(malformedAccount, from: "synthetic.example.ts.net", fetchedAt: now),
              "Malformed account full sets cannot bypass the wire contract")
        var bad = recorded.dayHistoryWire as! [String: Any]; bad["days"] = [:]
        let invalid = try packet(["day_history_version": 1, "device_day_history": ["claude": bad]])
        check(!client.ingest(invalid, from: "synthetic.example.ts.net", fetchedAt: now), "inconsistent ownership refused")
        check(client.peers["synthetic"]?.ledgers[.claude]?.dayBuckets == recorded.dayBuckets, "refusal preserves last-good peer")
        let retract = try packet(["day_history_version": 1, "device_day_history": ["claude": ActivityLedger().dayHistoryWire]])
        check(client.ingest(retract, from: "synthetic.example.ts.net", fetchedAt: now), "explicit full-set retraction accepted")
        check(client.peers["synthetic"]?.ledgers[.claude]?.dayBuckets.isEmpty == true
              && client.peers["synthetic"]?.ledgers[.claude]?.priorPublisherDays["legacy"] != nil
              && client.peers["synthetic"]?.ledgers[.claude]?.priorPublisherDays["downgraded"] != nil, "retraction retains independent prior publisher evidence")
    }
    @MainActor static func peerAccountRetention(_ root: URL) async throws {
        func require(_ value: @autoclosure () throws -> Bool, _ message: String) throws { let result = try value(); check(result, message) }
        let directory = root.appendingPathComponent("peer-account-cache")
        let client = SyncClient(ownID: "receiver", cacheDirectory: directory, clock: { now })
        await client.waitForHistoryForTests()
        func packet(_ id: String, history: Any? = nil, legacy: [String: Any]? = nil, readAt: Date? = nil) throws -> Data {
            var activity: [String: Any] = ["day_history_version": 1, "device_day_history": [:], "history_state": ["cursor": "loading"]]
            if let history { activity["account_day_history"] = ["cursor": history] }
            if let legacy { activity = ["account": ["cursor": legacy]] }
            if let readAt { activity["account_day_read_at"] = ["cursor": readAt.timeIntervalSince1970] }
            return try JSONSerialization.data(withJSONObject: ["schema": "ai-meter.snapshot/1", "generated_at": now.timeIntervalSince1970,
                "device": ["id": id, "name": id, "platform": "macos"], "providers": [], "activity": activity])
        }
        let source = record(now, context: .current)
        try require(client.ingest(try packet("one", legacy: ["old": ["synthetic": ["input": 9]]]), from: "one.example.ts.net", fetchedAt: now), "Legacy account events retained separately")
        try require(client.ingest(try packet("one", history: source.dayHistoryWire, readAt: now), from: "one.example.ts.net", fetchedAt: now), "Qualified account dataset accepted")
        let before = client.peers["one"]!.accountActivity[.cursor]!
        check(before.ledger.priorPublisherDays["old"]?["synthetic"]?.input == 9 && before.reportedReadAt == now, "Account upgrade preserves receiver evidence and reported read time")
        try require(client.ingest(try packet("one"), from: "one.example.ts.net", fetchedAt: now), "Loading/omitted account source accepted")
        check(client.peers["one"]!.accountActivity[.cursor] == before, "Omission keeps prior full set and its read time")
        try require(client.ingest(try packet("two", history: source.dayHistoryWire), from: "two.example.ts.net", fetchedAt: now), "Second device retained independently")
        let preferences = UserDefaults(suiteName: "peer-account-\(UUID().uuidString)")!
        let store = ActivityStore(accounts: AccountCache(preferences: preferences), preferences: preferences, cacheDirectory: nil)
        store.load(local: [:], cursor: ActivityLedger(), at: now)
        store.peers = Array(client.peers.values)
        store.deviceScope = "all"
        let inputs = store.retainedDayInputs(enabled: [.cursor]).filter { $0.source.contains("[one]") || $0.source.contains("[two]") }
        check(inputs.count == 2 && inputs.allSatisfy { $0.ledger?.observedTotal == 13 }, "Same account-wide events on two devices are distinct datasets, never summed")
        let rows = ActivityStore.prepareRetainedDayRows(inputs)
        check(rows.allSatisfy { $0.basis.contains("Account identity and workspace unknown") }, "Current quota identity is never attached to event history")
        check(store.daily(enabled: [.cursor]).isEmpty, "Peer account datasets never enter local dated charts")
        store.deviceScope = "peer:one"
        check(store.retainedDayInputs(enabled: [.cursor]).count == 1 && store.daily(enabled: [.cursor]).isEmpty, "Device filter selects evidence source without claiming device usage")
        await client.waitForHistoryForTests()
        let restarted = SyncClient(ownID: "receiver", cacheDirectory: directory, clock: { now })
        await restarted.waitForHistoryForTests()
        check(restarted.peers["one"]?.accountActivity == client.peers["one"]?.accountActivity, "Account metadata survives peer archive restart")
        check(restarted.peers["one"]?.accounts.isEmpty == true && restarted.peerIDByHost.isEmpty && restarted.lastAttemptAt == nil,
              "Archived account events do not revive quotas or successful contact freshness")
        let downgraded = try packet("one", legacy: ["rollback": ["synthetic": ["input": 3]]])
        check(restarted.ingest(downgraded, from: "one.example.ts.net", fetchedAt: now), "Older account publisher retained")
        var corrected = ActivityLedger(); corrected.add(now, model: "synthetic", TokenCounts(input: 2), now: now)
        try require(restarted.ingest(try packet("one", history: corrected.dayHistoryWire), from: "one.example.ts.net", fetchedAt: now), "Account correction accepted")
        let correction = restarted.peers["one"]!.accountActivity[.cursor]!
        check(correction.ledger.observedTotal == 2 && correction.ledger.priorPublisherDays["rollback"]?["synthetic"]?.input == 3
              && correction.reportedReadAt == nil, "Producer correction retains independent rollback evidence without guessing missing read time")
        try require(!restarted.ingest(try packet("one", history: ["daySchema": 1]), from: "one.example.ts.net", fetchedAt: now), "Malformed account full set rejected")
        check(restarted.peers["one"]!.accountActivity[.cursor] == correction, "Malformed account metadata preserves last-good set")
        try require(restarted.ingest(try packet("one", history: ActivityLedger().dayHistoryWire), from: "one.example.ts.net", fetchedAt: now), "Explicit successful empty account set retracts producer observations")
        let empty = restarted.peers["one"]!.accountActivity[.cursor]!.ledger
        check(empty.dayBuckets.isEmpty && empty.priorPublisherDays["old"] != nil && empty.priorPublisherDays["rollback"] != nil,
              "Retraction does not erase independent receiver account evidence")
        // Earlier peer archives lack the optional account lane entirely.
        let encoded = try PropertyListEncoder().encode(PeerActivityArchive(client.peers["two"]!))
        var oldArchive = try PropertyListSerialization.propertyList(from: encoded, format: nil) as! [String: Any]
        oldArchive["accountActivity"] = nil
        let legacyBytes = try PropertyListSerialization.data(fromPropertyList: oldArchive, format: .binary, options: 0)
        let legacyArchive = try PropertyListDecoder().decode(PeerActivityArchive.self, from: legacyBytes)
        check(legacyArchive.peer.accountActivity.isEmpty, "Old peer archives remain readable without inventing account history")
        await restarted.waitForHistoryForTests()
    }
    @MainActor static func observedStreakInvalidation() {
        let suite = "day-streak-\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let accounts = AccountCache(preferences: preferences)
        let store = ActivityStore(accounts: accounts, preferences: preferences, cacheDirectory: nil,
            scanLocal: { _ in fatalError("No scans") }, readCodexUsage: { fatalError("No provider requests") },
            readCursor: { _ in fatalError("No provider requests") }, clock: { now })
        store.scope = .claude; store.deviceScope = "local"
        var ledger = ActivityLedger()
        for back in 0..<3 { ledger.add(daysAgo(back, from: now), model: "synthetic", counts, now: now) }
        store.load(local: [.claude: ledger], cursor: ActivityLedger(), at: now)
        check(store.observedStreak(enabled: [.claude], now: now) == 3, "Populated history retains its complete observed streak")
        check(store.observedStreak(enabled: [.claude], now: now.addingTimeInterval(15)) == 3, "A clock tick preserves the current streak")
        check(store.observedStreak(enabled: [.claude], now: daysAgo(-2, from: now)) == 0, "A civil day transition invalidates the streak")
        store.load(local: [.claude: record(now, context: .current)], cursor: ActivityLedger(), at: now)
        check(store.observedStreak(enabled: [.claude], now: now) == 1, "Changed observations invalidate the previous streak")
        check(store.observedStreak(enabled: [.codex], now: now) == 0, "Disabled or unselected providers cannot reuse another source streak")
        store.deviceScope = "peer:missing"
        check(store.observedStreak(enabled: [.claude], now: now) == 0, "A different device cannot inherit the local streak")
    }
    @MainActor static func main() async throws {
        observedStreakInvalidation()
        try calendars(); try unresolved(); replacement(); try readerIntegration()
        let root = manager.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("day-provenance-\(UUID().uuidString)")
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        try migrationAndRecovery(root); try codexRecovery(root); try migrationFailure(root); try migrationRetries(root); try await cursorMigrationRetries(root); try await queuedCursorMigration(root); try scanContextCapture(root); try competingRecovery(root); try changedOwnership(root); try await cursorContextCapture(); try await peerAccountRetention(root)
        print("Activity day provenance synthetic regressions passed")
    }
}
