import Foundation
import Darwin

@main enum UsageTrackingTests {
    static func data(_ object: Any) throws -> Data { try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) }
    static func report(provider: String = "codex", lane: String = "cloud", id: String = "synthetic-1", total: Int64 = 40) -> [String: Any] {
        ["report_id": id, "provider": provider, "account": ["email": "person@example.invalid", "plan_class": "personal"],
         "lane": lane, "source_label": "Synthetic metadata", "period": ["start": 1_800_000_000, "end": 1_800_003_600],
         "observed_at": 1_800_003_600, "tokens": ["basis": "provider-total", "total": total],
         "attribution": "explicit", "coverage": "observed"]
    }
    static func parse(_ rows: [[String: Any]]) throws -> [UsageSourceReport] {
        try UsageSourceImport.parse(data(["schema": UsageSourceImport.schema, "reports": rows]))
    }
    static func require(_ condition: @autoclosure () throws -> Bool) throws { let value = try condition(); precondition(value) }
    static func rejects(_ body: () throws -> Void) {
        do { try body(); preconditionFailure("Invalid input accepted") } catch {}
    }
    @MainActor static func main() async throws {
        try parser()
        try persistence()
        try await cursor()
        try await cursorBackfillAndContexts()
        print("Usage tracking tests passed: strict metadata, independent lanes/identities, corrections, locked durability, Cursor attribution and session binding")
    }
    static func parser() throws {
        for provider in UsageSourceImport.providers { for lane in UsageSourceImport.lanes {
            let parsed = try parse([report(provider: provider, lane: lane)])
            precondition(parsed.count == 1 && parsed[0].provider == provider && parsed[0].lane == lane)
        } }
        let facts = try parse([report(lane: "local", total: 100), report(lane: "cloud", total: 40), report(lane: "account", total: 160)])
        precondition(facts.map { $0.tokens!.total! } == [100, 40, 160] && Set(facts.map(\.id)).count == 3)
        precondition(usageSourceMicros(9_007_199_254_740_991) == "9007199254.740991")
        precondition(usageSourceMicros(1) == "0.000001")
        var relabeled = report(); relabeled["period"] = ["start": 1_800_000_000, "end": 1_800_003_600, "label": "new display label"]
        let original = try parse([report()]), relabeledReports = try parse([relabeled])
        precondition(original[0].id == relabeledReports[0].id)
        rejects { _ = try UsageSourceImport.merge(relabeledReports, into: original) }
        var emailCase = report(); emailCase["account"] = ["email": " Person@Example.Invalid ", "plan_class": "personal"]
        try require(try parse([emailCase])[0].id == original[0].id)
        let unknownRead = UsageSourceRow.native(provider: "codex", lane: "account", source: "Synthetic", key: "test",
            period: .init(label: "Lifetime"), read: nil, tokens: nil)
        precondition(!unknownRead.observed_at_known)
        var epochReport = report(); epochReport["observed_at"] = 0
        let epoch = try parse([epochReport])[0]
        precondition(epoch.observed_at == 0)
        var expandedEmail = report(); expandedEmail["account"] = ["email": String(repeating: "İ", count: 160)]
        rejects { _ = try parse([expandedEmail]) }
        var changed = report(); changed["account"] = ["email": "person@example.invalid", "plan_class": "workspace"]
        try require(try parse([report(), changed]).count == 2)
        for field in ["prompt", "messages", "credentials", "token", "workspace"] {
            var row = report(); row[field] = "forbidden"; rejects { _ = try parse([row]) }
            row = report(); row["account"] = ["email": "person@example.invalid", field: "forbidden"]
            rejects { _ = try parse([row]) }
        }
        for numeric in ["9007199254740991.1", "1.0", "1e0", "9.007199254740991e15"] {
            let raw = "{\"schema\":\"ai-meter.usage-report/1\",\"reports\":[{\"report_id\":\"raw\",\"provider\":\"codex\",\"account\":{\"email\":\"synthetic@example.invalid\"},\"lane\":\"cloud\",\"source_label\":\"Synthetic\",\"period\":{\"label\":\"unknown\"},\"observed_at\":1,\"tokens\":{\"basis\":\"provider-total\",\"total\":\(numeric)},\"attribution\":\"explicit\",\"coverage\":\"observed\"}]}"
            rejects { _ = try UsageSourceImport.parse(Data(raw.utf8)) }
        }
        var row = report(); row["account"] = ["email": "person@example.invalid", "subject": "not-permitted-for-codex"]
        rejects { _ = try parse([row]) }
        row = report(); row["period"] = ["label": "2026-10-24"]
        let unknownBounds = try parse([row])[0]; precondition(unknownBounds.period.start == nil && unknownBounds.period.end == nil)
        for bad: [String: Any] in [["start": 2, "end": 1], ["start": 1], ["start": 1, "end": 1], ["start": true, "end": 3], [:]] {
            row = report(); row["period"] = bad; rejects { _ = try parse([row]) }
        }
        for bad: Any in [-1, 1.5, true, "40", 9_007_199_254_740_992 as Int64] {
            row = report(); row["tokens"] = ["basis": "provider-total", "total": bad]; rejects { _ = try parse([row]) }
        }
        row = report(); row["source_label"] = "hello\nworld"; rejects { _ = try parse([row]) }
        row = report(); row["tokens"] = NSNull(); row["model"] = NSNull()
        try require(try parse([row])[0].tokens == nil)
        row = report(total: 0); try require(try parse([row])[0].tokens?.total == 0)
        row["tokens"] = ["basis": "disjoint-v1", "input": 10, "output": 20, "cache_read": 3, "cache_write": 7, "total": 40]
        try require(try parse([row])[0].tokens?.total == 40)
        row["tokens"] = ["basis": "disjoint-v1", "input": 10, "output": 20, "cache_read": 3, "cache_write": 7, "total": 41]
        rejects { _ = try parse([row]) }
        row["tokens"] = ["basis": "provider-total", "input": 2, "total": 40]; rejects { _ = try parse([row]) }
        row = report(); row["attribution"] = "unallocated"; rejects { _ = try parse([row]) }
        rejects { _ = try parse([report(), report()]) }
        row = report(); row["reported_cost"] = ["currency": "USD", "micros": 1]; row["estimated_cost"] = ["currency": "EUR", "micros": 2]; row["credits_micros"] = 3
        let money = try parse([row])[0]
        precondition(money.reported_cost?.currency == "USD" && money.estimated_cost?.currency == "EUR" && money.credits_micros == 3)
        row["reported_cost"] = ["currency": "usd", "micros": 1]; rejects { _ = try parse([row]) }
        let base = try parse([report()]), second = try parse([report(id: "independent")])
        precondition(UsageSourceImport.overlaps(base[0], second[0]))
        precondition(UsageSourceImport.overlaps(base[0], unknownBounds))
        let same = try UsageSourceImport.merge(base, into: base); precondition(same == base)
        var correction = report(total: 80); correction["observed_at"] = 1_800_003_601
        let newer = try parse([correction]); try require(try UsageSourceImport.merge(newer, into: base) == newer)
        rejects { _ = try UsageSourceImport.merge(base, into: newer) }
        correction["observed_at"] = 1_800_003_600
        rejects { _ = try UsageSourceImport.merge(parse([correction]), into: base) }
    }
    static func persistence() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("sources.json"), store = UsageSourcePersistence(url: file)
        let base = try parse([report()]); _ = try store.commit(base)
        let bytes = try Data(contentsOf: file)
        try require(try store.commit(base) == base)
        var tiny = store; tiny.maximumSavedBytes = 2
        rejects { _ = try tiny.commit(parse([report(id: "another")])) }
        try require(try Data(contentsOf: file) == bytes)
        let lock = Darwin.open(file.appendingPathExtension("lock").path, O_RDWR | O_CLOEXEC)
        precondition(lock >= 0 && flock(lock, LOCK_EX | LOCK_NB) == 0)
        rejects { _ = try store.commit(base) }
        flock(lock, LOCK_UN); Darwin.close(lock)
        try require(try Data(contentsOf: file) == bytes)
        // Another writer's independent report survives the latest-reread merge.
        _ = try UsageSourcePersistence(url: file).commit(parse([report(id: "second")]))
        try require(try store.commit(parse([report(id: "third")])).count == 3)
        try Data("{\"schema\":\"future\"}".utf8).write(to: file)
        let invalid = try Data(contentsOf: file)
        rejects { _ = try store.commit(base) }
        try require(try Data(contentsOf: file) == invalid)
    }
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static func session(_ subject: String) throws -> CursorSession {
        let payload = try data(["sub": subject, "exp": now.timeIntervalSince1970 + 86400]).base64EncodedString()
            .replacingOccurrences(of: "=", with: "").replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        return CursorSession(accessToken: "synthetic.\(payload).signature")!
    }
    static func event(_ marker: String? = nil, total: Int = 40) -> [String: Any] {
        var row: [String: Any] = ["timestamp": now.addingTimeInterval(-3600).timeIntervalSince1970 * 1000,
            "model": "synthetic-unpriced", "tokenUsage": ["inputTokens": total, "outputTokens": 0, "cacheReadTokens": 0, "cacheWriteTokens": 0]]
        if let marker { row["cloudAgentId"] = marker }; return row
    }
    static func cursor() async throws {
        let a = try session("synthetic|account-a"), b = try session("synthetic|account-b")
        var current = a
        var client = CursorClient(loadSession: { _ in current }, publicationClock: { now })
        var unknown = event(nil, total: 120); unknown["isHeadless"] = true; unknown["hostingType"] = "CLOUD"
        let cloud = event("agent-1")
        client.activityTransport = { _, _, _ in (try data(["totalUsageEventsCount": 2, "usageEventsDisplay": [cloud, unknown]]), 200) }
        let first = try await client.readActivityForPublication(now: now) { _ in now.addingTimeInterval(-86400) }
        precondition(first.ledger.observedTotal == 160 && first.cloudLedger?.observedTotal == 40)
        precondition(first.tokenFieldsComplete == true && first.cloudTokenFieldsComplete == true)
        current = b; rejects { try first.validatePublication() }; current = a; try first.validatePublication()
        let second = try await client.readActivityForPublication(now: now) { subject in precondition(subject == a.subject); return now.addingTimeInterval(-86400) }
        precondition(second.cloudLedger == first.cloudLedger)
        let account = CursorActivityAccount(subject: a.subject, ledger: first.ledger, reportedCost: first.reportedCost,
            fetchedThrough: now, coveredSince: first.since, cloudLedger: first.cloudLedger, cloudReportedCost: first.cloudReportedCost,
            attributionSince: first.since, tokenFieldsComplete: first.tokenFieldsComplete, cloudTokenFieldsComplete: first.cloudTokenFieldsComplete)
        precondition(account.validCloudSubset)
        var chargeLedger = ActivityLedger()
        chargeLedger.add(now.addingTimeInterval(-3600), model: "reported", TokenCounts(requests: 1, cents: 0), now: now)
        let charges = UsageSourceRow.charges(chargeLedger, lane: "account", key: "synthetic", account: .init(subject: a.subject), read: now)
        precondition(charges.count == 1 && charges[0].report.reported_cost?.micros == 0)
        func reportedMicros(_ cents: Double) -> Int64? {
            var ledger = ActivityLedger()
            ledger.add(now.addingTimeInterval(-3600), model: "reported", TokenCounts(requests: 1, cents: cents), now: now)
            let rows = UsageSourceRow.charges(ledger, lane: "account", key: "synthetic", account: .init(), read: now)
            precondition(rows.count == 1)
            return rows[0].report.reported_cost?.micros
        }
        precondition(reportedMicros(1.23456) == 12_346)
        precondition(reportedMicros(-1) == nil && reportedMicros(.nan) == nil && reportedMicros(.infinity) == nil)
        precondition(reportedMicros(1_000_000_000_000) == nil)
        let encoder = PropertyListEncoder(); let saved = try encoder.encode(account)
        let restored = try PropertyListDecoder().decode(CursorActivityAccount.self, from: saved)
        precondition(restored == account && restored.validCloudSubset)
        let legacy = CursorActivityAccount(subject: a.subject, ledger: first.ledger, fetchedThrough: now, coveredSince: first.since)
        precondition(legacy.cloudLedger == nil && legacy.validCloudSubset)
        var bad = account; bad.cloudLedger!.add(now.addingTimeInterval(-3600), model: "synthetic-unpriced", TokenCounts(input: 1000), now: now)
        precondition(!bad.validCloudSubset)
        for charges in [false, true] {
            var hidden = account
            hidden.cloudLedger = ActivityLedger(); hidden.cloudReportedCost = ActivityLedger()
            precondition(hidden.cloudZeroIsVerified)
            var evidence = ActivityLedger(); evidence.accountingRawEvidence = [first.cloudLedger!]
            if charges { hidden.cloudReportedCost = evidence } else { hidden.cloudLedger = evidence }
            let decoded = try PropertyListDecoder().decode(CursorActivityAccount.self, from: encoder.encode(hidden))
            precondition(!decoded.validCloudSubset && !decoded.cloudZeroIsVerified,
                         "Cursor cannot certify zero from a ledger carrying another accounting basis's original evidence")
        }
        var missing = event("agent-2"); missing["tokenUsage"] = ["inputTokens": 1]
        client.activityTransport = { _, _, _ in (try data(["totalUsageEventsCount": 1, "usageEventsDisplay": [missing]]), 200) }
        let partial = try await client.readActivityForPublication(now: now) { _ in now.addingTimeInterval(-86400) }
        precondition(partial.tokenFieldsComplete == false && partial.cloudTokenFieldsComplete == false)
    }
    @MainActor static func cursorBackfillAndContexts() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let domain = "AIMeter.UsageSources.Synthetic.\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: domain)!
        defer { preferences.removePersistentDomain(forName: domain) }
        var context = ActivityDayContext(timeZone: TimeZone(secondsFromGMT: 0)!)
        var stamp = context.calendar.date(from: DateComponents(year: 2027, month: 1, day: 15, hour: 12, minute: 34))!
        let originalStamp = stamp
        let ownerA = "synthetic|backfill-a", ownerB = "synthetic|backfill-b"
        var active = ownerA
        let start = cursorRefreshStart(fetchedThrough: nil, coveredSince: nil, now: stamp, calendar: context.calendar)
        let legacyStart = start.addingTimeInterval(-10 * 86400)
        var legacyLedger = ActivityLedger()
        legacyLedger.add(legacyStart.addingTimeInterval(3600), model: "synthetic", TokenCounts(input: 1000), now: stamp, context: context)
        let legacy = CursorActivityAccount(subject: ownerA, ledger: legacyLedger, fetchedThrough: stamp.addingTimeInterval(-3600), coveredSince: legacyStart)
        precondition(cursorAttributedRefreshStart(account: legacy, now: stamp, calendar: context.calendar) == start)
        precondition(start == context.calendar.startOfDay(for: start))
        // Reproduce the old rolling-cutoff failure through the actual replacement algorithm.
        let rollingCutoff = stamp.addingTimeInterval(-90 * 86400)
        let formerlyDropped = rollingCutoff.addingTimeInterval(3600)
        precondition(formerlyDropped < start, "The old partial first day is outside the new complete civil-day interval")
        var partialFetched = ActivityLedger(), partialReplacement = ActivityLedger()
        partialFetched.add(formerlyDropped, model: "synthetic", TokenCounts(input: 40), now: stamp, context: context)
        partialReplacement.replaceDays(since: rollingCutoff, with: partialFetched)
        precondition(partialFetched.dayBuckets.count == 1 && partialReplacement.dayBuckets.isEmpty && !partialReplacement.hours.isEmpty)
        let historicalPartial = CursorActivityAccount(subject: ownerA, ledger: partialReplacement,
            fetchedThrough: stamp, coveredSince: rollingCutoff, cloudLedger: partialReplacement,
            cloudReportedCost: ActivityLedger(), attributionSince: rollingCutoff,
            tokenFieldsComplete: true, cloudTokenFieldsComplete: true)
        precondition(historicalPartial.validCloudSubset && historicalPartial.cloudHasExcludedEvidence && !historicalPartial.cloudZeroIsVerified,
                     "A previous writer's dropped first-day bucket must not certify zero for its wider rolling interval")
        var initial = CursorActivityAccounts(); initial.accounts[ownerA] = legacy; initial.lastSelectedSubject = ownerA
        let path = root.appendingPathComponent("activity-cursor.accounts-v1.plist")
        let encoder = PropertyListEncoder(); encoder.outputFormat = .binary
        try encoder.encode(initial).write(to: path)
        // The prior seconds cutoff landed mid-day; the corrected oldest civil day is fully retained.
        let oldest = start.addingTimeInterval(3600)
        let boundary = context.calendar.startOfDay(for: originalStamp).addingTimeInterval(-2 * 86400 + 20 * 3600)
        let recent = originalStamp.addingTimeInterval(-3600)
        let eventsA: [(Date, Int, String?)] = [(oldest, 40, "first-day"), (boundary, 5, "boundary"), (recent, 3, "today"), (recent, 120, nil)]
        let eventsB: [(Date, Int, String?)] = [(recent, 70, "other-account")]
        let accounts = AccountCache(preferences: preferences)
        func makeStore() -> ActivityStore {
            ActivityStore(accounts: accounts, preferences: preferences, cacheDirectory: root,
                readCursorAccount: { saved, now in
                    // Entire reader is synthetic; use the production start helper and actual publication/replacement path.
                    let capture = active, dayContext = context
                    let payload = try data(["sub": capture, "exp": now.timeIntervalSince1970 + 86400]).base64EncodedString()
                        .replacingOccurrences(of: "=", with: "").replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                    let session = CursorSession(accessToken: "synthetic.\(payload).signature")!
                    var client = CursorClient(loadSession: { _ in
                        guard capture == active else { throw CursorClientError.notSignedIn }; return session
                    }, publicationClock: { stamp })
                    client.activityTransport = { _, body, _ in
                        let lower = Double(body["startDate"] as! String)! / 1000
                        let records = (capture == ownerA ? eventsA : eventsB).filter { $0.0.timeIntervalSince1970 >= lower && $0.0 <= now }
                        let rows = records.map { time, count, marker -> [String: Any] in
                            var row: [String: Any] = ["timestamp": time.timeIntervalSince1970 * 1000, "model": "synthetic",
                                "tokenUsage": ["inputTokens": count, "outputTokens": 0, "cacheReadTokens": 0, "cacheWriteTokens": 0], "chargedCents": 0]
                            if let marker { row["cloudAgentId"] = marker }; return row
                        }
                        return (try data(["totalUsageEventsCount": rows.count, "usageEventsDisplay": rows]), 200)
                    }
                    return try await client.readActivityForPublication(now: now, recordingContext: dayContext) { subject in
                        cursorAttributedRefreshStart(account: saved[subject], now: now, calendar: dayContext.calendar)
                    }
                }, clock: { stamp })
        }
        func refresh(_ store: ActivityStore) async {
            store.refresh(enabled: [.cursor], force: true)
            while store.loading.contains(.cursor) { await Task.yield() }
            await store.waitForCursorCacheForTests()
            precondition(store.errors[.cursor] == nil && store.cursorPersistenceWarning == nil)
        }
        let first = makeStore(); await first.waitForCursorHistoryForTests(); await refresh(first)
        let a = first.cursorActivityAccounts.accounts[ownerA]!
        precondition(a.attributionSince == start && a.coveredSince == legacyStart && a.validCloudSubset)
        precondition(a.cloudLedger!.observedTotal == 48 && a.cloudLedger!.dayBuckets.values.contains { $0.start == start && $0.total == 40 })
        precondition(a.cloudLedger!.dayBuckets.values.contains { $0.end > stamp }, "Current partial day is a valid observed bucket")
        precondition(first.usageSourceRows().contains { $0.report.source_label == "Cursor earlier attribution unknown" && $0.report.tokens == nil })
        precondition(!first.usageSourceRows().contains { $0.report.lane == "cloud" && $0.report.tokens?.total == 0 })
        active = ownerB; stamp += 60; await refresh(first)
        precondition(first.cursorActivityAccounts.accounts[ownerB]?.cloudLedger?.observedTotal == 70)
        active = ownerA; stamp += 60; await refresh(first)
        precondition(first.cursorActivityAccounts.accounts[ownerA]?.cloudLedger?.observedTotal == 48)
        let restarted = makeStore(); await restarted.waitForCursorHistoryForTests()
        precondition(restarted.cursorActivityAccounts.accounts == first.cursorActivityAccounts.accounts)
        stamp += 60; await refresh(restarted)
        precondition(restarted.cursorActivityAccounts.accounts[ownerA]?.cloudLedger?.observedTotal == 48)
        // A new recording timezone leaves the old boundary context as excluded evidence,
        // while the newly fetched qualified subset remains contained in the account ledger.
        context = ActivityDayContext(timeZone: TimeZone(identifier: "Asia/Kathmandu")!)
        stamp += 60; await refresh(restarted)
        let changed = restarted.cursorActivityAccounts.accounts[ownerA]!
        precondition(changed.validCloudSubset && changed.cloudHasExcludedEvidence && !changed.cloudZeroIsVerified)
        precondition(changed.cloudLedger!.observedTotal == 48 && changed.cloudLedger!.hasPotentialOverlap)
        precondition(changed.cloudReportedCost!.hasPotentialOverlap)
        precondition(restarted.usageSourceRows().contains { $0.report.source_label == "Cursor excluded cloud evidence" && $0.report.tokens == nil })
        stamp += 60; await refresh(restarted)
        precondition(restarted.cursorActivityAccounts.accounts[ownerA]?.cloudLedger?.observedTotal == 48)
        let final = makeStore(); await final.waitForCursorHistoryForTests()
        precondition(final.cursorActivityAccounts.accounts == restarted.cursorActivityAccounts.accounts)

        // An all-excluded subset and an older hour-only remnant must never become verified zero.
        var excluded = changed
        let cutoff = context.calendar.startOfDay(for: stamp).addingTimeInterval(-86400)
        var parent = ActivityLedger(), subset = ActivityLedger(), charges = ActivityLedger()
        let utc = ActivityDayContext(timeZone: TimeZone(secondsFromGMT: 0)!)
        parent.add(cutoff.addingTimeInterval(3600), model: "synthetic", TokenCounts(input: 9), now: stamp, context: utc)
        subset = parent
        charges.add(cutoff.addingTimeInterval(3600), model: "reported", TokenCounts(requests: 1), now: stamp, context: utc)
        parent.replaceDays(since: cutoff, with: ActivityLedger()); subset.replaceDays(since: cutoff, with: ActivityLedger())
        charges.replaceDays(since: cutoff, with: ActivityLedger())
        excluded.ledger = parent; excluded.cloudLedger = subset; excluded.reportedCost = charges; excluded.cloudReportedCost = charges
        excluded.attributionSince = cutoff; excluded.coveredSince = cutoff
        precondition(excluded.validCloudSubset && excluded.cloudLedger!.dayBuckets.isEmpty && excluded.cloudHasExcludedEvidence && !excluded.cloudZeroIsVerified)
        excluded.ledger = ActivityLedger(); excluded.cloudLedger = ActivityLedger(); excluded.reportedCost = ActivityLedger(); excluded.cloudReportedCost = ActivityLedger()
        excluded.cloudLedger!.hours[hourKey(cutoff)] = 9
        precondition(excluded.validCloudSubset && !excluded.cloudZeroIsVerified)
        excluded.cloudLedger = ActivityLedger()
        precondition(excluded.cloudZeroIsVerified, "Only truly empty fully classified evidence may certify zero")
        var outside = changed
        outside.attributionSince = stamp
        precondition(!outside.validCloudSubset, "Qualified buckets must lie within their classification lower bound")
        outside = changed; outside.fetchedThrough = start.addingTimeInterval(-1)
        precondition(!outside.validCloudSubset, "Future qualified buckets cannot publish")
    }

}
