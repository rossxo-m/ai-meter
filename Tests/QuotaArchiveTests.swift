import Foundation

@main enum QuotaArchiveTests {
    @MainActor static func main() throws {
        let now = Date().addingTimeInterval(-60)
        let old = now.addingTimeInterval(-30 * 86_400)
        let namespace = "account-v2/codex/17:demo@example.test0:0:/3:pro"
        let window = "codex/primary/minutes:10080"
        let older = BurnHistory.Sample(time: old, used: 70, resetsAt: old.addingTimeInterval(86_400).timeIntervalSince1970)
        let latest = BurnHistory.Sample(time: now, used: 20, resetsAt: now.addingTimeInterval(86_400).timeIntervalSince1970)
        var state = QuotaArchiveState()
        state.merge([namespace: [window: [older]]], now: now)
        state.merge([namespace: [window: [latest]]], now: now)
        state.merge([namespace: [window: [latest]]], now: now)
        precondition(state.samples[namespace]?[window] == [older, latest], "New rolling snapshots cannot erase the archived past; repeated captures deduplicate")
        let rows = QuotaArchiveSeries.rows(state)
        precondition(rows.count == 1 && rows[0].samples.count == 2 && rows[0].title.contains("demo@example.test"))
        var plans = QuotaArchiveState()
        for identity in ["account-v2/claude/claude-owner-v1/7:account12:organization", "cursor-account-v1/cursor/cursor-subject-v1/16:opaque/synthetic"] {
            plans.merge([identity + "/4:team": [window: [latest]], identity + "/3:max": [window: [latest]]], now: now)
            let labels = QuotaArchiveSeries.rows(plans).filter { $0.id.hasPrefix(identity + "/") }
                .map { $0.title.components(separatedBy: " · ")[1] }
            precondition(labels.count == 2 && Set(labels).count == 1,
                         "The same owner must keep its displayed identity when plans change")
        }
        plans.merge([namespace.replacingOccurrences(of: "/3:pro", with: "/0:"): [window: [latest]]], now: now)
        precondition(QuotaArchiveSeries.rows(plans).contains { $0.provenance.contains("plan unknown") })
        let scoped = "account-v2/claude/claude-owner-v1/7:account12:organization"
        for plan in ["team / enterprise", "custom /1:x", "équipe / max"] {
            let parsed = QuotaArchiveSeries.accountPlan(scoped + "/\(plan.utf8.count):" + plan)
            precondition(parsed?.identity == scoped && parsed?.plan == plan,
                         "Length-prefixed plan names may contain slashes and multibyte characters")
        }
        // Every namespace and duration remains reachable without a current UsageReport.
        let other = namespace.replacingOccurrences(of: "/3:pro", with: "/4:team")
        state.merge([other: [window: [latest], "codex/primary/minutes:300": [latest]],
                     "unattributed-v2/claude": ["claude/session/minutes:300": [older]]], now: now)
        precondition(QuotaArchiveSeries.rows(state).count == 4, "Old plan, window, and unowned readings stay separate")
        state.merge([namespace: [window: [
            .init(time: now.addingTimeInterval(60), used: 40, resetsAt: nil),
            .init(time: now.addingTimeInterval(-10), used: .nan, resetsAt: nil),
            .init(time: now.addingTimeInterval(-11), used: 101, resetsAt: nil),
            .init(time: now.addingTimeInterval(-401 * 86_400), used: 90, resetsAt: nil)
        ]]], now: now)
        precondition(state.samples[namespace]?[window] == [older, latest], "Future, invalid and expired observations are excluded")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("archive.plist")
        let archive = QuotaArchiveStore(url: url)
        archive.capture(state.samples, now: now)
        archive.flush()
        let saved = try PropertyListDecoder().decode(QuotaArchiveState.self, from: Data(contentsOf: url))
        precondition(saved.samples[namespace]?[window] == [older, latest])
        let permissions = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as! NSNumber
        precondition(permissions.intValue & 0o777 == 0o600, "Local account history is private")
        let reloaded = QuotaArchiveStore(url: url)
        reloaded.capture([namespace: [window: [latest]]], now: now)
        reloaded.flush()
        let reloadedState = try PropertyListDecoder().decode(QuotaArchiveState.self, from: Data(contentsOf: url))
        precondition(reloadedState.samples[namespace]?[window] == [older, latest], "Restart preserves old points")
        let broken = dir.appendingPathComponent("broken.plist")
        let sentinel = Data("unreadable original".utf8)
        try sentinel.write(to: broken)
        let failed = QuotaArchiveStore(url: broken)
        failed.capture(state.samples, now: now)
        failed.flush()
        let preserved = try Data(contentsOf: broken)
        precondition(preserved == sentinel, "Failed hydration cannot replace the previous file")
        let expiredURL = dir.appendingPathComponent("expired.plist")
        var expired = QuotaArchiveState()
        expired.samples = [namespace: [window: [.init(time: now.addingTimeInterval(-401 * 86_400), used: 30, resetsAt: nil)]]]
        try PropertyListEncoder().encode(expired).write(to: expiredURL)
        let pruning = QuotaArchiveStore(url: expiredURL)
        pruning.flush()
        let pruned = try PropertyListDecoder().decode(QuotaArchiveState.self, from: Data(contentsOf: expiredURL))
        precondition(pruned.pointCount == 0, "Startup pruning is persisted even with no live provider readings")
        // Repeated unchanged polls avoid another disk write.
        let modified = try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        reloaded.capture([namespace: [window: [latest]]], now: now)
        reloaded.flush()
        let unchangedModified = try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        precondition(unchangedModified == modified)
        let durable = try Data(contentsOf: url)
        let excessive: [BurnHistory.Sample] = (0...QuotaArchiveState.maximumPoints).map { index in
            .init(time: now.addingTimeInterval(-Double(index)), used: Double(index % 100), resetsAt: nil)
        }
        reloaded.capture(["unattributed-v2/codex": ["oversized/minutes:300": excessive]], now: now)
        reloaded.flush()
        let afterLimit = try Data(contentsOf: url)
        precondition(afterLimit == durable, "Capacity rejection preserves the prior durable archive")
        var recovered = QuotaArchiveState()
        let receipt = QuotaRecoveryResult(series: [.init(id: "fixture", provider: .codex, title: "Synthetic unverified history", windowMinutes: 300,
            points: [.init(date: now, used: 20, reset: nil), .init(date: now, used: 30, reset: nil),
                     .init(date: now.addingTimeInterval(-401 * 86_400), used: 40, reset: nil)],
            estimatedPoints: [.init(date: now.addingTimeInterval(-1), used: 25, segment: "synthetic")])],
            bytesRead: 100, filesRead: 1, invalidRecords: 0, unreadableFiles: 0, limited: false)
        recovered.mergeRecovery(receipt); recovered.mergeRecovery(receipt)
        recovered.pruneRecovered(now: now)
        precondition(recovered.pointCount == 3 && recovered.estimateCount == 1,
                     "Rescans deduplicate, conflicting observed values survive, estimates count separately and old recovered readings age out")
        // Display archival work cannot alter live quota evidence or forecasts.
        let burn = BurnHistory(url: nil)
        let before = burn.evidenceSnapshot()
        archive.capture(state.samples, now: now)
        archive.flush()
        precondition(burn.samples == before.samples && burn.cadence == before.cadence)
        print("Quota archive tests passed: retention, namespaces, malformed observations, restart, private permissions, corruption preservation and forecast isolation")
    }
}
