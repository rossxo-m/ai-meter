import Foundation
import SQLite3

/// Synthetic credentials, responses, preference domains, and archives only.
@main enum CursorIdentityTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let subjectA = "synthetic-issuer|account-A"
    static let subjectB = "different-issuer|account-A"
    static func check(_ condition: @autoclosure () -> Bool, _ message: String) { precondition(condition(), message) }
    static func json(_ object: Any) throws -> Data { try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) }
    static func session(_ subject: String = subjectA, signature: String = "synthetic", expiry: Date? = nil) throws -> CursorSession {
        var claims: [String: Any] = ["sub": subject]
        if let expiry { claims["exp"] = expiry.timeIntervalSince1970 }
        let payload = try json(claims).base64EncodedString().replacingOccurrences(of: "=", with: "")
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        guard let session = CursorSession(accessToken: "synthetic.\(payload).\(signature)") else {
            throw CursorClientError.notSignedIn
        }
        return session
    }
    static func summary(used: Double = 40) throws -> Data {
        try json(["membershipType": "pro", "billingCycleStart": now.addingTimeInterval(-3 * 3_600).timeIntervalSince1970,
                  "billingCycleEnd": now.addingTimeInterval(2 * 3_600).timeIntervalSince1970,
                  "individualUsage": ["plan": ["enabled": true, "totalPercentUsed": used]]])
    }
    static func report(_ subject: String = subjectA, used: Double? = 40, duration: Int? = 300,
                       reset: Date? = now.addingTimeInterval(2 * 3_600)) -> UsageReport {
        .init(entries: [.init(id: "cursor/plan", bucketId: "cursor", bucketName: "Included",
            window: .init(usedPercent: used, windowDurationMins: duration, resetsAt: reset?.timeIntervalSince1970))],
            plan: "Pro", accountIdentity: ProviderAccountIdentity(cursorSubject: subject)!)
    }

    final class SessionBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: CursorSession?
        init(_ value: CursorSession?) { self.value = value }
        func set(_ value: CursorSession?) { lock.lock(); self.value = value; lock.unlock() }
        func load(_ mode: CursorSession.ReadMode = .request) throws -> CursorSession {
            lock.lock(); defer { lock.unlock() }
            guard let value else { throw CursorClientError.notSignedIn }
            return value
        }
    }

    @MainActor static func main() async throws {
        try await responseBinding()
        try await failedAndInvalidReads()
        try await publicationExpiryAfterSessionReload()
        try await publicationRefusesBusyDatabase()
        try await publicationRaces()
        try await cancellation()
        try await failedMeterPublication()
        try await coldStartFailureHealth()
        try categoriesAndDedup()
        try retainedHistoryNamespaces()
        try retainedCadenceRoundtrip()
        unknownWindows()
        try snapshotCompatibility()
        print("Cursor identity tests passed: session-bound publication, retained metadata, categories, history isolation, and additive snapshot compatibility.")
    }

    static func responseBinding() async throws {
        let captured = try session()
        let box = SessionBox(captured)
        var calls: [(URL, [String: String])] = []
        let summaryData = try summary()
        let client = CursorClient(loadSession: box.load, transport: { url, headers in
            calls.append((url, headers)); return (summaryData, 200)
        })
        let pending = try await client.readForPublication(now: now)
        try pending.validatePublication()
        check(pending.report.account == nil, "Opaque identity must never become an email")
        check(pending.report.accountIdentity?.value == subjectA, "Complete subject namespace survives summary binding")
        check(calls.count == 1 && calls[0].1["Cookie"]?.contains(captured.cookieValue) == true, "Authenticated summary uses captured session")
        let pureSummary = try CursorUsage.report(from: summaryData)
        check(pureSummary.accountIdentity == nil, "Pure parser has no authenticated identity")

        calls = []
        let legacyData = try json(["gpt-4": ["numRequests": 20, "maxRequestUsage": 100],
                                  "startOfMonth": now.addingTimeInterval(-3_600).timeIntervalSince1970])
        let legacy = CursorClient(loadSession: box.load, transport: { url, headers in
            calls.append((url, headers))
            return url == CursorClient.summaryEndpoint ? (Data(), 404) : (legacyData, 200)
        })
        let old = try await legacy.readForPublication(now: now)
        try old.validatePublication()
        check(old.report.account == nil && old.report.accountIdentity == pending.report.accountIdentity, "Legacy identity uses same captured session")
        check(calls.count == 2 && calls[0].1 == calls[1].1, "404 fallback retains exact captured cookie")
        check(URLComponents(url: calls[1].0, resolvingAgainstBaseURL: false)?.queryItems?.first?.value == captured.userId,
              "Dashboard user ID stays separate from full subject identity")
        let pureLegacy = try CursorUsage.legacyReport(from: legacyData, now: now)
        check(pureLegacy.accountIdentity == nil, "Legacy pure parser stays unidentified")

        box.set(try session(subjectB))
        do { try old.validatePublication(); preconditionFailure("Fallback captured before switch must reject") }
        catch CursorClientError.sessionChanged(let identity) { check(identity.value == subjectA, "Rejection names only captured account metadata") }
    }

    static func failedAndInvalidReads() async throws {
        let a = try session()
        let box = SessionBox(a)
        for (data, status) in [(Data("{}".utf8), 200), (Data(), 500), (Data(), 401)] {
            let client = CursorClient(loadSession: box.load, transport: { _, _ in (data, status) })
            do { _ = try await client.readForPublication(now: now); preconditionFailure("Failed/invalid response cannot identify an account") }
            catch {}
        }
        for text in ["", "   ", "\n\t"] {
            check(ProviderAccountIdentity(cursorSubject: text) == nil, "Blank subject is invalid")
            do { _ = try session(text); preconditionFailure("Blank JWT subject must not reach transport") } catch {}
        }
        for text in ["synthetic-issuer|", "synthetic-issuer|  ", "|"] {
            do { _ = try session(text); preconditionFailure("An empty final JWT subject component must not reach transport") } catch {}
        }
        let expired = try session(expiry: now.addingTimeInterval(-1))
        var requests = 0
        let client = CursorClient(loadSession: { _ in expired }, transport: { _, _ in requests += 1; return (try summary(), 200) })
        do { _ = try await client.readForPublication(now: now); preconditionFailure("Expired session rejected before request") }
        catch let failure as CursorReadFailure { check(failure.cause as? CursorClientError == .loginExpired, "Explicit expiry is rejected with safe identity context") }
        check(requests == 0, "Expired session does not send a request")
        let failure = CursorClient(loadSession: box.load, transport: { _, _ in throw ProviderError.network("Cursor") })
        do { _ = try await failure.readForPublication(now: now); preconditionFailure("Network error must remain an error") }
        catch let failure as CursorReadFailure {
            check(failure.identity.value == subjectA && failure.errorDescription?.contains("reach Cursor") == true,
                  "Same-session failure carries safe captured identity context")
        }
        let switchedFailure = CursorClient(loadSession: box.load, transport: { _, _ in
            box.set(nil); throw ProviderError.network("Cursor")
        })
        do { _ = try await switchedFailure.readForPublication(now: now); preconditionFailure("Logout cannot retain live quota after network failure") }
        catch CursorClientError.sessionChanged {}
    }

    static func publicationExpiryAfterSessionReload() async throws {
        let expiry = now.addingTimeInterval(1)
        let captured = try session(expiry: expiry)
        var reloads = 0
        var currentTime = now
        let client = CursorClient(loadSession: { _ in
            reloads += 1
            // Model time advancing while the publication-time SQLite read is blocked.
            if reloads > 1 { currentTime = expiry.addingTimeInterval(1) }
            return captured
        }, publicationClock: { currentTime }, transport: { _, _ in (try summary(), 200) })
        let pending = try await client.readForPublication(now: now)
        do { try pending.validatePublication(); preconditionFailure("Expiry during session reload must reject publication") }
        catch CursorClientError.sessionChanged(let identity) { check(identity.value == subjectA, "Expiry rejection retains only safe identity context") }
        check(reloads == 2, "Publication expiry is checked after reloading the same session")
    }

    @MainActor static func publicationRefusesBusyDatabase() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("AIMeter.SyntheticCursor.\(UUID().uuidString).sqlite")
        var writer: OpaquePointer?
        check(sqlite3_open_v2(url.path, &writer, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK,
              "Synthetic session database opens")
        defer { sqlite3_close(writer); try? FileManager.default.removeItem(at: url) }
        check(sqlite3_exec(writer, "CREATE TABLE ItemTable(key TEXT PRIMARY KEY, value TEXT)", nil, nil, nil) == SQLITE_OK,
              "Synthetic session schema is prepared")
        var insert: OpaquePointer?
        check(sqlite3_prepare_v2(writer, "INSERT INTO ItemTable VALUES ('cursorAuth/accessToken', ?1)", -1, &insert, nil) == SQLITE_OK,
              "Synthetic token insert is prepared")
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        let syntheticToken = try session().accessToken
        check(sqlite3_bind_text(insert, 1, syntheticToken, -1, transient) == SQLITE_OK && sqlite3_step(insert) == SQLITE_DONE,
              "Only a synthetic credential is installed in the temporary fixture")
        sqlite3_finalize(insert)
        let client = CursorClient(loadSession: { try CursorSession.load(from: url, mode: $0) },
                                  transport: { _, _ in (try summary(), 200) })
        let pending = try await client.readForPublication(now: now)
        check(sqlite3_exec(writer, "BEGIN EXCLUSIVE", nil, nil, nil) == SQLITE_OK,
              "Synthetic writer holds the database lock during publication")
        defer { sqlite3_exec(writer, "ROLLBACK", nil, nil, nil) }
        let start = ProcessInfo.processInfo.systemUptime
        do { try pending.validatePublication(); preconditionFailure("Busy database cannot verify current sign-in") }
        catch CursorClientError.sessionChanged {}
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        check(elapsed < 0.5, "Publication check cannot wait two seconds on the UI actor for a database lock")
        print(String(format: "Synthetic busy Cursor publication refusal: %.3f ms", elapsed * 1_000))
    }

    @MainActor static func publicationRaces() async throws {
        let replacements: [CursorSession?] = [nil, try session(subjectB), try session(signature: "replacement")]
        for replacement in replacements {
            let domain = "AIMeter.CursorIdentity.Race.\(UUID().uuidString)"
            let prefs = UserDefaults(suiteName: domain)!
            defer { prefs.removePersistentDomain(forName: domain) }
            let cache = CursorAccountCache(preferences: prefs)
            let burn = BurnHistory(url: nil, now: now)
            let box = SessionBox(try session())
            var reject = false, accepted = 0, sampled = 0
            let client = CursorClient(loadSession: box.load, transport: { _, _ in (try summary(used: reject ? 99 : 40), 200) })
            let meter = ProviderMeter(provider: .cursor, preferences: prefs, publicationRead: {
                let result = try await client.readForPublication(now: now)
                if reject { box.set(replacement) }
                return result
            })
            meter.onResult = { report, date in
                if let report { accepted += 1; cache.record(report, at: date) }
            }
            meter.onSample = { report, date in sampled += 1; burn.record(.cursor, report: report, at: date) }
            meter.onCursorInvalidation = cache.markUnavailable
            meter.refresh(); try await settle(meter)
            check(accepted == 1 && sampled == 1 && cache.accounts.count == 1, "Baseline accepted read reaches cache and history")
            let initial = cache.accounts[0], history = burn.samples, readTime = meter.updatedAt!
            let labels = AccountClassificationStore(preferences: prefs)
            labels.set(.work, provider: .cursor, report: initial.report)
            cache.record(report(subjectB), at: readTime.addingTimeInterval(-1))
            reject = true
            meter.refresh(); try await settle(meter)
            check(meter.report == nil && meter.updatedAt == nil && meter.error?.contains("Refresh") == true,
                  "Logout/switch/token replacement clears live quota and reports refresh required")
            check(accepted == 1 && sampled == 1 && burn.samples == history, "Rejected publication cannot cache quotas or sample burn")
            let retained = cache.accounts.first { $0.id == initial.id }!
            check(retained.entries == initial.entries && retained.updatedAt == initial.updatedAt && retained.sourceUnavailable,
                  "Rejection marks retained metadata unavailable without changing successful read or quota")
            check(!cache.accounts.first { $0.id != initial.id }!.sourceUnavailable, "Unrelated nil-email identity is not merged or invalidated")
            let source = CapacityOverviewModel.Input(provider: .cursor, report: retained.report,
                observedAt: retained.updatedAt, source: .saved, healthy: true)
            let assessment = AccountPlanningModel.make([.init(source: source, category: .work, cadence: [:])],
                                                      now: readTime.addingTimeInterval(1), scenario: .idle)
            check(assessment.accounts[0].observedRemaining(at: readTime.addingTimeInterval(1)) == nil,
                  "Fresh saved duplicate cannot resurrect strict headroom after live rejection")
            // This synthetic fixture's billing cycle uses a fixed timestamp; evaluate conditional
            // planning at that timestamp independently from the runtime meter's receipt clock.
            let conditional = AccountPlanningModel.make([.init(source: .init(provider: .cursor, report: retained.report,
                observedAt: now, source: .saved, healthy: true), category: .work, cadence: [:])], now: now, scenario: .idle)
            check(conditional.accounts[0].remaining(at: now) != nil && conditional.accounts[0].reason.contains("conditional"),
                  "Unavailable source still supports explicit idle scenario using retained successful read")
            let historyKey = "cursor-account-v1/cursor/" + retained.id + "/3:pro"
            let hourKey = "cursor/plan/minutes:300"
            let measuredHours: [BurnHistory.CadenceHour] = [1, 2, 25].map { offset in
                .init(start: now.addingTimeInterval(-Double(offset) * 3_600), points: 10, coveredSeconds: 3_600)
            }
            let measured = BurnEvidence(samples: [:], cadence: [historyKey: [hourKey: measuredHours]])
            var healthy = retained.report; healthy.sourceUnavailable = false
            check(measured.workCapacity(.cursor, report: healthy, updatedAt: now, now: now) != nil,
                  "Synthetic baseline has enough known cadence for strict capacity")
            check(measured.workCapacity(.cursor, report: retained.report, updatedAt: now, now: now) == nil,
                  "Unavailable saved copy cannot resurrect an otherwise measured strict capacity")
            let restart = CursorAccountCache(preferences: prefs)
            check(restart.accounts.first { $0.id == initial.id }!.sourceUnavailable, "Failure health survives cache roundtrip")
            check(AccountClassificationStore(preferences: prefs).category(provider: .cursor, report: retained.report) == .work,
                  "Category survives logout rejection and restart")
            box.set(try session()); reject = false
            meter.refresh(); try await settle(meter)
            check(!cache.accounts.first { $0.id == initial.id }!.sourceUnavailable, "Accepted refresh restores health")
            let lastReport = meter.report, lastTime = meter.updatedAt
            let networkMeter = ProviderMeter(provider: .cursor, preferences: prefs, publicationRead: {
                try await CursorClient(loadSession: box.load, transport: { _, _ in throw ProviderError.network("Cursor") })
                    .readForPublication(now: now)
            })
            networkMeter.report = lastReport; networkMeter.updatedAt = lastTime
            networkMeter.refresh(); try await settle(networkMeter)
            check(networkMeter.report?.accountIdentity == lastReport?.accountIdentity && networkMeter.updatedAt == lastTime,
                  "Same-session network failure preserves last-known live state")
        }
    }

    @MainActor static func settle(_ meter: ProviderMeter) async throws {
        for _ in 0..<500 where meter.refreshing { try await Task.sleep(nanoseconds: 1_000_000) }
        check(!meter.refreshing, "Synthetic read must release refresh state")
    }

    static func cancellation() async throws {
        let box = SessionBox(try session())
        let client = CursorClient(loadSession: box.load, transport: { _, _ in
            try await Task.sleep(nanoseconds: 5_000_000_000)
            return (try summary(), 200)
        })
        let task = Task { try await client.readForPublication(now: now) }
        task.cancel()
        do { _ = try await task.value; preconditionFailure("Cancelled read must not return identified receipt") }
        catch is CancellationError {}
    }

    @MainActor static func failedMeterPublication() async throws {
        let domain = "AIMeter.CursorIdentity.Failure.\(UUID().uuidString)"
        let prefs = UserDefaults(suiteName: domain)!
        defer { prefs.removePersistentDomain(forName: domain) }
        let cache = CursorAccountCache(preferences: prefs)
        let burn = BurnHistory(url: nil, now: now)
        let original = report()
        cache.record(original, at: now)
        burn.record(.cursor, report: original, at: now)
        let history = burn.samples
        var resultCount = 0, sampleCount = 0
        let box = SessionBox(try session())
        let invalid = CursorClient(loadSession: box.load, transport: { _, _ in (Data("{}".utf8), 200) })
        let meter = ProviderMeter(provider: .cursor, preferences: prefs, publicationRead: {
            try await invalid.readForPublication(now: now)
        })
        meter.report = original; meter.updatedAt = now
        meter.onResult = { value, date in
            if let value { resultCount += 1; cache.record(value, at: date) }
        }
        meter.onSample = { value, date in sampleCount += 1; burn.record(.cursor, report: value, at: date) }
        meter.onCursorInvalidation = cache.markUnavailable
        meter.refresh(); try await settle(meter)
        check(resultCount == 0 && sampleCount == 0 && burn.samples == history &&
              cache.accounts[0].entries == original.entries && cache.accounts[0].updatedAt == now && cache.accounts[0].sourceUnavailable,
              "Invalid successful-looking response changes no accepted quota/read-time/history and invalidates saved freshness")
        check(meter.report?.accountIdentity == original.accountIdentity && meter.updatedAt == now && meter.error != nil,
              "Same-session invalid response retains explicit stale last-known state")

        let cacheBefore = prefs.data(forKey: CursorAccountCache.preferenceKey)
        let slow = CursorClient(loadSession: box.load, transport: { _, _ in
            try await Task.sleep(nanoseconds: 5_000_000_000)
            return (try summary(), 200)
        })
        let cancelled = ProviderMeter(provider: .cursor, preferences: prefs, publicationRead: {
            try await slow.readForPublication(now: now)
        })
        cancelled.report = original; cancelled.updatedAt = now
        cancelled.onResult = meter.onResult; cancelled.onSample = meter.onSample
        cancelled.refresh(); cancelled.cancel()
        try await Task.sleep(nanoseconds: 2_000_000)
        check(resultCount == 0 && sampleCount == 0 && burn.samples == history &&
              prefs.data(forKey: CursorAccountCache.preferenceKey) == cacheBefore,
              "Cancelled meter read publishes no live/cache/burn result")
        check(cancelled.report?.accountIdentity == original.accountIdentity && cancelled.updatedAt == now,
              "Cancellation never advances last successful live reading")
    }

    @MainActor static func coldStartFailureHealth() async throws {
        for mode in ["missing", "network", "invalid"] {
            let missingSession = mode == "missing"
            let domain = "AIMeter.CursorIdentity.Cold.\(UUID().uuidString)"
            let prefs = UserDefaults(suiteName: domain)!
            defer { prefs.removePersistentDomain(forName: domain) }
            let accepted = report(), sibling = report(subjectB)
            let old = CursorAccountCache(preferences: prefs)
            old.record(accepted, at: now); old.record(sibling, at: now.addingTimeInterval(-1))
            let cache = CursorAccountCache(preferences: prefs)
            let labels = AccountClassificationStore(preferences: prefs)
            labels.set(.personal, provider: .cursor, report: accepted)
            let syntheticSession = try session()
            let box = SessionBox(missingSession ? nil : syntheticSession)
            let client = CursorClient(loadSession: box.load, transport: { _, _ in
                if mode == "invalid" { return (Data("{}".utf8), 200) }
                throw ProviderError.network("Cursor")
            })
            let meter = ProviderMeter(provider: .cursor, preferences: prefs, publicationRead: {
                try await client.readForPublication(now: now)
            })
            var acceptedCount = 0
            meter.onResult = { result, date in
                if let result { acceptedCount += 1; cache.record(result, at: date) }
            }
            meter.onCursorInvalidation = cache.markUnavailable
            meter.refresh(); try await settle(meter)
            check(meter.report == nil && meter.updatedAt == nil && meter.error != nil && acceptedCount == 0,
                  "Cold-start failure cannot invent a current successful reading")
            let retained = cache.accounts.first { $0.id == accepted.accountIdentity!.key }!
            check(retained.sourceUnavailable && retained.updatedAt == now && retained.entries == accepted.entries,
                  "Cold-start failure invalidates fresh saved quota without altering successful evidence")
            let unrelated = cache.accounts.first { $0.id == sibling.accountIdentity!.key }!
            check(unrelated.sourceUnavailable == missingSession,
                  "Unknown session fails all local retained health closed; captured identity narrows failure to that account")
            let model = AccountPlanningModel.make([.init(source: .init(provider: .cursor, report: retained.report,
                observedAt: now, source: .saved, healthy: true), category: .personal, cadence: [:])], now: now, scenario: .idle)
            check(model.accounts[0].observedRemaining(at: now) == nil && model.accounts[0].remaining(at: now) != nil,
                  "Cold-start failed source retains only explicit conditional idle planning")
            check(labels.category(provider: .cursor, report: retained.report) == .personal, "Cold-start failure preserves category")
            cache.record(accepted, at: now.addingTimeInterval(1))
            check(!cache.accounts.first { $0.id == retained.id }!.sourceUnavailable,
                  "A later successful exact identity restores only its retained source health")
        }
    }

    @MainActor static func categoriesAndDedup() throws {
        let domain = "AIMeter.CursorIdentity.Cache.\(UUID().uuidString)"
        let prefs = UserDefaults(suiteName: domain)!
        defer { prefs.removePersistentDomain(forName: domain) }
        let cache = CursorAccountCache(preferences: prefs), labels = AccountClassificationStore(preferences: prefs)
        let original = report(), other = report(subjectB), caseDistinct = report(subjectA.lowercased())
        check(verifiedAccountIdentity(.cursor, report: original) != verifiedAccountIdentity(.cursor, report: other), "Subject namespace cannot collapse to user ID")
        check(verifiedAccountIdentity(.cursor, report: original) != verifiedAccountIdentity(.cursor, report: caseDistinct), "Subject case stays exact")
        check(labels.category(provider: .cursor, report: original) == .uncategorized, "Opaque Cursor default is Uncategorized")
        labels.set(.personal, provider: .cursor, report: original)
        var planChange = original; planChange.plan = "Enterprise"
        for value in [original, other, caseDistinct, planChange] { cache.record(value, at: now) }
        let restored = CursorAccountCache(preferences: prefs)
        check(restored.accounts.count == 3 && restored.accounts.first { $0.id == original.accountIdentity!.key }!.plan == "Enterprise",
              "Same exact account replaces plan without merging distinct/case-distinct subjects")
        check(AccountClassificationStore(preferences: prefs).category(provider: .cursor, report: planChange) == .personal, "Category survives plan/cache replacement")
        let inputs = restored.accounts.map { CapacityOverviewModel.Input(provider: .cursor, report: $0.report, observedAt: $0.updatedAt, source: .saved, healthy: true) }
            + [.init(provider: .cursor, report: planChange, observedAt: now, source: .current, healthy: true)]
        let dedup = CapacityOverviewModel.deduplicated(inputs)
        check(dedup.count == 3 && dedup.first { $0.id == "cursor/" + original.accountIdentity!.key }!.source == .current,
              "Current/saved exact dedup prefers live reading")
        var peer = original; peer.sourceDevice = "Synthetic peer"
        check(verifiedAccountIdentity(.cursor, report: peer) == nil, "Local typed support cannot claim peer identity")
        let data = prefs.data(forKey: CursorAccountCache.preferenceKey)!
        let rows = try JSONSerialization.jsonObject(with: data) as! [[String: Any]]
        let allowed = Set(["identity", "plan", "entries", "updatedAt", "sourceUnavailable"])
        check(rows.allSatisfy { Set($0.keys).isSubset(of: allowed) }, "Cache is explicit metadata allowlist")
        let text = String(decoding: data, as: UTF8.self)
        let syntheticToken = try session().accessToken
        check(!text.contains(syntheticToken) && !text.contains("accessToken") && !text.contains("cookie") && !text.contains("fingerprint"), "Cache has no credential fields or blob")
        for provider in [Provider.codex, .claude] {
            let value = UsageReport(entries: [], accountType: " Team ", workspace: " Studio ", account: " SAME@EXAMPLE.TEST ")
            check(verifiedAccountIdentity(provider, report: value) == "17:same@example.test4:team6:studio", "Existing email/workspace length-prefixed identity stays byte-identical")
        }
    }

    @MainActor static func retainedHistoryNamespaces() throws {
        let burn = BurnHistory(url: nil, now: now), unidentified = UsageReport(entries: report().entries, plan: "Pro")
        burn.record(.cursor, report: unidentified, at: now.addingTimeInterval(-3_600))
        let prior = burn.samples
        burn.record(.cursor, report: report(), at: now)
        check(burn.samples["unattributed-v2/cursor"] == prior["unattributed-v2/cursor"], "Unowned history remains byte-for-byte separate")
        check(burn.samples.keys.contains { $0.hasPrefix("cursor-account-v1/cursor/cursor-subject-v1/") }, "Cursor gets a new identified history namespace")
        check(burn.cadenceHours(.cursor, window: report().entries[0], report: report()).isEmpty, "Old unidentified sample never trains account cadence")
        let display = burn.retainedHistory(.cursor, window: report().entries[0], report: report(), observedAt: now, now: now)
        check(display.verified.count == 1 && display.providerReference.count == 1 && display.legacyAccount.isEmpty, "Earlier provider evidence stays separately labeled")
        let codex = UsageReport(entries: report().entries, plan: "Pro", account: "same@example.test")
        burn.record(.codex, report: codex, at: now)
        check(burn.samples["account-v2/codex/17:same@example.test0:0:/3:pro"] != nil, "Existing account-v2 email history namespace stays exact")
    }

    @MainActor static func retainedCadenceRoundtrip() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AIMeter.CursorCadence.\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("burn-history.plist")
        let burn = BurnHistory(url: url, now: now)
        let original = report()
        for hour in 0...2 {
            burn.record(.cursor, report: report(used: 20 + Double(hour) * 10),
                        at: now.addingTimeInterval(Double(hour - 2) * 3_600))
        }
        let before = burn.cadenceHours(.cursor, window: original.entries[0], report: original)
        check(!before.isEmpty, "Accepted account readings generate their own measured cadence")
        burn.flush()
        let restored = BurnHistory(url: url, now: now.addingTimeInterval(10 * 86_400))
        check(restored.cadenceHours(.cursor, window: original.entries[0], report: original) == before,
              "Identified Cursor cadence survives restart and an inactive login")
        var unavailable = original; unavailable.sourceUnavailable = true
        check(restored.cadenceHours(.cursor, window: original.entries[0], report: unavailable) == before,
              "Invalidated current freshness does not erase historical observed cadence")
        var nextPlan = original; nextPlan.plan = "Enterprise"
        check(restored.cadenceHours(.cursor, window: original.entries[0], report: nextPlan).isEmpty,
              "Plan replacement cannot migrate another plan's cadence")
    }

    static func unknownWindows() {
        for value in [report(used: nil), report(duration: nil), report(reset: nil), report(reset: now), report()] {
            let age = value.entries[0].window == report().entries[0].window ? 601.0 : 0.0
            let source = CapacityOverviewModel.Input(provider: .cursor, report: value, observedAt: now.addingTimeInterval(-age), source: .saved, healthy: true)
            let model = AccountPlanningModel.make([.init(source: source, category: .uncategorized, cadence: [:])], now: now, scenario: .cadence)
            check(model.accounts[0].remaining(at: now) == nil, "Missing quota/duration/reset/cadence and stale reads stay unknown")
        }
    }

    static func snapshotCompatibility() throws {
        let identity = ProviderAccountIdentity(cursorSubject: subjectA)!
        let decoded = try JSONDecoder().decode(ProviderAccountIdentity.self, from: JSONEncoder().encode(identity))
        check(decoded == identity, "Typed identity metadata roundtrip is exact")
        for kind in ["future_kind", "email"] {
            let data = try json(["provider": "cursor", "kind": kind, "value": subjectA])
            do { _ = try JSONDecoder().decode(ProviderAccountIdentity.self, from: data); preconditionFailure("Unknown identity cannot become verified") } catch {}
        }
        let document: [String: Any] = ["schema": "ai-meter.snapshot/1", "generated_at": "2027-01-15T08:00:00Z",
            "device": ["id": "synthetic", "name": "Synthetic", "platform": "macos"],
            "providers": [["provider": "cursor", "status": "ok", "account": NSNull(),
                "account_identity": identity.snapshot, "updated_at": "2027-01-15T08:00:00Z", "windows": []]],
            "cursor_accounts": [["account_identity": identity.snapshot, "updated_at": "2027-01-15T08:00:00Z", "windows": []]],
            "codex_accounts": [["email": "same@example.test", "updated_at": "2027-01-15T08:00:00Z",
                "windows": [["id": "main/session", "used_pct": 40, "duration_min": 300]]]]]
        let peer = PeerDevice.parse(try json(document), fetchedAt: now, overrides: UserOverrides())!
        check(peer.accounts.count == 1 && peer.accounts[0].0 == .codex, "Additive Cursor fields do not change old peer reader or Codex import")
    }
}
