import Foundation

@main enum RetainedDetailRecoveryTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static var checks = 0
    static let manager = FileManager.default

    struct Fixture {
        let root: URL
        let sources: URL
        let known: URL
        let frozen: URL
        let currentURL: URL
        let originalURL: URL
        let output: URL
        var options: RetainedDetailRecovery.Options {
            .init(current: currentURL, original: originalURL, roots: [sources], output: output)
        }
    }
    static func check(_ value: @autoclosure () -> Bool, _ message: String) {
        precondition(value(), message); checks += 1
    }
    static func event(_ id: String?, tokens: Int, time: Date) throws -> Data {
        var message: [String: Any] = ["model": "synthetic-model", "usage": ["input_tokens": tokens, "output_tokens": 0]]
        if let id { message["id"] = id }
        var data = try JSONSerialization.data(withJSONObject: ["type": "assistant", "timestamp": time.timeIntervalSince1970,
            "cwd": "/synthetic/project", "requestId": "synthetic-request", "message": message], options: [.sortedKeys])
        data.append(10)
        return data
    }
    static func load(_ url: URL) throws -> LocalLogScanner.Cache {
        try PropertyListDecoder().decode(LocalLogScanner.Cache.self, from: Data(contentsOf: url))
    }
    static func save(_ cache: LocalLogScanner.Cache, _ url: URL) throws {
        let encoder = PropertyListEncoder(); encoder.outputFormat = .binary
        try encoder.encode(cache).write(to: url)
    }

    static func fixture() throws -> Fixture {
        let root = manager.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let sources = root.appendingPathComponent("sources"), scanned = root.appendingPathComponent("scanned")
        try manager.createDirectory(at: sources, withIntermediateDirectories: true)
        var known = sources.appendingPathComponent("known.jsonl"), frozen = sources.appendingPathComponent("frozen.jsonl")
        let time = now.addingTimeInterval(-10 * 86_400)
        let shared = try event("shared", tokens: 7, time: time)
        try shared.write(to: known)
        try (shared + event("recovered-a", tokens: 11, time: time.addingTimeInterval(3_600))
             + event("recovered-b", tokens: 13, time: time.addingTimeInterval(7_200))).write(to: frozen)
        try manager.setAttributes([.modificationDate: now.addingTimeInterval(-100)], ofItemAtPath: known.path)
        try manager.setAttributes([.modificationDate: now.addingTimeInterval(-50)], ofItemAtPath: frozen.path)
        let scanner = LocalLogScanner(source: .claude, roots: [sources], cacheURL: scanned)
        let initial = scanner.scanResult(now: now)
        var current = try load(scanned.appendingPathComponent("activity-claude.day-v1.plist")), original = current
        guard let frozenKey = current.files.keys.first(where: { $0.hasSuffix("/frozen.jsonl") }),
              let knownKey = current.files.keys.first(where: { $0.hasSuffix("/known.jsonl") }) else {
            throw RetainedDetailRecovery.Failure("Synthetic scanner did not retain the expected source: \(initial.issues)")
        }
        known = URL(fileURLWithPath: knownKey); frozen = URL(fileURLWithPath: frozenKey)
        original.version = 7
        original.files[frozen.path]?.ledger.hours = [:]
        original.files[frozen.path]?.ledger.fine = [:]
        original.files[frozen.path]?.ledger.hourModels = [:]
        original.files[frozen.path]?.ledger.hourProjects = [:]
        original.files[frozen.path]?.ledger.fineProjects = [:]
        original.files[frozen.path]?.seen = nil
        original.files[frozen.path]?.seenComplete = nil
        current.archive.merge(original.files[frozen.path]!.contribution)
        current.archive.add(now.addingTimeInterval(-15 * 86_400), model: "archived-model", TokenCounts(input: 17), now: now, project: "Archived")
        current.seen.insert(stableHash("unrelated-archived-event"))
        current.files[frozen.path]?.ledger = ActivityLedger()
        current.files[frozen.path]?.seen = []
        current.files[frozen.path]?.suppressUnidentified = true
        current.unresolvedHistory = true
        let currentURL = root.appendingPathComponent("current.plist"), originalURL = root.appendingPathComponent("original.plist")
        try save(current, currentURL); try save(original, originalURL)
        return Fixture(root: root, sources: sources, known: known, frozen: frozen, currentURL: currentURL,
                       originalURL: originalURL, output: root.appendingPathComponent("output"))
    }

    static func refused(_ fixture: Fixture, contains reason: String) throws {
        let current = try Data(contentsOf: fixture.currentURL), original = try Data(contentsOf: fixture.originalURL)
        do {
            _ = try RetainedDetailRecovery.stage(fixture.options, now: now)
            preconditionFailure("Expected recovery refusal: \(reason)")
        } catch let error as RetainedDetailRecovery.Failure {
            check(error.description.contains(reason), "Recovery stopped at the expected guard")
        }
        let afterCurrent = try Data(contentsOf: fixture.currentURL), afterOriginal = try Data(contentsOf: fixture.originalURL)
        check(current == afterCurrent && original == afterOriginal, "Refusal leaves both input caches unchanged")
        check(!manager.fileExists(atPath: fixture.output.path), "Refusal publishes no staged cache")
    }

    static func success() throws {
        let f = try fixture(); defer { try? manager.removeItem(at: f.root) }
        let before = try load(f.currentURL), bytes = try Data(contentsOf: f.currentURL)
        let report = try RetainedDetailRecovery.stage(f.options, now: now)
        let repaired = try load(f.output.appendingPathComponent("activity-claude.day-v1.plist"))
        check(report.recoveredTokens == 24 && report.recoveredHourlyTokens == 24 && report.recoveredHours == 2,
              "Known duplicate ownership is excluded and only exact missing hourly detail is reconstructed")
        let restored = repaired.files[f.frozen.path]!.ledger
        check(restored.hourModels.values.flatMap { $0.values }.reduce(0, +) == 24
              && restored.hourProjects.values.flatMap { $0.values }.reduce(0, +) == 24,
              "Recovered hourly model and project dimensions exactly conserve tokens")
        check(report.cacheVersion == LocalLogScanner.Cache.version, "Current cache version remains readable by the app")
        check(report.recoveredIDs == 2 && report.preservedReservedIDs == 1, "Unrelated reservations remain intact")
        check(repaired.seen == before.seen && repaired.unresolvedHistory == before.unresolvedHistory, "Global dedup and unresolved status are preserved")
        check(RetainedDetailRecovery.sameHistory(RetainedDetailRecovery.combined(before), RetainedDetailRecovery.combined(repaired)),
              "Daily model vectors and project totals are unchanged")
        check(repaired.files[f.frozen.path]?.seen?.count == 2 && repaired.files[f.frozen.path]?.seenComplete == true,
              "Reconstructed event ownership is complete and attached to its source")
        let afterBytes = try Data(contentsOf: f.currentURL)
        check(afterBytes == bytes && !manager.fileExists(atPath: f.output.appendingPathComponent("DO-NOT-INSTALL.txt").path),
              "Successful staging leaves inputs unchanged and completes its output marker")
        let scanner = LocalLogScanner(source: .claude, roots: [f.sources], cacheURL: f.output)
        let first = scanner.scanResult(now: now), second = scanner.scanResult(now: now)
        let restart = LocalLogScanner(source: .claude, roots: [f.sources], cacheURL: f.output).scanResult(now: now)
        check(first.bytesRead == 0 && second.bytesRead == 0 && restart.bytesRead == 0, "Normal app reads and restart do not replay an owned prefix")
        check(first.ledger == RetainedDetailRecovery.combined(repaired) && first.ledger == second.ledger && second.ledger == restart.ledger,
              "Normal app reads and restart never duplicate reconstructed tokens")
        let twice = RetainedDetailRecovery.Options(current: f.output.appendingPathComponent("activity-claude.day-v1.plist"),
            original: f.originalURL, roots: [f.sources], output: f.root.appendingPathComponent("second-output"))
        do { _ = try RetainedDetailRecovery.stage(twice, now: now); preconditionFailure("Repair must not apply twice") }
        catch let error as RetainedDetailRecovery.Failure { check(error.description.contains("No eligible"), "Already repaired states are not recovered twice") }
    }

    static func reconciliationFailure() throws {
        let f = try fixture(); defer { try? manager.removeItem(at: f.root) }
        var original = try load(f.originalURL)
        let known = original.files[f.known.path]!.contribution
        original.files[f.frozen.path]?.ledger.merge(known)
        original.files[f.frozen.path]?.ledger.hours = [:]; original.files[f.frozen.path]?.ledger.fine = [:]
        try save(original, f.originalURL)
        try refused(f, contains: "does not exactly match")
    }

    static func ownershipFailures() throws {
        for scenario in ["overlap", "missing-global", "new-id", "archive-mismatch"] {
            let f = try fixture(); defer { try? manager.removeItem(at: f.root) }
            var current = try load(f.currentURL)
            let reason: String
            switch scenario {
            case "overlap": current.files["synthetic-other-file"] = current.files[f.known.path]; reason = "ownership overlaps"
            case "missing-global": current.seen.subtract(current.files[f.known.path]!.seen!); reason = "absent from global"
            case "new-id": current.seen.remove(stableHash("recovered-a|synthetic-request")); reason = "IDs are new"
            default:
                let day = current.archive.days.keys.max()!
                current.archive.projects[day, default: [:]]["Other", default: 0] += 1
                reason = "Archive contains different"
            }
            try save(current, f.currentURL); try refused(f, contains: reason)
        }
    }

    static func driftFailures() throws {
        for scenario in ["size", "inode", "checkpoint"] {
            let f = try fixture(); defer { try? manager.removeItem(at: f.root) }
            let original = try Data(contentsOf: f.frozen)
            let reason: String
            switch scenario {
            case "size": try (original + Data([10])).write(to: f.frozen); reason = "size or offset"
            case "inode": try original.write(to: f.frozen, options: .atomic); reason = "inode changed"
            default:
                let changed = String(decoding: original, as: UTF8.self).replacingOccurrences(of: "recovered-a", with: "recovered-z")
                try Data(changed.utf8).write(to: f.frozen); reason = "checkpoint changed"
            }
            try refused(f, contains: reason)
        }
    }

    static func invalidMetadata() throws {
        for scenario in ["malformed", "future", "unidentified"] {
            let f = try fixture(); defer { try? manager.removeItem(at: f.root) }
            let line: Data, reason: String
            switch scenario {
            case "malformed": line = Data("{\"usage\":\n".utf8); reason = "Malformed usage"
            case "future": line = try event("future", tokens: 3, time: now.addingTimeInterval(600)); reason = "Future usage"
            default: line = try event(nil, tokens: 3, time: now.addingTimeInterval(-100)); reason = "without an event identity"
            }
            try (Data(contentsOf: f.frozen) + line).write(to: f.frozen)
            let captured = try RetainedDetailRecovery.snapshot(f.frozen)
            for cacheURL in [f.currentURL, f.originalURL] {
                var cache = try load(cacheURL)
                cache.files[f.frozen.path]?.offset = captured.size
                cache.files[f.frozen.path]?.fileID = captured.inode
                cache.files[f.frozen.path]?.checkpoint = captured.checkpoint
                try save(cache, cacheURL)
            }
            try refused(f, contains: reason)
        }
    }

    static func legacyVersion() throws {
        let f = try fixture(); defer { try? manager.removeItem(at: f.root) }
        var current = try load(f.currentURL)
        current.version = 8
        current.archive.hourModels = [:]; current.archive.hourProjects = [:]; current.archive.fineProjects = [:]
        for key in current.files.keys {
            current.files[key]?.ledger.hourModels = [:]; current.files[key]?.ledger.hourProjects = [:]
            current.files[key]?.ledger.fineProjects = [:]
        }
        try save(current, f.currentURL)
        let report = try RetainedDetailRecovery.stage(f.options, now: now)
        let repaired = try load(f.output.appendingPathComponent("activity-claude.day-v1.plist"))
        check(report.cacheVersion == 8 && repaired.version == 8, "Legacy version remains marked for the scanner's safe dimension replay")
        check(repaired.files[f.frozen.path]!.ledger.hourProjects.values.flatMap { $0.values }.reduce(0, +) == 24,
              "Legacy repairs also recover named time detail")
    }

    static func main() throws {
        try success()
        try legacyVersion()
        try reconciliationFailure()
        try ownershipFailures()
        try driftFailures()
        try invalidMetadata()
        print("Retained detail recovery: \(checks) synthetic checks passed; inputs and real provider state were not changed.")
    }
}
