import Foundation

/// Synthetic-only export checks: no MeterStore, sign-ins or installed files are opened.
@main enum SnapshotPerformanceTests {
    @MainActor static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("snapshot-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("snapshot.json")
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let body: [String: Any] = ["schema": "ai-meter.snapshot/1", "unknown": NSNull(), "activity": ["device": [String: Any]()]]
        let writer = SnapshotWriter(url: url)
        let release = DispatchSemaphore(value: 0)
        writer.beforeEncodingForTests {
            precondition(!Thread.isMainThread, "Snapshot serialization must run off the UI thread")
            release.wait()
        }
        writer.writeBodyForTests(body, now: now)
        // This remains reachable while the worker is paused: submission cannot block MainActor.
        precondition(!FileManager.default.fileExists(atPath: url.path))
        writer.writeBodyForTests(["ignored": true], now: now.addingTimeInterval(60))
        release.signal()
        await writer.waitForWritesForTests()
        writer.beforeEncodingForTests { precondition(!Thread.isMainThread) }
        let original = try Data(contentsOf: url)
        let decoded = try JSONSerialization.jsonObject(with: original) as! [String: Any]
        precondition(decoded["generated_at"] as? String == SnapshotWriter.iso(now))
        precondition(decoded["unknown"] is NSNull && decoded["ignored"] == nil,
                     "Unknown values and the single-flight captured document survive publication")
        let permissions = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as! NSNumber
        precondition(permissions.intValue & 0o777 == 0o600)

        writer.writeBodyForTests(["changed": true], now: now.addingTimeInterval(29))
        await writer.waitForWritesForTests()
        let throttled = try Data(contentsOf: url)
        precondition(throttled == original, "Exports remain throttled for 30 seconds")
        writer.writeBodyForTests(body, now: now.addingTimeInterval(30))
        await writer.waitForWritesForTests()
        let unchanged = try Data(contentsOf: url)
        precondition(unchanged == original, "Timestamp-only changes must not rewrite the file")
        try FileManager.default.removeItem(at: url)
        writer.writeBodyForTests(body, now: now.addingTimeInterval(31))
        await writer.waitForWritesForTests()
        precondition(FileManager.default.fileExists(atPath: url.path), "Deleted exports are restored inside the throttle")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        writer.writeBodyForTests(["changed": true], now: now.addingTimeInterval(61))
        await writer.waitForWritesForTests()
        let replacedPermissions = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as! NSNumber
        precondition(replacedPermissions.intValue & 0o777 == 0o600, "Replacing an export keeps new private metadata")

        let blockedDirectory = root.appendingPathComponent("blocked")
        try Data("file".utf8).write(to: blockedDirectory)
        let retry = SnapshotWriter(url: blockedDirectory.appendingPathComponent("snapshot.json"))
        retry.writeBodyForTests(body, now: now)
        await retry.waitForWritesForTests()
        try FileManager.default.removeItem(at: blockedDirectory)
        retry.writeBodyForTests(body, now: now.addingTimeInterval(1))
        await retry.waitForWritesForTests()
        precondition(FileManager.default.fileExists(atPath: blockedDirectory.appendingPathComponent("snapshot.json").path),
                     "Failed publication can retry without waiting for the throttle")

        verifyBucketCache(now: now)
        print("Snapshot performance tests passed")
    }

    @MainActor private static func verifyBucketCache(now: Date) {
        for minutes in [5, 60, 1440] {
            let retention = Double(minutes == 5 ? 48 * 3600 : 90 * 86400)
            for shift in [Double](arrayLiteral: 0, 29, 300, 3600, 86400, 2592000) {
                let time = now.addingTimeInterval(shift)
                let runs = [ActivityCoverageInterval(since: now.addingTimeInterval(-retention - 30), through: now),
                            ActivityCoverageInterval(since: now.addingTimeInterval(60), through: now.addingTimeInterval(3600))]
                let coverage = ActivityCoverage(status: "partial", dailyIntervals: runs, hourlyIntervals: runs, fineIntervals: runs)
                let actual = SnapshotWriter.verifiedBucketKeysForTests(coverage, minutes: minutes, retention: retention, now: time)
                precondition(actual == reference(coverage, minutes: minutes, retention: retention, now: time),
                             "Cache must preserve partial edges, future runs and moving retention boundaries")
            }
        }
        precondition(SnapshotWriter.bucketCacheCountForTests <= 16)
        let coverage = ActivityCoverage(status: "complete",
            daily: ActivityCoverageInterval(since: now.addingTimeInterval(-400 * 86400), through: now),
            hourly: ActivityCoverageInterval(since: now.addingTimeInterval(-90 * 86400), through: now),
            fine: ActivityCoverageInterval(since: now.addingTimeInterval(-48 * 3600), through: now))
        SnapshotWriter.clearBucketCacheForTests()
        var times: [Double] = []
        var count = 0
        for _ in 0..<12 {
            let start = DispatchTime.now().uptimeNanoseconds
            for _ in 0..<2 {
                let options: [(Int, Double)] = [(1440, 34560000), (1440, 7776000), (60, 7776000),
                                                (60, 7776000), (60, 7776000), (5, 172800), (5, 172800)]
                for (minutes, retention) in options {
                    count += SnapshotWriter.verifiedBucketKeysForTests(coverage, minutes: minutes, retention: retention, now: now).count
                }
            }
            times.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
        }
        let cold = times.removeFirst()
        times.sort()
        print("Snapshot coverage keys: first_ms=\(cold), warm_median_ms=\(times[times.count / 2]), checksum=\(count)")
    }

    /// Previous uncached algorithm, retained to verify exact wire bucket boundaries.
    private static func reference(_ coverage: ActivityCoverage, minutes: Int, retention: Double, now: Date) -> [String] {
        let daily = minutes == 1440
        let calendar = daily ? Calendar.current : utcCalendar()
        let component: Calendar.Component = daily ? .day : .minute
        let amount = daily ? 1 : minutes
        let cutoff = now.addingTimeInterval(-retention)
        var keys: [String] = []
        for interval in coverage.intervals(bucketMinutes: minutes) where interval.through <= now {
            let since = max(interval.since, cutoff)
            let seconds = Double(minutes * 60)
            var start = daily ? calendar.startOfDay(for: since)
                : Date(timeIntervalSince1970: floor(since.timeIntervalSince1970 / seconds) * seconds)
            if start < since { start = calendar.date(byAdding: component, value: amount, to: start)! }
            while let end = calendar.date(byAdding: component, value: amount, to: start), end <= interval.through {
                keys.append(daily ? dayKey(start, calendar: calendar) : minutes == 60 ? utcHourKey(start) : fineKey(start) + "Z")
                start = end
            }
        }
        return keys
    }
}
