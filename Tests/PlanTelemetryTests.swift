import Foundation

/// Native OTLP fixtures use invented identities and never read provider state.
@main enum PlanTelemetryTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static var assertions = 0
    static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        assertions += 1
        precondition(condition(), message)
    }
    static func json(_ object: Any) throws -> Data { try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) }
    static func nano(_ seconds: Double) -> String { String(UInt64(now.addingTimeInterval(seconds).timeIntervalSince1970) * 1_000_000_000) }
    static func attribute(_ key: String, _ value: String) -> [String: Any] { ["key": key, "value": ["stringValue": value]] }
    static func count(_ key: String, _ value: Int) -> [String: Any] { ["key": key, "value": ["intValue": String(value)]] }

    static func metric(value: Any = "100", time: Double = -30, start: Double = -100,
                       account: String = "synthetic-account", org: String = "synthetic-org", email: String? = "synthetic@example.test",
                       model: String = "claude-sonnet-4-6", type: String = "input", customer: String = "claude_ai",
                       monotonic: Bool = true, temporality: Int = 2, session: String = "synthetic-session") throws -> Data {
        var attributes = [attribute("user.account_uuid", account), attribute("organization.id", org), attribute("session.id", session),
                          attribute("model", model), attribute("type", type), attribute("prompt", "PRIVATE PROMPT BODY")]
        if let email { attributes.append(attribute("user.email", email)) }
        return try json(["resourceMetrics": [["resource": ["attributes": [attribute("user.customer_type", customer)]],
            "scopeMetrics": [["metrics": [["name": "claude_code.token.usage", "sum": ["aggregationTemporality": temporality,
                "isMonotonic": monotonic, "dataPoints": [["attributes": attributes, "startTimeUnixNano": nano(start),
                    "timeUnixNano": nano(time), "asInt": value]]]]]]]]]])
    }

    static func log(time: Double = -20, eventTime: String? = nil, input: Int = 100, output: Int = 50,
                    cached: Int = 20, account: String = "synthetic-workspace", email: String? = "synthetic@example.test",
                    auth: String = "Chatgpt", response: String = "response.completed", model: String = "gpt-5.5") throws -> Data {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let timestamp = eventTime ?? formatter.string(from: now.addingTimeInterval(time))
        var attributes = [attribute("event.name", "codex.sse_event"), attribute("event.kind", response), attribute("auth_mode", auth),
            attribute("user.account_id", account), attribute("conversation.id", "synthetic-conversation"), attribute("model", model),
            attribute("event.timestamp", timestamp), attribute("input_token_count", String(input)), attribute("output_token_count", String(output)),
            count("cached_token_count", cached), count("cache_write_token_count", 0), count("reasoning_token_count", 10),
            attribute("prompt", "PRIVATE PROMPT BODY"), attribute("tool_arguments", "PRIVATE TOOL DATA")]
        if let email { attributes.append(attribute("user.email", email)) }
        return try json(["resourceLogs": [["scopeLogs": [["logRecords": [["timeUnixNano": nano(time),
            "body": ["stringValue": "PRIVATE RESPONSE BODY"], "attributes": attributes]]]]]]])
    }

    static func report(provider: Provider = .claude, scope: PlanYieldScope = .all) -> UsageReport {
        var report = UsageReport(entries: [UsageEntry(id: "main", bucketId: provider.rawValue, bucketName: "Synthetic plan",
            window: RateLimitWindow(usedPercent: 20, windowDurationMins: 10_080, resetsAt: now.timeIntervalSince1970 + 1000))])
        report.account = "synthetic@example.test"
        report.accountUuid = "synthetic-account"
        report.calibrationOrganizationID = "synthetic-org"
        report.calibrationAccountID = "synthetic-workspace"
        report.planYieldScopes = ["main": scope]
        return report
    }

    @MainActor static func main() throws {
        let suite = "PlanTelemetryTests." + UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let store = PlanTelemetryStore(preferences: preferences)
        let claude = report()
        func reading(_ report: UsageReport = claude, provider: Provider = .claude, at: Date = now) -> PlanYieldCounter? {
            store.reading(provider: provider, report: report, at: at).counters["main"]
        }

        check(reading() == nil, "No telemetry is unknown")
        try store.ingest(metric(), signal: .metrics, at: now)
        check(reading()?.total == 0, "The first cumulative point establishes a prospective baseline")
        try store.ingest(metric(value: "140", time: -20), signal: .metrics, at: now)
        check(reading()?.total == 40, "Only the subsequent input delta counts")
        check(reading()?.basis == "input_output_tokens" && reading()?.unit == .tokens, "Basis and unit are explicit")
        try store.ingest(metric(value: "140", time: -20), signal: .metrics, at: now)
        try store.ingest(metric(value: "120", time: -25), signal: .metrics, at: now)
        check(reading()?.total == 40, "Duplicates and out-of-order cumulative points do not count")
        try store.ingest(metric(value: "30", time: -19, type: "output"), signal: .metrics, at: now)
        try store.ingest(metric(value: "45", time: -18, type: "output"), signal: .metrics, at: now)
        check(reading()?.total == 55, "Input and output series have independent baselines")
        try store.ingest(metric(value: "9999", time: -17, type: "cacheRead"), signal: .metrics, at: now)
        check(reading()?.total == 55, "Cache usage does not enter the token basis")
        let beforeReset = reading()!.generation
        try store.ingest(metric(value: "10", time: -16, start: -17), signal: .metrics, at: now)
        check(reading()?.generation != beforeReset, "A cumulative reset invalidates pending quota intervals")
        try store.ingest(metric(value: "20", time: -15, start: -17), signal: .metrics, at: now)
        check(reading()?.total == 65, "A new cumulative start establishes a fresh baseline")
        try store.ingest(metric(value: "1", time: -14, start: -17), signal: .metrics, at: now)
        try store.ingest(metric(value: "3", time: -13, start: -17), signal: .metrics, at: now)
        check(reading()?.total == 67, "A reduced counter cannot subtract or replay prior usage")
        check(reading(report(scope: .family("sonnet")))?.total == 67, "Known native Claude family scope matches")
        check(reading(report(scope: .family("opus"))) == nil, "Another family has no counter")
        check(reading(report(scope: .family("net"))) == nil, "Arbitrary family substring matching is unsupported")
        check(reading(report(scope: .model("claude-sonnet-4-6")))?.total == 67, "Exact model scope matches")
        check(reading(report(scope: .model("sonnet"))) == nil, "Model aliases are never guessed")
        check(reading(report(scope: .unsupported("Synthetic unknown surface"))) == nil, "Unsupported surface stays unknown")
        var missing = claude
        missing.calibrationOrganizationID = nil
        check(reading(missing) == nil, "Claude organization identity is required")
        missing = claude; missing.accountUuid = "another-account"
        check(reading(missing) == nil, "Another account cannot borrow native telemetry")
        missing = claude; missing.calibrationOrganizationID = "another-org"
        check(reading(missing) == nil, "Another organization cannot borrow native telemetry")
        missing = claude; missing.account = "another@example.test"
        check(reading(missing) == nil, "A present event email must match the report")
        check(reading(at: now.addingTimeInterval(100)) == nil, "Inactive native counters become explicitly stale")

        let generation = reading()!.generation
        let restored = PlanTelemetryStore(preferences: preferences)
        check(restored.reading(provider: .claude, report: claude, at: now).counters["main"]?.total == 67, "Metadata survives collector restart")
        try restored.ingest(metric(value: "3", time: -13, start: -17), signal: .metrics, at: now)
        check(restored.reading(provider: .claude, report: claude, at: now).counters["main"]?.generation == generation,
              "Collector restart preserves its generation and cumulative baseline")
        let persisted = String(data: preferences.data(forKey: PlanTelemetryStore.preferenceKey)!, encoding: .utf8)!
        check(!persisted.contains("PRIVATE") && !persisted.contains("synthetic-session") && !persisted.contains("synthetic@example.test")
              && !persisted.contains("synthetic-account"), "Only hashed identity and numeric metadata are retained")

        store.reset()
        for payload in [try metric(customer: "api"), try metric(monotonic: false), try metric(temporality: 1),
                        try metric(model: "custom-sonnet-wrapper"), try metric(time: 1), try metric(account: ""), try metric(org: "")] {
            try store.ingest(payload, signal: .metrics, at: now)
        }
        check(reading() == nil && store.receivedCount == 0, "API, delta, ambiguous model, future and unidentified telemetry are rejected")
        for invalid in [try metric(value: "1.5"), try metric(value: "-1"), try metric(value: true), try metric(value: "9007199254740992")] {
            do { try store.ingest(invalid, signal: .metrics, at: now); check(false, "Invalid integer must fail decoding") }
            catch { check(true, "Invalid integer rejected") }
        }
        do { try store.ingest(Data(repeating: 32, count: PlanTelemetryStore.maximumBytes + 1), signal: .metrics, at: now); check(false, "Oversize must fail") }
        catch { check(true, "Oversize body rejected before JSON decoding") }

        let codex = report(provider: .codex)
        try store.ingest(log(), signal: .logs, at: now)
        check(reading(codex, provider: .codex)?.total == 130, "Codex counts completed uncached input plus output")
        try store.ingest(log(), signal: .logs, at: now)
        check(reading(codex, provider: .codex)?.total == 130, "Native completion retry is deduplicated")
        try store.ingest(log(time: -19), signal: .logs, at: now)
        check(reading(codex, provider: .codex)?.total == 260, "Distinct native completion timestamps count")
        let beforeLate = reading(codex, provider: .codex)!
        try store.ingest(log(time: -21), signal: .logs, at: now)
        let afterLate = reading(codex, provider: .codex)!
        check(afterLate.total == 390 && afterLate.observedAt == beforeLate.observedAt,
              "Distinct late completion preserves the complete total and freshest event time")
        check(afterLate.generation != beforeLate.generation, "A late completion invalidates the pending quota interval")
        try store.ingest(log(time: -21), signal: .logs, at: now)
        check(reading(codex, provider: .codex) == afterLate, "Replayed late completions neither add tokens nor rotate generation again")
        try store.ingest(log(time: -18, auth: "ApiKey"), signal: .logs, at: now)
        try store.ingest(log(time: -18, response: "response.output_text.delta"), signal: .logs, at: now)
        check(reading(codex, provider: .codex)?.total == 390, "API usage and incomplete events are excluded")
        missing = codex; missing.calibrationAccountID = "another-workspace"
        check(reading(missing, provider: .codex) == nil, "Codex workspace ID must match exactly")
        missing = codex; missing.calibrationAccountID = nil
        check(reading(missing, provider: .codex) == nil, "Codex email alone never establishes an account")
        check(reading(report(provider: .codex, scope: .model("gpt-5.5")), provider: .codex)?.total == 390, "Codex exact native model matches")
        check(reading(report(provider: .codex, scope: .family("gpt")), provider: .codex) == nil, "Codex families are never inferred")
        let restarted = PlanTelemetryStore(preferences: preferences)
        try restarted.ingest(log(time: -19), signal: .logs, at: now)
        check(restarted.reading(provider: .codex, report: codex, at: now).counters["main"]?.total == 390,
              "Completion deduplication survives collector restart")
        try store.ingest(log(time: -18, eventTime: "invalid-timestamp"), signal: .logs, at: now)
        try store.ingest(log(time: -18, cached: 101), signal: .logs, at: now)
        try store.ingest(log(time: -18, email: ""), signal: .logs, at: now)
        check(reading(codex, provider: .codex)?.total == 390, "Malformed timestamps, impossible cache counts and invalid email are excluded")

        store.reset()
        try store.ingest(metric(value: "100", time: -200, start: -300), signal: .metrics, at: now)
        try store.ingest(metric(value: "140", time: -190, start: -300), signal: .metrics, at: now)
        let beforeNewSeries = preferences.data(forKey: PlanTelemetryStore.preferenceKey)!
        let previousGeneration = (try JSONSerialization.jsonObject(with: beforeNewSeries) as! [String: Any])["generation"] as! String
        try store.ingest(metric(value: "100", time: -10, model: "claude-opus-4-8"), signal: .metrics, at: now)
        check(reading()?.generation != previousGeneration, "A first-seen native series cannot bridge omitted initial usage into a quota interval")
        try store.ingest(metric(value: "110", time: -9, model: "claude-opus-4-8"), signal: .metrics, at: now)
        check(reading()?.total == 50, "Fresh activity in another model preserves prior inactive model totals")
        check(reading(report(scope: .family("sonnet"))) == nil, "Freshness follows the selected family")
        check(reading(report(scope: .family("opus")))?.total == 10, "The fresh family has its own exact counter")
        store.reset()
        for index in 0..<65 {
            try store.ingest(metric(time: -1, model: "claude-sonnet-4-\(index)"), signal: .metrics, at: now)
        }
        check(reading() == nil && store.status.contains("capacity"), "Capacity saturation explicitly pauses learning")
        let metadata = try JSONSerialization.jsonObject(with: preferences.data(forKey: PlanTelemetryStore.preferenceKey)!) as! [String: Any]
        check((metadata["counters"] as! [String: Any]).count == 64, "Persisted scopes remain bounded")
        check(PlanTelemetryStore(preferences: preferences).reading(provider: .claude, report: claude, at: now).counters.isEmpty,
              "Capacity pause survives collector restart")
        check(reading(at: now.addingTimeInterval(8 * 86_400)) == nil, "Expired counters never reappear as current readings")
        testHTTP()
        print("Plan telemetry tests passed (\(assertions) assertions)")
    }

    static func testHTTP() {
        let token = String(repeating: "a", count: 64)
        func request(path: String = "/v1/metrics", auth: String? = nil, length: String = "2", extra: String = "", type: String = "application/json", body: String = "{}") -> Data {
            Data("POST \(path) HTTP/1.1\r\nHost: 127.0.0.1:4319\r\nAuthorization: Bearer \(auth ?? token)\r\nContent-Type: \(type)\r\nContent-Length: \(length)\r\n\(extra)\r\n\(body)".utf8)
        }
        func rejected(_ data: Data, _ code: Int) -> Bool {
            var parser = PlanTelemetryRequestParser(token: token)
            if case .rejected(let result) = parser.append(data) { return result == code }
            return false
        }
        var parser = PlanTelemetryRequestParser(token: token)
        let valid = request()
        check({ if case .incomplete = parser.append(valid.prefix(20)) { return true }; return false }(), "Split headers wait for completion")
        check({ if case .request(.metrics, let data) = parser.append(valid.dropFirst(20)) { return data == Data("{}".utf8) }; return false }(), "Authenticated bounded metrics POST is accepted")
        parser = PlanTelemetryRequestParser(token: token)
        check({ if case .request(.logs, _) = parser.append(request(path: "/v1/logs")) { return true }; return false }(), "Native logs path is accepted")
        check(rejected(request(auth: "wrong"), 401), "Wrong app bearer token is rejected")
        check(rejected(request(path: "/other"), 404), "Other paths are rejected")
        check(rejected(request(type: "application/x-protobuf"), 415), "Non-JSON exporter is rejected")
        check(rejected(request(length: "1048577", body: ""), 413), "Oversize declared body is rejected before it arrives")
        check(rejected(request(length: "-1"), 400), "Invalid content length is rejected")
        check(rejected(request(extra: "Transfer-Encoding: chunked\r\n"), 400), "Chunked requests are rejected")
        check(rejected(request(extra: "Content-Length: 2\r\n"), 400), "Duplicate content lengths are rejected")
        check(rejected(request(extra: "Origin: https://example.test\r\n"), 400), "Cross-origin requests are rejected")
        check(rejected(request(body: "{}{}"), 400), "Pipelined or extra body bytes are rejected")
        check(rejected(Data(repeating: 65, count: 8193), 431), "Unbounded headers are rejected")
    }
}
