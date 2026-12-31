import AppKit
import SwiftUI
import Darwin

@main enum PlanYieldIntegrationTests {
    static func check(_ value: @autoclosure () -> Bool, _ message: String) { precondition(value(), message) }
    static let ids = ["codex/primary", "codex/secondary"]

    static func source(used: Double, total: Double) -> UsageReport {
        let now = Date()
        let reset = floor(now.timeIntervalSince1970 / 86400) * 86400 + 7 * 86400
        var report = UsageReport(entries: [
            UsageEntry(id: ids[0], bucketId: "codex", bucketName: "Codex",
                window: RateLimitWindow(usedPercent: used, windowDurationMins: 300, resetsAt: reset)),
            UsageEntry(id: ids[1], bucketId: "codex", bucketName: "Codex",
                window: RateLimitWindow(usedPercent: used * 1.25, windowDurationMins: 10080, resetsAt: reset))
        ], plan: "Synthetic Plan", account: "reader@example.test")
        report.calibrationAccountID = "synthetic-workspace"
        report.planYieldScopes = Dictionary(uniqueKeysWithValues: ids.map { ($0, .all) })
        let counter = PlanYieldCounter(total: total, observedAt: now, generation: "synthetic-native",
                                       unit: .tokens, basis: "input_output_tokens")
        report.planYieldReading = PlanYieldReading(counters: Dictionary(uniqueKeysWithValues: ids.map { ($0, counter) }))
        return report
    }

    @MainActor static func wait(_ meter: ProviderMeter) async throws {
        for _ in 0..<5000 where meter.refreshing { try await Task.sleep(nanoseconds: 1_000_000) }
        check(!meter.refreshing, "Synthetic refresh completes")
    }

    static func parserScopes() throws {
        let model: [String: Any] = ["id": "claude-sonnet-synthetic", "display_name": "Synthetic Sonnet"]
        func parsed(_ scope: Any) throws -> UsageReport {
            let row: [String: Any] = ["group": "weekly", "kind": "weekly", "percent": 20,
                "resets_at": "2030-01-01T00:00:00Z", "scope": scope]
            return try ClaudeUsage.report(from: JSONSerialization.data(withJSONObject: ["limits": [row]]), plan: "Synthetic")
        }
        let code = try parsed(["model": model, "surface": ["id": "code"]])
        check(code.planYieldScopes[code.entries.last!.id] == .model("claude-sonnet-synthetic"), "Code and model scope intersect")
        let unsupported: [Any] = [["model": model, "surface": ["id": "chat"]], ["model": ["display_name": "Synthetic"], "surface": "code"], "malformed", ["surface": ["display_name": "Code"]]]
        for scope in unsupported {
            let report = try parsed(scope)
            guard case .unsupported = report.planYieldScopes[report.entries.last!.id] else { fatalError("Unverified scope cannot widen to all tokens") }
        }
        let identity = ClaudeCredentials.identity(from: Data(#"{"oauthAccount":{"emailAddress":"reader@example.test","accountUuid":"synthetic-user","organizationUuid":"synthetic-org"}}"#.utf8))
        check(identity?.organizationUuid == "synthetic-org", "Native organization identity survives parsing")
        let codex = try UsageSnapshot(data: Data(#"{"accountId":"synthetic-workspace","meterAccount":{"email":"reader@example.test","planType":"pro"},"rateLimitsByLimitId":{"codex":{"primary":{"usedPercent":10,"resetsAt":1900000000}},"unmapped-alias":{"primary":{"usedPercent":30,"resetsAt":1900000000}}}}"#.utf8)).report
        check(codex.calibrationAccountID == "synthetic-workspace", "Native quota backend workspace survives parsing")
        check(codex.planYieldScopes["codex/primary"] == .all, "Main account quota accepts matched native usage")
        guard case .unsupported = codex.planYieldScopes["unmapped-alias/primary"] else { fatalError("Unverified alias membership remains unavailable") }
    }

    @MainActor static func main() async throws {
        try parserScopes()
        let suite = "PlanYieldIntegrationTests." + UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        preferences.set(["codex"], forKey: "enabledProviders")
        preferences.set(false, forKey: "showActivity")
        var next = source(used: 0, total: 0)
        var shouldFail = false
        let store = MeterStore(preferences: preferences, readers: [.codex: {
            if shouldFail { throw ProviderError.requestFailed("Synthetic") }
            return next
        }])
        let meter = store.meter(.codex)
        for index in 0...3 {
            next = source(used: Double(index * 4), total: Double(index * 120))
            meter.refresh()
            try await wait(meter)
        }
        let estimates = meter.yieldEstimates
        check(estimates.count == 2 && estimates.allSatisfy { $0.state == .estimated }, "Accepted provider refreshes train both limits")
        check(abs(estimates[0].fullAllowance! - 3000) < 0.001 && abs(estimates[1].fullAllowance! - 2400) < 0.001,
              "Overlapping limits expose independent full yields")
        check(abs(estimates[0].remainingAllowance! - 2640) < 0.001, "Remaining yield follows its exact quota")
        let captured = SnapshotCapture(store, now: meter.now)
        let future = SnapshotCapture(store, now: meter.now.addingTimeInterval(601))
        check(future.meter(.codex).planYields.allSatisfy { $0.fullAllowance != nil && $0.remainingAllowance == nil },
              "Snapshot yield freshness uses the single capture clock, independently of the UI clock")
        meter.selectedID = ids[1]
        check(meter.yieldEstimates.map(\.fullAllowance) == estimates.map(\.fullAllowance), "Headline selection does not alter training")
        let restored = ProviderMeter(provider: .codex, preferences: preferences, read: { next })
        restored.report = meter.report; restored.updatedAt = meter.updatedAt; restored.now = meter.now
        check(restored.yieldEstimates.map(\.fullAllowance) == estimates.map(\.fullAllowance), "Learned evidence survives restart")
        next = source(used: 16, total: 10000)
        restored.refresh(); try await wait(restored)
        check(restored.yieldEstimates.map(\.observations) == estimates.map(\.observations),
              "Restart discards pending delivery coverage instead of training with missed native events")
        check(restored.yieldEstimates.map(\.fullAllowance) == estimates.map(\.fullAllowance),
              "First post-restart metadata cannot inflate the learned allowance")
        meter.planCalibrationEnabled = false
        check(meter.yieldEstimates.allSatisfy { $0.state == .paused && $0.fullAllowance != nil }, "Pause preserves learned estimates")
        check(captured.meter(.codex).planYields == estimates, "Snapshot captures immutable yield values")
        meter.planCalibrationEnabled = true
        shouldFail = true
        meter.refresh(); try await wait(meter)
        check(meter.yieldEstimates.allSatisfy { $0.fullAllowance != nil && $0.remainingAllowance == nil }, "Failed quota reads retain full evidence and suppress remaining")
        check(captured.meter(.codex).planYields == estimates, "Later failure cannot mutate captured estimates")
        check(PlanYieldView.amount(nil, unit: .tokens) == "—" && PlanYieldView.amount(0, unit: .tokens) == "0 tokens", "Unknown and exhausted remain distinct")

        // Configuration mutation tests are restricted to private, synthetic temporary files.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("plan-yield-profiles-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory); store.planTelemetryServer.stop() }
        let first = directory.appendingPathComponent("first.json"), second = directory.appendingPathComponent("second.json")
        try Data("{}".utf8).write(to: first); try Data("{}".utf8).write(to: second)
        store.connectPlanTelemetry(.claude, config: first)
        store.connectPlanTelemetry(.claude, config: second)
        store.disconnectPlanTelemetry(.claude, config: first)
        check(preferences.bool(forKey: "planTelemetry.connected.claude"), "Disconnecting one profile preserves the other local connection")
        check(store.meter(.claude).yieldLearningEnabled, "Other profile learning remains enabled")
        store.disconnectPlanTelemetry(.claude, config: second)
        check(!preferences.bool(forKey: "planTelemetry.connected.claude"), "Last profile disconnect clears startup listener intent")
        store.planTelemetryServer.stop()
        try await socket(preferences)

        if CommandLine.arguments.contains("--render") { try render(estimates) }
        print("Plan yield integration: accepted refresh, independent limits, persistence, pause/failure, exact native scopes, immutable snapshots and profile connections passed")
    }

    @MainActor static func socket(_ preferences: UserDefaults) async throws {
        let telemetry = PlanTelemetryStore(preferences: preferences)
        let token = String(repeating: "synthetic", count: 8)
        // Reserve a synthetic port to prove a collision does not abort the fixture.
        let occupied = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        check(occupied >= 0, "Synthetic collision socket created")
        defer { close(occupied) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = in_addr_t(INADDR_LOOPBACK).bigEndian
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(occupied, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        check(bound == 0 && listen(occupied, 1) == 0, "Synthetic collision socket listens")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(occupied, $0, &length) }
        }
        check(named == 0, "Synthetic collision port identified")
        let (server, port) = try await listener(telemetry: telemetry, token: token,
                                                firstPort: UInt16(bigEndian: address.sin_port))
        defer { server.stop() }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil; configuration.urlCache = nil
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/metrics")!)
        request.httpMethod = "POST"; request.timeoutInterval = 3
        request.httpBody = Data(#"{"resourceMetrics":[]}"#.utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        let (_, response) = try await session.data(for: request)
        check((response as? HTTPURLResponse)?.statusCode == 200, "Authorized native JSON reaches bounded receiver")
        request.setValue("Bearer " + String(repeating: "wrong", count: 8), forHTTPHeaderField: "Authorization")
        let (_, rejected) = try await session.data(for: request)
        check((rejected as? HTTPURLResponse)?.statusCode == 401, "Loopback receiver rejects invalid authorization")
    }

    @MainActor static func listener(telemetry: PlanTelemetryStore, token: String, firstPort: UInt16) async throws -> (PlanTelemetryServer, UInt16) {
        for attempt in 0..<5 {
            let port = attempt == 0 ? firstPort : UInt16.random(in: 41000...60000)
            let server = PlanTelemetryServer(store: telemetry, token: token, port: port)
            server.start()
            for _ in 0..<100 where server.status == "Stopped" {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            if server.status.hasPrefix("Listening") { return (server, port) }
            let status = server.status
            server.stop()
            // Retry explicit listener failures (including occupied ports); a readiness timeout stays a failure.
            check(status == "Local telemetry listener unavailable",
                  "Synthetic loopback listener timed out on attempt \(attempt + 1), port \(port): \(status)")
            if attempt == 4 {
                preconditionFailure("Synthetic loopback listener failed on attempt \(attempt + 1), port \(port): \(status)")
            }
        }
        preconditionFailure("Synthetic loopback listener attempts exhausted")
    }

    @MainActor static func render(_ estimates: [LimitYieldEstimate]) throws {
        _ = NSApplication.shared
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let root = PlanYieldView(estimates: estimates, label: { $0 == ids[0] ? "5 hours" : "Week" })
                .padding(12).frame(width: 280).background(Color(nsColor: .windowBackgroundColor))
            let view = NSHostingView(rootView: root)
            view.appearance = NSAppearance(named: appearance)
            view.frame = NSRect(x: 0, y: 0, width: 280, height: view.fittingSize.height)
            view.layoutSubtreeIfNeeded()
            let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: ".build/plan-yield-\(appearance.rawValue).png"))
        }
    }
}
