import Foundation

/// All transports, credentials and usage rows are synthetic; no provider or filesystem access.
@main enum CursorPlanCalibrationTests {
    static let epoch = Date(timeIntervalSince1970: 1_800_000_000)
    static func check(_ value: Bool, _ message: String) { precondition(value, message) }
    static func json(_ value: Any) throws -> Data { try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) }
    static func session(_ subject: String = "synthetic|account-A", signature: String = "test") throws -> CursorSession {
        let payload = try json(["sub": subject]).base64EncodedString().replacingOccurrences(of: "=", with: "")
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        return CursorSession(accessToken: "synthetic.\(payload).\(signature)")!
    }
    static func event(_ second: Double, input: Any = 10, output: Any = 2, kind: String = "USAGE_EVENT_KIND_INCLUDED_IN_PRO",
                      model: String = "synthetic-model") -> [String: Any] {
        ["timestamp": String(Int64(epoch.addingTimeInterval(second).timeIntervalSince1970 * 1_000)),
         "model": model, "kind": kind, "tokenUsage": ["inputTokens": input, "outputTokens": output,
           "cacheReadTokens": 900, "cacheWriteTokens": 800], "text": "must never survive parsing"]
    }

    @MainActor final class Harness {
        var now = epoch
        var active: CursorSession?
        var plan = "pro"
        var reset = epoch.addingTimeInterval(86_400).timeIntervalSince1970
        var used = 20.0
        var rows: [[String: Any]] = []
        var pages: [Int: ([[String: Any]], Int)] = [:]
        var summaryCalls = 0
        var eventCalls = 0
        var requests: [[String: Any]] = []
        var summaryHook: ((Int) throws -> Void)?
        var eventHook: (() throws -> Void)?
        var status = 200
        lazy var reader = CursorPlanCalibrationReader(client: CursorClient(loadSession: { [unowned self] _ in
            guard let active = self.active else { throw CursorClientError.notSignedIn }; return active
        }, publicationClock: { [unowned self] in self.now }, transport: { [unowned self] url, headers in
            self.summaryCalls += 1
            try self.summaryHook?(self.summaryCalls)
            check(url == CursorClient.summaryEndpoint, "Only summary quota requests")
            check(headers["Cookie"]?.contains("synthetic") == true, "Same synthetic captured session")
            let body: [String: Any] = ["membershipType": self.plan,
                "billingCycleStart": epoch.addingTimeInterval(-86_400).timeIntervalSince1970,
                "billingCycleEnd": self.reset,
                "individualUsage": ["plan": ["enabled": true, "totalPercentUsed": self.used,
                    "autoPercentUsed": 10, "apiPercentUsed": 5],
                    "onDemand": ["enabled": true, "used": 100, "limit": 1_000]]]
            return (try json(body), 200)
        }, postTransport: { [unowned self] url, body, headers in
            self.eventCalls += 1
            self.requests.append(body)
            try self.eventHook?()
            check(url == CursorClient.eventsEndpoint, "No full history or model turns")
            check(headers["Cookie"]?.contains("synthetic") == true, "Captured session in events")
            let page = body["page"] as! Int
            let batch = self.pages[page] ?? (self.rows, self.rows.count)
            return (try json(["totalUsageEventsCount": String(batch.1), "usageEventsDisplay": batch.0]), self.status)
        }), clock: { [unowned self] in self.now })
        init() throws { active = try session() }
        func advance(_ seconds: Double = 60) { now = now.addingTimeInterval(seconds) }
        func accepted() async throws -> UsageReport {
            let pending = try await reader.read(); try pending.validatePublication(); return pending.report
        }
    }
    static func counter(_ report: UsageReport) -> PlanYieldCounter? { report.planYieldReading?.counters["cursor/plan"] }
    static func unknown(_ report: UsageReport) -> Bool {
        counter(report) == nil && report.planYieldReading?.unavailable["cursor/plan"] != nil
    }

    @MainActor static func main() async throws {
        try await incrementalAndScopes()
        try await publicationAndIdentity()
        try await bindingsAndPauses()
        try await incompleteMetadata()
        try await paginationAndBounds()
        try await bracketChanges()
        print("Cursor plan calibration tests passed: incremental counters, publication binding, unsupported scopes, metadata completeness, pagination, and quota brackets.")
    }

    @MainActor static func incrementalAndScopes() async throws {
        let h = try Harness()
        let initial = try await h.accepted()
        check(counter(initial)?.total == 0 && h.eventCalls == 0, "First read starts prospective baseline")
        for id in ["auto/plan", "api/plan", "on_demand/plan"] {
            if case .unsupported = initial.planYieldScopes[id] {} else { preconditionFailure("Explicit unsupported scope") }
            check(initial.planYieldReading?.unavailable[id] != nil, "Unsupported reason for every actual allowance")
        }
        check(initial.planYieldScopes["cursor/plan"] == .all, "Native included kind covers only included plan")
        h.advance(); h.used = 25; h.rows = [event(-1), event(0), event(15), event(50, input: "40", output: "8")]
        let next = try await h.accepted()
        check(counter(next)?.total == 60, "Exclude exact lower boundary and cache counts")
        check(counter(next)?.generation == counter(initial)?.generation, "Stable cumulative generation")
        check(counter(next)?.basis == "input_output_tokens", "Explicit token basis")
        check(next.planYieldReading?.unavailable["cursor/plan"] == nil, "Successful metadata clears unavailable")
        check(h.requests[0]["startDate"] as? String == String(Int64(epoch.timeIntervalSince1970 * 1_000)), "Incremental start")
        check(h.requests[0]["pageSize"] as? Int == 100 && h.summaryCalls == 3, "Bounded request bracket")
        h.advance(); h.used = 30; h.rows = [event(60), event(100, input: 3, output: 4)]
        let third = try await h.accepted()
        check(counter(third)?.total == 67, "Second interval adds only new metadata")
        let encoded = try JSONEncoder().encode(third.planYieldReading)
        check(!String(decoding: encoded, as: UTF8.self).contains("must never survive"), "No raw text enters retained metadata")
    }

    @MainActor static func publicationAndIdentity() async throws {
        let h = try Harness()
        let unpublished = try await h.reader.read()
        h.advance()
        let fresh = try await h.accepted()
        check(h.eventCalls == 0 && counter(fresh)?.total == 0, "Unpublished baseline never advances")
        do { try unpublished.validatePublication(); preconditionFailure("Out-of-order publication rejected") }
        catch CursorClientError.activityIncomplete {}
        h.advance(); _ = try await h.accepted()
        h.advance(); h.rows = [event(170)]
        let pending = try await h.reader.read()
        h.active = try session("synthetic|account-B")
        do { try pending.validatePublication(); preconditionFailure("Account switch after read rejected") }
        catch CursorClientError.sessionChanged {}
        h.advance()
        let changed = try await h.accepted()
        check(counter(changed)?.total == 0, "Account changes clear baseline")
        h.advance(); h.rows = [event(290)]
        let logout = try await h.reader.read()
        h.active = nil
        do { try logout.validatePublication(); preconditionFailure("Logout after read rejected") }
        catch CursorClientError.sessionChanged {}
        h.active = try session("synthetic|account-B", signature: "renewed")
        h.advance(); check(counter(try await h.accepted())?.total == 0, "Renewed login starts baseline after rejection")
    }

    @MainActor static func bindingsAndPauses() async throws {
        let h = try Harness()
        let first = try await h.accepted()
        h.advance(); h.plan = "pro_plus"
        let plan = try await h.accepted()
        check(counter(plan)?.generation != counter(first)?.generation && h.eventCalls == 0, "Provider plan binding")
        h.advance(); h.reset += 86_400
        let reset = try await h.accepted()
        check(counter(reset)?.generation != counter(plan)?.generation && h.eventCalls == 0, "Reset binding")
        h.advance(601)
        let gap = try await h.accepted()
        check(counter(gap)?.generation != counter(reset)?.generation && h.eventCalls == 0, "No history fetch after long gaps")
        h.reader.invalidate(); h.advance()
        let resumed = try await h.accepted()
        check(counter(resumed)?.generation != counter(gap)?.generation && h.eventCalls == 0, "Paused resumption is prospective")
        h.advance(); h.plan = "unknown"
        check(unknown(try await h.accepted()), "Missing provider plan never calibrates")
        h.advance(); h.plan = "pro"
        check(counter(try await h.accepted())?.total == 0 && h.eventCalls == 0, "Unavailable binding reset")
    }

    @MainActor static func incompleteMetadata() async throws {
        var missing = event(30); missing["tokenUsage"] = ["inputTokens": 5]
        let invalid: [[[String: Any]]] = [
            [missing], [event(30, kind: "USAGE_EVENT_KIND_UNKNOWN")],
            [event(30, kind: "USAGE_EVENT_KIND_ON_DEMAND")],
            [event(30), event(30)], [event(61)],
            [event(30, input: -1)], [event(30, input: true)], [event(30, output: 1.5)],
            [event(30, input: "1e3")], [event(30, input: "9007199254740991.1")]
        ]
        for rows in invalid {
            let h = try Harness(); _ = try await h.accepted(); h.advance(); h.rows = rows
            let report = try await h.accepted()
            check(unknown(report) && report.entries.first?.window.usedPercent == 20, "Bad metadata preserves quota with unknown coverage")
            h.advance(); h.rows = []
            check(counter(try await h.accepted())?.total == 0, "Invalid interval restarts source generation")
        }
        let h = try Harness(); _ = try await h.accepted(); h.advance(); h.status = 500
        check(unknown(try await h.accepted()), "Event request failure preserves valid quota")
    }

    @MainActor static func paginationAndBounds() async throws {
        let h = try Harness(); _ = try await h.accepted(); h.advance()
        h.pages = [1: ((1...100).map { event(Double($0) / 10, input: 1, output: 0) }, 101),
                   2: ([event(20, input: 2, output: 0)], 101)]
        check(counter(try await h.accepted())?.total == 102 && h.eventCalls == 2, "Complete multi-page interval")
        let partial = try Harness(); _ = try await partial.accepted(); partial.advance()
        partial.pages = [1: ([event(30)], 2)]
        check(unknown(try await partial.accepted()) && partial.eventCalls == 1, "Short intermediate page rejects completeness")
        let changed = try Harness(); _ = try await changed.accepted(); changed.advance()
        changed.pages = [1: ((1...100).map { event(Double($0) / 10) }, 101), 2: ([event(20)], 102)]
        check(unknown(try await changed.accepted()), "Changed total count across pages")
        let overflow = try Harness(); _ = try await overflow.accepted(); overflow.advance()
        overflow.pages = [1: ([event(30)], 1001)]
        check(unknown(try await overflow.accepted()) && overflow.eventCalls == 1, "Reject excessive event counts")
        let oversized = try Harness(); _ = try await oversized.accepted(); oversized.advance()
        var row = event(30); row["ignored"] = String(repeating: "x", count: 4_194_304); oversized.rows = [row]
        check(unknown(try await oversized.accepted()), "Bound raw response volume before JSON decode")
    }

    @MainActor static func bracketChanges() async throws {
        let h = try Harness(); _ = try await h.accepted(); h.advance(); h.rows = [event(30)]
        h.summaryHook = { call in if call == 3 { h.used += 1 } }
        let changed = try await h.accepted()
        check(unknown(changed) && changed.entries.first?.window.usedPercent == 21, "Quota changes inside bracket cannot train")
        let switched = try Harness(); _ = try await switched.accepted(); switched.advance()
        switched.eventHook = { switched.active = try session("synthetic|account-B") }
        let pending = try await switched.reader.read()
        do { try pending.validatePublication(); preconditionFailure("Switch during events rejects entire captured session") }
        catch CursorClientError.sessionChanged {}
        let missing = try Harness(); _ = try await missing.accepted(); missing.advance()
        missing.summaryHook = { call in if call == 3 { throw ProviderError.network("Cursor") } }
        check(unknown(try await missing.accepted()), "Failed second quota bracket retains first valid quota only")
    }
}
