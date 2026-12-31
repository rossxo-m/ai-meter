import Foundation

/// Synthetic scanner transactions: checkpoint reuse must retain replacement and prefix evidence.
@main enum CheckpointReuseTests {
    static let now = ISO8601DateFormatter().date(from: "2026-10-01T18:00:00Z")!
    static let manager = FileManager.default

    struct Fixture {
        let logs: URL
        let caches: URL
        let source: LocalLogScanner.Source
        var scanner: LocalLogScanner { LocalLogScanner(source: source, roots: [logs], cacheURL: caches) }
        var cacheFile: URL { caches.appendingPathComponent("activity-\(source.rawValue).day-v1.plist") }
        func cache() throws -> LocalLogScanner.Cache {
            try PropertyListDecoder().decode(LocalLogScanner.Cache.self, from: Data(contentsOf: cacheFile))
        }
        func state() throws -> LocalLogScanner.FileState { try cache().files.values.first! }
    }

    static func fixture(_ root: URL, _ name: String, _ source: LocalLogScanner.Source) throws -> Fixture {
        let logs = root.appendingPathComponent(name + "-logs")
        try manager.createDirectory(at: logs, withIntermediateDirectories: true)
        return Fixture(logs: logs, caches: root.appendingPathComponent(name + "-cache"), source: source)
    }

    static func line(_ source: LocalLogScanner.Source, id: String, input: Int = 10, seconds: Double = -60) -> String {
        let stamp = ISO8601DateFormatter().string(from: now.addingTimeInterval(seconds))
        if source == .claude {
            return "{\"type\":\"assistant\",\"timestamp\":\"\(stamp)\",\"message\":{\"id\":\"\(id)\",\"model\":\"synthetic\",\"usage\":{\"input_tokens\":\(input),\"output_tokens\":2}}}\n"
        }
        return "{\"type\":\"token_usage_record\",\"timestamp\":\"\(stamp)\",\"payload\":{\"usage\":{\"input_tokens\":\(input),\"output_tokens\":2}}}\n"
    }

    static func write(_ text: String, _ file: URL) throws {
        try Data(text.utf8).write(to: file, options: .atomic)
        // Integral seconds survive Foundation's filesystem timestamp roundtrip exactly.
        try manager.setAttributes([.modificationDate: now.addingTimeInterval(-5)], ofItemAtPath: file.path)
    }
    static func append(_ text: String, _ file: URL) throws {
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
    }

    static func rewriteInPlace(_ text: String, _ file: URL) throws {
        let old = try manager.attributesOfItem(atPath: file.path)
        precondition((old[.size] as! NSNumber).intValue == text.utf8.count)
        let handle = try FileHandle(forWritingTo: file)
        try handle.write(contentsOf: Data(text.utf8))
        try handle.close()
        try manager.setAttributes([.modificationDate: old[.modificationDate]!], ofItemAtPath: file.path)
        let fresh = try manager.attributesOfItem(atPath: file.path)
        precondition(old[.systemFileNumber] as! NSNumber == fresh[.systemFileNumber] as! NSNumber)
        precondition(old[.modificationDate] as! Date == fresh[.modificationDate] as! Date)
    }

    static func warmCheckpointBudget(_ root: URL, enforce: Bool) throws {
        for source in [LocalLogScanner.Source.claude, .codex] {
            let f = try fixture(root, "warm-\(source.rawValue)", source)
            let count = 12
            for index in 0..<count {
                try write(line(source, id: "event-\(index)") + String(repeating: "{}\n", count: 5_000),
                          f.logs.appendingPathComponent("\(index).jsonl"))
            }
            let scanner = f.scanner
            let first = scanner.scanResult(now: now)
            let warm = scanner.scanResult(now: now.addingTimeInterval(60))
            precondition(warm.ledger == first.ledger && warm.bytesRead == 0 && warm.coverage == nil)
            let calls = scanner.checkpointReadCount
            let restarted = f.scanner
            let again = restarted.scanResult(now: now.addingTimeInterval(120))
            precondition(again.ledger == warm.ledger && again.bytesRead == 0 && again.coverage == nil)
            if enforce {
                precondition(calls <= 3 * count && restarted.checkpointReadCount <= 3 * count,
                             "Warm scans retain three independent observations without redundant checkpoint I/O")
            }
            print("Synthetic \(source.rawValue): \(count) unchanged files, \(calls) warm checkpoint calls, \(restarted.checkpointReadCount) after restart")
        }
    }

    static func sameMetadataReplacement(_ root: URL) throws {
        let f = try fixture(root, "same-metadata", .claude)
        let original = f.logs.appendingPathComponent("a.jsonl")
        let resumed = f.logs.appendingPathComponent("b.jsonl")
        try write(line(.claude, id: "shared"), original)
        try write(line(.claude, id: "shared"), resumed)
        try manager.setAttributes([.modificationDate: now.addingTimeInterval(-2)], ofItemAtPath: original.path)
        try manager.setAttributes([.modificationDate: now.addingTimeInterval(-1)], ofItemAtPath: resumed.path)
        let scanner = f.scanner
        precondition(scanner.scan(now: now).total(since: "") == 12)
        try rewriteInPlace(line(.claude, id: "unique", input: 20), original)
        let replaced = scanner.scanResult(now: now.addingTimeInterval(60))
        precondition(replaced.coverage == nil && replaced.ledger.total(since: "") == 34,
                     "Same inode, size and mtime cannot hide a replacement or prevent shared-ID ownership transfer")
        let cache = try f.cache()
        precondition(cache.files.first { $0.key.hasSuffix("/a.jsonl") }?.value.seen == [stableHash("unique|")])
        precondition(cache.files.first { $0.key.hasSuffix("/b.jsonl") }?.value.seen == [stableHash("shared|")])
        precondition(cache.seen == [stableHash("unique|"), stableHash("shared|")])
        precondition(f.scanner.scan(now: now.addingTimeInterval(120)) == replaced.ledger)
    }

    static func replacementRaces(_ root: URL) throws {
        for source in [LocalLogScanner.Source.claude, .codex] {
            for phase in ["upfront", "entry"] {
                for inPlace in [false, true] {
                    let f = try fixture(root, "race-\(source.rawValue)-\(phase)-\(inPlace)", source)
                    let file = f.logs.appendingPathComponent("a.jsonl")
                    try write(line(source, id: "event", input: 10), file)
                    let scanner = f.scanner
                    _ = scanner.scanResult(now: now)
                    let before = scanner.scanResult(now: now.addingTimeInterval(60))
                    let saved = try Data(contentsOf: f.cacheFile)
                    let mutation = {
                        let replacement = line(source, id: "event", input: 20)
                        if inPlace { try! rewriteInPlace(replacement, file) }
                        else { try! write(replacement, file) }
                    }
                    if phase == "upfront" { scanner.beforeReadingSnapshot = mutation }
                    else { scanner.afterValidatingSnapshot = { _ in mutation() } }
                    let raced = scanner.scanResult(now: now.addingTimeInterval(120))
                    precondition(raced.ledger == before.ledger && raced.coverageEvidence?.status == "partial")
                    precondition(raced.coverageEvidence?.dailyIntervals == before.coverageEvidence?.dailyIntervals)
                    precondition(raced.coverageEvidence?.hourlyIntervals == before.coverageEvidence?.hourlyIntervals)
                    precondition(raced.coverageEvidence?.fineIntervals == before.coverageEvidence?.fineIntervals)
                    let persisted = try Data(contentsOf: f.cacheFile)
                    precondition(persisted == saved, "A racing replacement cannot commit counts, dedup state or coverage")
                    let recovered = f.scanner.scanResult(now: now.addingTimeInterval(180))
                    precondition(recovered.coverage == nil && recovered.ledger.total(since: "") == 22)
                    precondition(f.scanner.scanResult(now: now.addingTimeInterval(240)).bytesRead == 0)
                }
            }
        }
    }

    static func retainedPrefixes(_ root: URL) throws {
        for source in [LocalLogScanner.Source.claude, .codex] {
            let f = try fixture(root, "prefix-\(source.rawValue)", source)
            let file = f.logs.appendingPathComponent("a.jsonl")
            let prefix = line(source, id: "first") + String(repeating: "{}\n", count: 6_000)
            try write(prefix, file)
            let scanner = f.scanner
            precondition(scanner.scan(now: now).total(since: "") == 12)
            let original = try f.state()
            // A large unfinished unrelated record changes full-file sample positions.
            let tail = "{\"synthetic\":\"" + String(repeating: "x", count: 24_000)
            try append(tail, file)
            precondition(scanner.scan(now: now).total(since: "") == 12)
            let incomplete = try f.state()
            precondition(incomplete.offset == original.offset && incomplete.checkpoint == original.checkpoint)
            precondition(f.scanner.scan(now: now).total(since: "") == 12)
            // Past the 300 seconds a scan allows for lines written while it runs.
            let future = line(source, id: "future", input: 20, seconds: 330)
            try append("\"}\n" + future + line(source, id: "behind", input: 30), file)
            let held = f.scanner.scanResult(now: now)
            let deferred = try f.state()
            precondition(held.ledger.total(since: "") == 12 && held.coverageEvidence?.status == "partial")
            precondition(deferred.offset == Int64((prefix + tail + "\"}\n").utf8.count))
            precondition(deferred.checkpoint != original.checkpoint)
            let retried = f.scanner.scanResult(now: now)
            let retriedState = try f.state()
            precondition(retried.ledger == held.ledger && retriedState.offset == deferred.offset &&
                         retriedState.checkpoint == deferred.checkpoint && retriedState.seen == deferred.seen)
            let completed = f.scanner.scanResult(now: now.addingTimeInterval(60))
            precondition(completed.ledger.total(since: "") == 66 && completed.coverage == nil)
            precondition(f.scanner.scanResult(now: now.addingTimeInterval(120)).bytesRead == 0)
            // Appends after capture are outside this scan, even when it otherwise reaches EOF.
            let bounded = f.scanner
            bounded.beforeReadingSnapshot = { try! append(line(source, id: "appended", input: 40), file) }
            precondition(bounded.scan(now: now.addingTimeInterval(120)).total(since: "") == 66)
            precondition(f.scanner.scan(now: now.addingTimeInterval(180)).total(since: "") == 108)
            precondition(f.scanner.scanResult(now: now.addingTimeInterval(240)).bytesRead == 0)
        }
    }

    static func rewrittenConsumedPrefix(_ root: URL) throws {
        for source in [LocalLogScanner.Source.claude, .codex] {
            let f = try fixture(root, "rewritten-prefix-\(source.rawValue)", source)
            let file = f.logs.appendingPathComponent("a.jsonl")
            let padding = String(repeating: "{}\n", count: 6_000)
            let original = padding + line(source, id: "first")
            let tail = "{\"synthetic\":\"" + String(repeating: "x", count: 24_000)
            try write(original, file)
            precondition(f.scanner.scan(now: now).total(since: "") == 12)
            try append(tail, file)
            precondition(f.scanner.scan(now: now).total(since: "") == 12)
            let before = try f.state()
            // This record is in the consumed prefix's end sample but outside all three
            // full-file samples. File-size observations cannot substitute for prefix evidence.
            try manager.setAttributes([.modificationDate: now], ofItemAtPath: file.path)
            try rewriteInPlace(padding + line(source, id: "first", input: 20) + tail, file)
            let recovered = f.scanner.scanResult(now: now)
            let after = try f.state()
            precondition(recovered.ledger.total(since: "") == 22 && recovered.coverage == nil)
            precondition(recovered.bytesRead == Int64((original + tail).utf8.count))
            precondition(after.offset == before.offset && after.checkpoint != before.checkpoint)
            let restart = f.scanner.scanResult(now: now)
            precondition(restart.ledger == recovered.ledger && restart.bytesRead == Int64(tail.utf8.count))
            try append("\"}\n" + line(source, id: "second", input: 30), file)
            let completed = f.scanner.scanResult(now: now)
            precondition(completed.ledger.total(since: "") == 54 && completed.coverage == nil)
            precondition(f.scanner.scanResult(now: now).bytesRead == 0)
        }
    }

    static func main() throws {
        let root = manager.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("ai-meter-checkpoints-\(UUID().uuidString)")
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let measureOnly = CommandLine.arguments.contains("--measure")
        try warmCheckpointBudget(root, enforce: !measureOnly)
        if measureOnly { return }
        try sameMetadataReplacement(root)
        try replacementRaces(root)
        try retainedPrefixes(root)
        try rewrittenConsumedPrefix(root)
        print("Checkpoint reuse regressions passed: replacement ownership, transaction races, coverage, retained prefixes and warm I/O")
    }
}
