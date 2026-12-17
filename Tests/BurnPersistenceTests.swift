import Foundation

@main enum BurnPersistenceTests {
    @MainActor static func main() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("burn-persistence-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("burn-history.plist")
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func report(_ used: Double) -> UsageReport {
            UsageReport(entries: [UsageEntry(id: "main/session", bucketId: "main", bucketName: "Main",
                window: RateLimitWindow(usedPercent: used, windowDurationMins: 300,
                                       resetsAt: now.addingTimeInterval(7_200).timeIntervalSince1970))],
                        plan: "Team", account: "synthetic@example.test")
        }
        let history = BurnHistory(url: url, now: now)
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        var writes = 0
        history.beforePersistenceForTests {
            writes += 1
            if writes == 1 { entered.signal(); release.wait() }
        }
        history.record(.claude, report: report(10), at: now)
        precondition(entered.wait(timeout: .now() + 5) == .success, "Persistence starts on its worker")
        // The writer is blocked: these calls must return without waiting or encoding on MainActor.
        for index in 1...75 {
            history.record(.claude, report: report(Double(index + 10)), at: now.addingTimeInterval(Double(index * 60)))
        }
        let expected = history.samples, expectedCadence = history.cadence
        release.signal(); history.flush()
        precondition(writes == 2, "One active archive and only the newest pending replacement are written")
        let restarted = BurnHistory(url: url, now: now.addingTimeInterval(4500))
        restarted.flush()
        precondition(restarted.samples == expected, "Every latest reading survives restart")
        precondition(restarted.cadence == expectedCadence, "Cadence survives coalesced persistence without duplication")
        for name in ["burn-history.plist", "burn-cadence.plist"] {
            let attributes = try FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent(name).path)
            precondition((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600, "Published history is private")
        }
        let blocked = directory.appendingPathComponent("blocked")
        let retryURL = blocked.appendingPathComponent("burn-history.plist")
        let retry = BurnHistory(url: retryURL, now: now)
        precondition(retry.hydrationState == .ready, "The write-failure fixture starts with a readable empty archive")
        // Block publication after loading, so this tests persistence rather than an unreadable startup archive.
        try Data().write(to: blocked)
        retry.record(.claude, report: report(10), at: now); retry.flush()
        precondition(!retry.samples.isEmpty, "Persistence failure preserves in-memory evidence")
        try FileManager.default.removeItem(at: blocked)
        retry.record(.claude, report: report(11), at: now.addingTimeInterval(60)); retry.flush()
        let recovered = BurnHistory(url: retryURL, now: now.addingTimeInterval(60)); recovered.flush()
        precondition(recovered.samples == retry.samples, "A later write includes readings from a failed publication")
        print("Burn persistence: background progress, bounded coalescing, restart, permissions and retry passed")
    }
}
