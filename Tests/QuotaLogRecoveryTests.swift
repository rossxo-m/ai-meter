import Foundation

@main
struct QuotaLogRecoveryTests {
    static let epoch = 1_790_000_000.0
    static let reset = epoch + 6_000
    static let now = Date(timeIntervalSince1970: epoch + 100_000)
    static let org1 = "10000000-0000-0000-0000-000000000001"
    static let org2 = "10000000-0000-0000-0000-000000000002"

    static func main() throws {
        try recoversExactReadingsAndKeepsOwnersUnassigned()
        try estimatesOnlyInsideContinuousLoggedAnchors()
        try expiredReadingsDoNotConsumeRecoveryCapacity()
        try copiedGuideEvidenceDoesNotCreateDuplicates()
        try boundsInputsAndAvoidsSymlinks()
        print("QuotaLogRecoveryTests passed")
    }

    static func recoversExactReadingsAndKeepsOwnersUnassigned() throws {
        try withHome { home in
            let first = receipt(1, primary: 10, secondary: 55, tokens: 100)
            try write([
                #"{"type":"session_meta","payload":{"creator_account_id":"private-fixture-owner"}}"#,
                first,
                first,
                receipt(1, primary: 11, tokens: 110), // A same-time disagreement is observed evidence.
                receipt(2, primary: 22, tokens: nil, reset: nil),
                receipt(3, primary: true, secondary: 56, tokens: 120),
                receipt(4, primary: 101, tokens: 130),
                receipt(5, primary: 30, tokens: 140, minutes: 0),
                receipt(200_000, primary: 30, tokens: 150),
                receipt(8, primary: 29, tokens: 180, bucket: nil),
                #"{"type":"assistant","payload":{"text":"token_count secret-fixture-text"}}"#,
                #"{"type":"assistant","payload":{"quote":"token_count"}}"#,
            ], to: codex(home, "one.jsonl"))
            try write([first], to: codex(home, "copied.jsonl", archived: true))
            let desktop: [String: Any] = ["version": 2, "samples": [
                ["t": (epoch + 2) * 1_000, "org": org1, "u": ["fh": 0, "sd": 64]],
                ["t": (epoch + 2) * 1_000, "org": org1, "u": ["fh": 0, "sd": 64]],
                ["t": (epoch + 5) * 1_000, "org": org2, "u": ["sd": 37]],
                ["t": (epoch + 6) * 1_000, "org": org2, "u": ["fh": false, "sd": 43]],
                ["t": (epoch + 200_000) * 1_000, "org": org1, "u": ["fh": 1]],
                ["t": (epoch + 9) * 1_000, "org": "not an organization identifier", "u": ["fh": 1]],
            ]]
            try write([json(desktop)], to: desktopURL(home))
            let result = QuotaLogRecovery.recover(home: home, now: now)
            let codex = result.series.filter { $0.provider == .codex }
            let claude = result.series.filter { $0.provider == .claude }
            let primary = try required(codex.first { $0.windowMinutes == 300 && $0.title.contains("Plus") })
            let secondary = try required(codex.first { $0.windowMinutes == 10_080 })
            precondition(primary.points.map(\.used) == [10, 11, 22], "duplicate receipts dedup, disagreements survive")
            precondition(primary.points.map(\.reset) == [reset, reset, nil], "heartbeat needs no token info or reset")
            precondition(secondary.points.map(\.used) == [55, 56], "valid window survives invalid companion")
            precondition(codex.contains { $0.title.contains("Unknown limit") && $0.points.map(\.used) == [29] })
            precondition(codex.allSatisfy { $0.title.contains("account unverified") })
            precondition(claude.count == 3 && claude.allSatisfy { $0.title.contains("organization") })
            precondition(claude.flatMap(\.points).allSatisfy { $0.reset == nil })
            precondition(claude.filter { $0.windowMinutes == 10_080 }.count == 2, "Desktop organizations stay separate")
            precondition(claude.contains { $0.points.map(\.used) == [0] }, "known zero survives")
            precondition(result.filesRead == 3 && result.invalidRecords == 7 && result.isPartial && !result.limited)
            let exported = try JSONEncoder().encode(result)
            let text = String(decoding: exported, as: UTF8.self)
            precondition(!text.contains("private-fixture-owner") && !text.contains("secret-fixture-text") &&
                         !text.contains(org1) && !text.contains(org2) && !text.contains("one.jsonl"))
            precondition(tryDecode(exported) == result, "independent cache DTO round-trips")
            precondition(QuotaLogRecovery.recover(home: home, now: now) == result, "repeat recovery is deterministic")
        }
    }

    static func estimatesOnlyInsideContinuousLoggedAnchors() throws {
        try withHome { home in
            try write([
                usage(0, tokens: 50), // No extrapolation before first quota receipt.
                receipt(10, primary: 20, tokens: 100),
                usage(20, tokens: 140),
                usage(30, tokens: 160),
                receipt(40, primary: 50, tokens: 200),
                usage(50, tokens: 210),
                receipt(60, primary: 5, tokens: 220), // Decrease/refill.
                usage(70, tokens: 230),
                receipt(80, primary: 15, tokens: 240, reset: reset + 1), // Changed reset.
                usage(90, tokens: 260),
                receipt(100, primary: 30, tokens: 280, reset: reset + 1, plan: "pro"), // Changed plan.
                usage(110, tokens: 290),
                usage(120, tokens: 285), // Backwards counter.
                receipt(130, primary: 35, tokens: 300, reset: reset + 1, plan: "pro"),
                usage(140, tokens: 320),
                receipt(3_731, primary: 45, tokens: 340, reset: reset + 1, plan: "pro"), // More than an hour.
                usage(3_740, tokens: 360),
                #"{"type":"session_meta","payload":{"id":"new-fixture-session"}}"#,
                receipt(3_750, primary: 50, tokens: 380, reset: reset + 1, plan: "pro"),
                usage(3_760, tokens: 400), // No extrapolation after final anchor.
            ], to: codex(home, "one.jsonl"))
            try write([usage(3_770, tokens: 420), receipt(3_780, primary: 60, tokens: 440, reset: reset + 1, plan: "pro")],
                      to: codex(home, "two.jsonl"))
            let result = QuotaLogRecovery.recover(home: home, now: now)
            precondition(!result.isPartial && result.series.count == 2)
            let all = result.series.flatMap(\.estimatedPoints)
            precondition(all.map(\.date) == [date(20), date(30)])
            precondition(all.map(\.used) == [32, 38] && Set(all.map(\.segment)).count == 1)
            precondition(result.series.flatMap(\.points).allSatisfy { $0.date != date(20) && $0.date != date(30) })
            precondition(QuotaRecoveredSeries.estimateLabel.contains("local tokens only"))
        }
    }

    static func expiredReadingsDoNotConsumeRecoveryCapacity() throws {
        try withHome { home in
            let old = now.timeIntervalSince1970 - epoch - 500 * 86_400
            let cutoff = now.timeIntervalSince1970 - epoch - 400 * 86_400
            let latest = now.timeIntervalSince1970 - epoch
            let session = codex(home, "retention.jsonl")
            let valid = [receipt(cutoff + 1, primary: 2, tokens: nil), receipt(latest, primary: 3, tokens: nil)]
            let expired = (0..<20_000).map { receipt(old + Double($0), primary: $0 % 100, tokens: nil) }
            try write(expired + [receipt(cutoff, primary: 1, tokens: nil)] + valid +
                      [receipt(latest + 1, primary: 4, tokens: nil)], to: session)

            let pointBudget = QuotaLogRecovery.recover(home: home, now: now)
            precondition(!pointBudget.limited && pointBudget.invalidRecords == 1)
            precondition(pointBudget.series.flatMap(\.points).map(\.used) == [2, 3],
                         "expired receipts must not hide retained readings")

            let desktop: [String: Any] = ["version": 2, "samples": (0..<128).map { index in
                ["t": (epoch + old) * 1_000, "org": String(format: "10000000-0000-0000-0000-%012d", index),
                 "u": ["fh": 1]] as [String: Any]
            }]
            try write([json(desktop)], to: desktopURL(home))
            try write(valid, to: session)
            let seriesBudget = QuotaLogRecovery.recover(home: home, now: now)
            precondition(!seriesBudget.isPartial && seriesBudget.series.count == 1)
            precondition(seriesBudget.series[0].points.map(\.used) == [2, 3],
                         "expired organizations must not occupy slots for retained series")
        }
    }

    static func copiedGuideEvidenceDoesNotCreateDuplicates() throws {
        try withHome { home in
            let first = receipt(10, primary: 20, tokens: 100)
            let last = receipt(40, primary: 50, tokens: 200)
            let original = [first, usage(20, tokens: 140), usage(30, tokens: 160), last]
            let active = codex(home, "active.jsonl")
            let archived = codex(home, "archived.jsonl", archived: true)
            try write(original, to: active)
            let initial = QuotaLogRecovery.recover(home: home, now: now).series
            precondition(initial.count == 1 && initial[0].estimatedPoints.count == 2)

            try write(original, to: archived)
            precondition(QuotaLogRecovery.recover(home: home, now: now).series == initial,
                         "identical evidence in active and archived sessions must deduplicate")
            try FileManager.default.removeItem(at: active)
            precondition(QuotaLogRecovery.recover(home: home, now: now).series == initial,
                         "moving a session must not change the identity of its guide")

            try write([first, usage(20, tokens: 140), usage(30, tokens: 180), last], to: active)
            let discontinuous = [first, usage(20, tokens: 140),
                #"{"type":"session_meta","payload":{"id":"new-fixture-session"}}"#, usage(30, tokens: 180), last]
            try write(discontinuous, to: codex(home, "discontinuous.jsonl"))
            let distinct = QuotaLogRecovery.recover(home: home, now: now).series
            precondition(distinct.count == 1 && distinct[0].points.count == 2)
            let guides = Dictionary(grouping: distinct[0].estimatedPoints, by: \.segment)
            precondition(guides.values.map { $0.map(\.used) }.sorted { $0.lexicographicallyPrecedes($1) } == [[32, 38], [32, 44]],
                         "separate token evidence stays separate and no guide crosses a session boundary")
        }
    }

    static func boundsInputsAndAvoidsSymlinks() throws {
        try withHome { home in
            let ignoredDir = home.appendingPathComponent("ignored")
            let hidden = ignoredDir.appendingPathComponent("ignored.jsonl")
            let oversized = #"{"type":"event_msg","payload":{"type":"token_count","padding":""# +
                            String(repeating: "x", count: 1_100_000) + #""}}"#
            try write([receipt(5, primary: 99, tokens: 40)], to: hidden)
            let real = codex(home, "real.jsonl")
            try write([oversized, receipt(1, primary: 12, tokens: 100), receipt(2, primary: 13, tokens: 110)], to: real)
            try FileManager.default.createSymbolicLink(at: codex(home, "linked.jsonl"), withDestinationURL: hidden)
            try FileManager.default.createSymbolicLink(at: codex(home, "nested"), withDestinationURL: ignoredDir)
            let full = QuotaLogRecovery.recover(home: home, now: now)
            precondition(full.filesRead == 1 && full.invalidRecords == 1 && full.series.flatMap(\.points).map(\.used) == [12, 13])
            let tail = QuotaLogRecovery.recover(home: home, maximumBytes: 1_024, now: now)
            precondition(tail.bytesRead == 1_024 && tail.limited && tail.series.flatMap(\.points).map(\.used) == [12, 13])
            let empty = QuotaLogRecovery.recover(home: home, maximumBytes: 0, now: now)
            precondition(empty.bytesRead == 0 && empty.limited && empty.series.isEmpty)

            // The Desktop file is a single JSON document. A symlink or insufficient budget
            // cannot load its content, and Claude failure does not block independent Codex reads.
            let desktop = desktopURL(home)
            try FileManager.default.createDirectory(at: desktop.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: desktop, withDestinationURL: hidden)
            let linked = QuotaLogRecovery.recover(home: home, now: now)
            precondition(linked.unreadableFiles == 1 && linked.filesRead == 1 && linked.isPartial)
            precondition(linked.series.allSatisfy { $0.provider == .codex })
        }
    }

    static func date(_ offset: Double) -> Date { Date(timeIntervalSince1970: epoch + offset) }
    static func json(_ object: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }
    static func receipt(_ at: Double, primary: Any, secondary: Any? = nil, tokens: Int?,
                        reset: Double? = reset, minutes: Int = 300, plan: String = "plus", bucket: String? = "codex") -> String {
        let primary: [String: Any] = ["used_percent": primary, "window_minutes": minutes, "resets_at": reset as Any? ?? NSNull()]
        var limits: [String: Any] = ["primary": primary, "plan_type": plan]
        if let bucket { limits["limit_id"] = bucket }
        if let secondary { limits["secondary"] = ["used_percent": secondary, "window_minutes": 10_080] }
        return line(at, tokens: tokens, limits: limits)
    }
    static func usage(_ at: Double, tokens: Int) -> String { line(at, tokens: tokens, limits: nil) }
    static func line(_ at: Double, tokens: Int?, limits: [String: Any]?) -> String {
        var payload: [String: Any] = ["type": "token_count", "info": NSNull(), "rate_limits": limits as Any? ?? NSNull()]
        if let tokens { payload["info"] = ["total_token_usage": ["total_tokens": tokens]] }
        return json(["type": "event_msg", "timestamp": ISO8601DateFormatter().string(from: date(at)), "payload": payload])
    }
    static func codex(_ home: URL, _ file: String, archived: Bool = false) -> URL {
        home.appendingPathComponent(archived ? ".codex/archived_sessions" : ".codex/sessions").appendingPathComponent(file)
    }
    static func desktopURL(_ home: URL) -> URL {
        home.appendingPathComponent("Library/Application Support/Claude/plan-usage-history.json")
    }
    static func write(_ lines: [String], to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (lines.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
    }
    static func withHome(_ test: (URL) throws -> Void) throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("meter-recovery-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try test(home)
    }
    static func required<T>(_ value: T?) throws -> T {
        guard let value else { throw CocoaError(.coderInvalidValue) }
        return value
    }
    static func tryDecode(_ data: Data) -> QuotaRecoveryResult? {
        try? JSONDecoder().decode(QuotaRecoveryResult.self, from: data)
    }
}
