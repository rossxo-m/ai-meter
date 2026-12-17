import Foundation

/// Synthetic contract checks: civil context belongs to the publisher, never the receiver's preferences.
@main enum WireCalendarTests {
    static let now = MeterDate.parse("2026-10-13T12:00:00Z")!
    static let values: [String: Any] = ["input": 70, "output": 3, "cacheRead": 2, "cacheWrite": 1, "requests": 4, "cents": 0.5]
    static func calendar(_ identifier: Calendar.Identifier = .gregorian, zone: String = "America/New_York") -> Calendar {
        var result = Calendar(identifier: identifier); result.timeZone = TimeZone(identifier: zone)!; return result
    }
    static func history(zone: String, stamp: String = "2026-10-13T10:00:00Z", reconstructed: Bool = false) -> [String: Any] {
        let calendar = calendar(zone: zone), date = MeterDate.parse(stamp)!
        let interval = calendar.dateInterval(of: .day, for: date)!
        let p = calendar.dateComponents([.year, .month, .day], from: date)
        let label = String(format: "%04d-%02d-%02d", p.year!, p.month!, p.day!)
        let zone = calendar.timeZone.identifier
        let id = "gregorian/\(zone)/\(reconstructed ? "reconstructed" : "recorded")/\(label)/\(interval.start.timeIntervalSince1970)"
        let bucket: [String: Any] = ["context": ["timeZone": zone, "reconstruction": reconstructed], "label": label,
            "start": interval.start.timeIntervalSince1970, "end": interval.end.timeIntervalSince1970,
            "models": ["synthetic": values], "projects": ["Synthetic": 76]]
        return ["daySchema": 1, "days": [label: ["synthetic": values]], "projects": [label: ["Synthetic": 76]],
                "dailyTotalsOnly": [:], "dayBuckets": [id: bucket], "legacyDayLabels": []]
    }
    static func peer(_ history: [String: Any]?, legacy: [String: Any] = [:], version: Int = 1, accounts: [[String: Any]]? = nil) throws -> SavedPeer {
        let interval: [String: Any] = ["since": "2010-01-01T00:00:00Z", "through": "2026-10-13T12:00:00Z"]
        let coverage: [String: Any] = ["status": "complete", "daily": interval, "daily_intervals": [interval], "hourly": interval]
        var activity: [String: Any] = ["device": legacy, "device_hours": ["2026-10-13T10Z": ["codex": 76]], "device_coverage": ["codex": coverage]]
        if let history { activity.merge(["day_history_version": version, "device_day_history": ["codex": history], "device_day_coverage": ["codex": coverage]]) { _, v in v } }
        var doc: [String: Any] = ["schema": "ai-meter.snapshot/1", "generated_at": "2026-10-13T12:00:00Z",
            "device": ["id": "synthetic", "name": "Synthetic", "platform": "macos"], "providers": [], "activity": activity]
        if let accounts { doc["codex_accounts"] = accounts }
        let snapshot = try JSONDecoder().decode(MeterSnapshot.self, from: JSONSerialization.data(withJSONObject: doc))
        return SavedPeer(host: "synthetic.example.ts.net", fetchedAt: now, snapshot: snapshot)
    }
    static func contextProjection() throws {
        for (zone, stamp, duration) in [
            ("America/New_York", "2026-03-08T16:00:00Z", 23.0),
            ("America/New_York", "2025-11-02T16:00:00Z", 25.0),
            ("America/Sao_Paulo", "2018-11-04T15:00:00Z", 23.0),
            ("Pacific/Apia", "2011-12-30T12:00:00Z", 24.0),
            ("Asia/Kathmandu", "2026-10-13T10:00:00Z", 24.0)
        ] {
            let source = try peer(history(zone: zone, stamp: stamp))
            let bucket = source.snapshot.activity!.deviceDayHistory!["codex"]!.dayBuckets.values.first!
            precondition(bucket.end - bucket.start == duration * 3600)
            for identifier in [Calendar.Identifier.gregorian, .buddhist, .japanese, .chinese] {
                let overview = MeterOverview(peers: [source], now: now, calendar: calendar(identifier, zone: zone))
                precondition(overview.burn.count == 1 && overview.burn[0].day == bucket.date && overview.burn[0].tokens == 76)
                precondition(overview.projects.first?.tokens == 76 && overview.models.first?.tokens == 76)
            }
            let other = MeterOverview(peers: [source], now: now, calendar: calendar(zone: "UTC"))
            precondition(other.burn.isEmpty && !other.burnCoverage.isEmpty, "Foreign coarse buckets cannot be redistributed")
            let restored = try JSONDecoder().decode(MeterSnapshot.self, from: JSONEncoder().encode(source.snapshot))
            precondition(restored.activity!.deviceDayHistory!["codex"]!.dayBuckets.values.first!.start == bucket.start)
        }
    }
    static func unknownAndValidation() throws {
        let raw: [String: Any] = ["2569-10-13": ["codex": ["synthetic": ["input": 70]]], "2026-02-30": ["codex": [:]], "0043-05-01": ["codex": [:]], "9999-12-31": ["codex": [:]]]
        let old = try peer(nil, legacy: raw)
        for identifier in [Calendar.Identifier.gregorian, .buddhist, .japanese, .chinese] {
            let view = MeterOverview(peers: [old], now: now, calendar: calendar(identifier))
            precondition(view.burn.isEmpty && view.dailyBurn(days: 7, now: now, calendar: calendar(identifier)).isEmpty)
            precondition(MeterOverview.prepareRetainedDays([old]).count == 4)
        }
        precondition(old.snapshot.activity?.deviceHours?["2026-10-13T10Z"]?["codex"] == 76)
        for field in ["projects", "dailyTotalsOnly", "days"] {
            var evidence = history(zone: "America/New_York")
            evidence["dayBuckets"] = [:]; evidence["days"] = [:]; evidence["projects"] = [:]
            if field == "projects" { evidence[field] = ["zero": ["Synthetic": 0]] }
            if field == "dailyTotalsOnly" { evidence[field] = ["zero": 0] }
            if field == "days" { evidence[field] = ["zero": ["synthetic": values.merging(["input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0]) { _, v in v }]] }
            let source = try peer(evidence)
            precondition(source.snapshot.activity!.deviceDayHistory!["codex"]!.hasUnresolved)
            precondition(MeterOverview(peers: [source], now: now).dailyBurn(days: 3, now: now).isEmpty)
        }
        var invalid = history(zone: "America/New_York"); invalid["days"] = [:]
        precondition((try? peer(invalid)) == nil, "Owned detail exceeding raw evidence is rejected")
        invalid = history(zone: "America/New_York"); invalid["daySchema"] = -1
        precondition((try? peer(invalid)) == nil)
        invalid = history(zone: "America/New_York"); invalid["days"] = ["huge": ["a": values.merging(["input": Int64.max / 2]) { _, v in v }, "b": values.merging(["input": Int64.max / 2]) { _, v in v }]]
        precondition((try? peer(invalid)) == nil, "Reject excessive aggregate before arithmetic")
        let unsupported = try peer(history(zone: "America/New_York"), version: 2)
        precondition(!unsupported.snapshot.hasValidDayHistory)
        let fresh = try peer(history(zone: "America/New_York"))
        let transition = fresh.snapshot.retainingActivity(from: old.snapshot)
        precondition(transition.activity!.device!["2569-10-13"] != nil, "Pre-version observations remain separately retained")
        var retraction = history(zone: "America/New_York"); retraction["dayBuckets"] = [:]; retraction["days"] = [:]; retraction["projects"] = [:]
        let corrected = try peer(retraction).snapshot.retainingActivity(from: transition)
        precondition(corrected.activity!.deviceDayHistory!["codex"]!.dayBuckets.isEmpty && corrected.activity!.device!["2569-10-13"] != nil)
    }
    static func reportedAccountRetention() throws {
        let account: [String: Any] = ["email": "synthetic@example.invalid", "updated_at": "2026-10-12T12:00:00Z", "windows": [],
            "history": ["daily": ["2569-10-12": 17, "raw-zero": 0], "lifetime_tokens": 31]]
        let previous = try peer(nil, accounts: [account])
        let absent = try peer(nil).snapshot.retainingActivity(from: previous.snapshot)
        precondition(absent.codexAccounts == nil, "Retained history does not revive omitted quota accounts")
        precondition(absent.reportedAccountHistories.values.first?.history.daily["raw-zero"] == 0)
        let restored = try JSONDecoder().decode(MeterSnapshot.self, from: JSONEncoder().encode(absent))
        precondition(restored.reportedAccountHistories.values.first?.history.daily["2569-10-12"] == 17)
        let saved = SavedPeer(host: previous.host, fetchedAt: now, snapshot: restored)
        precondition(MeterOverview(peers: [saved], now: now).burn.isEmpty, "Reported labels never become dated device usage")
        let rows = MeterOverview.prepareRetainedDays([saved])
        precondition(rows.count == 3 && rows.allSatisfy { $0.detail.contains("boundaries unspecified") })
        var correction = account; correction["history"] = ["daily": ["2569-10-12": 9]]
        let corrected = try peer(nil, accounts: [correction]).snapshot.retainingActivity(from: restored)
        let retained = corrected.reportedAccountHistories.values.first!.history
        precondition(retained.daily == ["2569-10-12": 9, "raw-zero": 0] && retained.lifetimeTokens == 31)
    }
    static func qualifiedZeroAndScope() throws {
        var empty = history(zone: "America/New_York")
        empty["dayBuckets"] = [:]; empty["days"] = [:]; empty["projects"] = [:]
        let source = try peer(empty)
        let view = MeterOverview(peers: [source], now: now, calendar: calendar())
        precondition(view.dailyBurn(days: 3, now: now, calendar: calendar()).filter { $0.provider == "codex" }.count == 3,
                     "Explicit empty qualified source can certify retained idle intervals")
        var document = try JSONSerialization.jsonObject(with: JSONEncoder().encode(source.snapshot)) as! [String: Any]
        var activity = document["activity"] as! [String: Any]
        activity["device_day_history"] = [:]; document["activity"] = activity
        var decoded = try JSONDecoder().decode(MeterSnapshot.self, from: JSONSerialization.data(withJSONObject: document))
        var missing = SavedPeer(host: source.host, fetchedAt: now, snapshot: decoded)
        precondition(MeterOverview(peers: [missing], now: now).dailyBurn(days: 3, now: now).isEmpty,
                     "Omitted provider set cannot certify zeros even if separate bounds exist")
        let later = MeterDate.parse("2026-10-15T12:00:00Z")!
        let extended: [String: Any] = ["status": "complete", "daily": ["since": "2010-01-01T00:00:00Z", "through": "2026-10-15T12:00:00Z"]]
        var laterDocument = document
        var laterActivity = activity; laterActivity["device_day_coverage"] = ["codex": extended]
        laterDocument["generated_at"] = "2026-10-15T12:00:00Z"; laterDocument["activity"] = laterActivity
        let laterSnapshot = try JSONDecoder().decode(MeterSnapshot.self, from: JSONSerialization.data(withJSONObject: laterDocument)).retainingActivity(from: source.snapshot)
        let laterPeer = SavedPeer(host: source.host, fetchedAt: later, snapshot: laterSnapshot)
        let laterView = MeterOverview(peers: [laterPeer], now: later, calendar: calendar())
        precondition(!laterView.isBurnDayKnown(later, provider: "codex", now: later, calendar: calendar()),
                     "Omitted full set retains last-good coverage without extending it")
        activity["device_day_history"] = ["claude": empty]
        let evidence = (activity["device_day_coverage"] as! [String: Any])["codex"]!
        activity["device_day_coverage"] = ["claude": evidence, "codex": evidence]
        activity["device"] = ["unresolved": ["codex": ["synthetic": ["input": 7]]]]
        document["activity"] = activity
        decoded = try JSONDecoder().decode(MeterSnapshot.self, from: JSONSerialization.data(withJSONObject: document))
        missing = SavedPeer(host: source.host, fetchedAt: now, snapshot: decoded)
        let scoped = MeterOverview(peers: [missing], now: now, calendar: calendar())
        precondition(scoped.isBurnDayKnown(now, provider: "claude", now: now, calendar: calendar()))
        precondition(!scoped.isBurnDayKnown(now, provider: "codex", now: now, calendar: calendar()))
    }
    static func scopedReportedAccounts() throws {
        func account(_ workspace: String, type: String = "team", total: Int) -> [String: Any] {
            ["email": " SAME@example.invalid ", "account_type": type, "workspace": workspace,
             "updated_at": "2026-10-12T12:00:00Z", "windows": [], "history": ["daily": ["same-label": total], "lifetime_tokens": total + 100]]
        }
        let source = try peer(nil, accounts: [account("North", total: 7), account("South", total: 11), account("North", type: "personal", total: 13)])
        let omitted = try peer(nil).snapshot.retainingActivity(from: source.snapshot)
        let restored = try JSONDecoder().decode(MeterSnapshot.self, from: JSONEncoder().encode(omitted))
        precondition(restored.reportedAccountHistories.count == 3)
        precondition(Set(restored.reportedAccountHistories.values.compactMap { $0.history.daily["same-label"] }) == Set([7, 11, 13]))
        precondition(Set(restored.reportedAccountHistories.values.compactMap { $0.history.lifetimeTokens }) == Set([107, 111, 113]))
        let correction = try peer(nil, accounts: [account(" north ", total: 5)]).snapshot.retainingActivity(from: restored)
        precondition(correction.reportedAccountHistories.count == 3)
        precondition(Set(correction.reportedAccountHistories.values.compactMap { $0.history.daily["same-label"] }) == Set([5, 11, 13]))
    }
    static func residualProjectsAndCoverage() throws {
        var empty = history(zone: "America/New_York")
        empty["dayBuckets"] = [:]; empty["days"] = [:]; empty["projects"] = [:]
        let base = try peer(empty)
        var document = try JSONSerialization.jsonObject(with: JSONEncoder().encode(base.snapshot)) as! [String: Any]
        var activity = document["activity"] as! [String: Any]
        let coverage = (activity["device_day_coverage"] as! [String: Any])["codex"]!
        activity["device_day_history"] = ["codex": empty, "claude": empty]
        activity["device_day_coverage"] = ["codex": coverage, "claude": coverage]
        activity["device_projects"] = ["raw-project-only": ["codex": ["Synthetic": 19]]]
        document["activity"] = activity
        let snapshot = try JSONDecoder().decode(MeterSnapshot.self, from: JSONSerialization.data(withJSONObject: document))
        let source = SavedPeer(host: base.host, fetchedAt: now, snapshot: snapshot)
        let view = MeterOverview(peers: [source], now: now, calendar: calendar())
        precondition(!view.isBurnDayKnown(now, provider: "codex", now: now, calendar: calendar()))
        precondition(view.isBurnDayKnown(now, provider: "claude", now: now, calendar: calendar()))
        precondition(MeterOverview.prepareRetainedDays([source]).contains { $0.detail.contains("Synthetic: 19") })
        let prior = MeterSnapshot.CoverageInterval(since: "2026-10-01T00:00:00Z", through: "2026-10-10T00:00:00Z")
        let horizon = MeterSnapshot.CoverageInterval(since: "2026-10-04T00:00:00Z", through: "2026-10-06T00:00:00Z")
        let old = MeterSnapshot.DeviceCoverage(status: "complete", reason: nil, daily: prior, hourly: prior, fine: prior)
        let correction: [String: Any] = ["status": "partial", "daily_intervals": [], "daily_horizon": ["since": horizon.since, "through": horizon.through]]
        let changed = try JSONDecoder().decode(MeterSnapshot.DeviceCoverage.self, from: JSONSerialization.data(withJSONObject: correction)).retaining(from: old)
        let intervals = changed.verifiedDaily.compactMap(\.dateRange)
        precondition(intervals.count == 2 && intervals[0].upperBound == MeterDate.parse(horizon.since)
                     && intervals[1].lowerBound == MeterDate.parse(horizon.through), "A correction horizon revokes only the inspected interval")
        precondition(changed.hourlyIntervals?.first?.dateRange == prior.dateRange, "Omitted UTC intervals retain independent proof")
    }
    static func benchmark() throws {
        let receiver = calendar()
        var merged = history(zone: "America/New_York")
        var raw: [String: Any] = [:], projects: [String: Any] = [:], buckets: [String: Any] = [:]
        let model: [String: Any] = ["input": 100, "output": 0, "cacheRead": 0, "cacheWrite": 0, "requests": 1, "cents": 0]
        let models = Dictionary(uniqueKeysWithValues: (0..<12).map { ("synthetic-\($0)", model) })
        for offset in 0..<1500 {
            let date = receiver.date(byAdding: .day, value: -offset, to: now)!
            let one = history(zone: "America/New_York", stamp: ISO8601DateFormatter().string(from: date))
            let entry = (one["dayBuckets"] as! [String: [String: Any]]).first!
            var bucket = entry.value; bucket["models"] = models; bucket["projects"] = ["Synthetic": 1200]
            let label = bucket["label"] as! String
            raw[label] = models; projects[label] = ["Synthetic": 1200]; buckets[entry.key] = bucket
        }
        merged["days"] = raw; merged["projects"] = projects; merged["dayBuckets"] = buckets
        let source = try peer(merged), start = Date()
        var total = 0.0
        for _ in 0..<10 {
            let overview = MeterOverview(peers: [source], now: now, calendar: receiver)
            precondition(overview.burn.count == 1500 && overview.models.count == 18000 && overview.projects.count == 1500)
            total += overview.burn.reduce(0) { $0 + $1.tokens }
        }
        precondition(total == 18_000_000)
        print("Synthetic qualified Gregorian reader: \(Date().timeIntervalSince(start) * 1000 / 10) ms/overview (1500 days × 12 models)")
    }
    static func main() throws {
        try contextProjection(); try unknownAndValidation(); try reportedAccountRetention(); try qualifiedZeroAndScope(); try scopedReportedAccounts(); try residualProjectsAndCoverage()
        if CommandLine.arguments.contains("--benchmark") { try benchmark() }
        print("Wire day provenance: context bounds, preference independence, unknown labels, validation and transitions passed")
    }
}
