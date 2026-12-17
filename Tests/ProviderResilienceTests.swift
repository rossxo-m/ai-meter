import Foundation
import Darwin

/// Synthetic provider failures only: no credentials, network requests or model turns.
@main enum ProviderResilienceTests {
    @MainActor static func main() async throws {
        if try runHelper() { return }
        try await peerHealth()
        try await cursorResponseValidation()
        try await cursorPersistence()
        try await savedQuotaDisplay()
        try claudeCandidates()
        try await processTimeout()
        print("Provider resilience tests passed.")
    }

    static func runHelper() throws -> Bool {
        if CommandLine.arguments.contains("--ignore-term") {
            signal(SIGTERM, SIG_IGN)
            if let index = CommandLine.arguments.firstIndex(of: "--pid-file") {
                try Data(String(getpid()).utf8).write(to: URL(fileURLWithPath: CommandLine.arguments[index + 1]))
            }
            Thread.sleep(forTimeInterval: 1.5)
            return true
        }
        if CommandLine.arguments.contains("--hold-pipe") {
            Thread.sleep(forTimeInterval: 1.5)
            return true
        }
        if CommandLine.arguments.contains("--inherited-pipe") {
            let child = Process()
            child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            child.arguments = ["--hold-pipe"]
            child.standardOutput = FileHandle.standardOutput
            try child.run()
            return true
        }
        if CommandLine.arguments.contains("--large-output") {
            try FileHandle.standardOutput.write(contentsOf: Data(repeating: 65, count: 262_144))
            return true
        }
        return false
    }

    static func processTimeout() async throws {
        let helper = URL(fileURLWithPath: CommandLine.arguments[0])
        let pidFile = FileManager.default.temporaryDirectory.appendingPathComponent("helper-pid-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: pidFile) }
        let started = Date()
        do {
            _ = try await ProcessRunner.run(helper, ["--ignore-term", "--pid-file", pidFile.path], timeout: 0.1)
            preconditionFailure("A noncooperative helper must report timeout rather than eventual success")
        } catch {
            precondition(error.localizedDescription.localizedCaseInsensitiveContains("timed out"), "Timeout has an explicit error")
        }
        precondition(Date().timeIntervalSince(started) < 1, "Noncooperative helper cannot retain the continuation")
        let pid = try Int32(String(contentsOf: pidFile))!
        for _ in 0..<50 where kill(pid, 0) == 0 { try await Task.sleep(nanoseconds: 10_000_000) }
        precondition(kill(pid, 0) == -1 && errno == ESRCH, "Timeout escalation kills and reaps the synthetic helper")
        let normal = try await ProcessRunner.run(URL(fileURLWithPath: "/bin/bash"), ["-c", "printf synthetic; exit 7"], timeout: 2)
        precondition(normal.status == 7 && String(decoding: normal.output, as: UTF8.self) == "synthetic",
                     "Normal output and nonzero status remain available")
        let fullPipe = try await ProcessRunner.run(helper, ["--large-output"], timeout: 2)
        precondition(fullPipe.output.count == 262_144, "Output larger than the pipe buffer drains completely")
        let inherited = Date()
        do {
            _ = try await ProcessRunner.run(helper, ["--inherited-pipe"], timeout: 0.1)
            preconditionFailure("An inherited stdout pipe must not extend the deadline")
        } catch ProcessRunner.Failure.timedOut {}
        precondition(Date().timeIntervalSince(inherited) < 1, "A descendant cannot retain the pipe reader")
        do {
            _ = try await ProcessRunner.run(helper, ["--large-output"], timeout: 2, maximumOutputBytes: 1_024)
            preconditionFailure("Helper output must stay bounded")
        } catch ProcessRunner.Failure.outputTooLarge {}
        let cancelledAt = Date()
        let pending = Task { try await ProcessRunner.run(helper, ["--ignore-term"], timeout: 5) }
        try await Task.sleep(nanoseconds: 50_000_000)
        pending.cancel()
        do {
            _ = try await pending.value
            preconditionFailure("Cancelled helpers must release the caller")
        } catch is CancellationError {}
        precondition(Date().timeIntervalSince(cancelledAt) < 1, "Cancellation is bounded despite ignored TERM")
        let early = Task { try await ProcessRunner.run(helper, ["--ignore-term"], timeout: 5) }
        early.cancel()
        do {
            _ = try await early.value
            preconditionFailure("Cancellation before launch must still resume the continuation")
        } catch is CancellationError {}
        do {
            _ = try await ProcessRunner.run(URL(fileURLWithPath: "/no-such-synthetic-helper"), [], timeout: 1)
            preconditionFailure("Launch failure must report an error")
        } catch {}
        try await processMeterRelease(helper)
    }

    @MainActor static func processMeterRelease(_ helper: URL) async throws {
        let suite = "process-meter-\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let meter = ProviderMeter(provider: .claude, preferences: preferences, read: {
            _ = try await ProcessRunner.run(helper, ["--ignore-term"], timeout: 0.1)
            return UsageReport(entries: [])
        })
        meter.refresh()
        for _ in 0..<100 where meter.refreshing { try await Task.sleep(nanoseconds: 10_000_000) }
        precondition(!meter.refreshing && meter.error != nil && meter.stale,
                     "Timed-out helper releases the provider's refresh state and reports failure")
    }

    static func claudeCandidates() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent("claude-candidates-\(UUID().uuidString)")
        defer { try? manager.removeItem(at: root) }
        let primary = root.appendingPathComponent(".claude")
        let fresh = root.appendingPathComponent(".claude-fresh")
        let identity = Data(#"{"oauthAccount":{"emailAddress":"synthetic@example.test","organizationName":"Personal","accountUuid":"synthetic"}}"#.utf8)
        for folder in [primary, fresh] {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            try identity.write(to: folder.appendingPathComponent(".claude.json"))
        }
        try Data(#"{"claudeAiOauth":{"accessToken":"synthetic-not-a-real-token"}}"#.utf8)
            .write(to: fresh.appendingPathComponent(".credentials.json"))
        let found = ClaudeLogin.candidates(defaultLogin: ClaudeLogin(directory: primary, configDir: primary.path),
                                          folders: [fresh, primary], homeDefault: root.appendingPathComponent("unused"))
        precondition(found.count == 2 && found[1].directory == fresh,
                     "Metadata-only default must not discard the only credential-bearing folder")
        let success = UsageReport(entries: [], account: "synthetic@example.test")
        let chosen = ClaudeClient.preferredReadings(found, results: [.failure(ClaudeClientError.notSignedIn()), .success(success)])
        precondition(chosen.logins == [found[1]], "Successful custom credentials win and appear once")
        let expired = ClaudeClient.preferredReadings(found, results: [.failure(ClaudeClientError.loginExpired("synthetic")), .success(success)])
        precondition(expired.logins == [found[1]], "Expired default cannot hide a successful same-account folder")
        let limited = ClaudeClient.preferredReadings(found, results: [.failure(ClaudeClientError.notSignedIn()), .failure(ClaudeClientError.rateLimited)])
        precondition(limited.logins == [found[1]], "A provider request failure still proves credentials existed in the custom folder")
        let duplicates = ClaudeClient.preferredReadings(found, results: [.success(success), .success(success)])
        precondition(duplicates.logins == [found[0]], "Successful duplicate folders retain stable default precedence")
        var otherWorkspace = found[1]
        otherWorkspace.identity?.workspace = "Other workspace"
        let distinct = ClaudeClient.preferredReadings([found[0], otherWorkspace], results: [.success(success), .success(success)])
        precondition(distinct.logins.count == 2, "Distinct account workspaces remain separate")
        var otherUUID = found[1]
        otherUUID.identity?.accountUuid = "another-desktop-account"
        precondition(ClaudeClient.preferredReadings([found[0], otherUUID], results: [.success(success), .success(success)]).logins.count == 2,
                     "Distinct Desktop UUIDs with identical display metadata stay separate")
        let prior = ClaudeLogin(directory: root.appendingPathComponent("prior"), configDir: "prior",
                                identity: ClaudeIdentity(email: "prior@example.test", accountUuid: "prior"))
        let selected = ClaudeClient.preferredReadings([prior] + found,
            results: [.success(success), .failure(ClaudeClientError.loginExpired("synthetic")), .success(success)])
        precondition(ClaudeLogin.headline(selected.logins, desktop: nil, pinned: found[0].key,
                                         pinnedIdentity: found[0].identity).index == 1,
                     "A working duplicate of a pinned account cannot silently select an unrelated default")
    }

    @MainActor static func cursorResponseValidation() async throws {
        let malformed = ["{}", #"{"error":"synthetic failure"}"#,
            #"{"usageEventsDisplay":{},"totalUsageEventsCount":0}"#,
            #"{"usageEventsDisplay":[1],"totalUsageEventsCount":1}"#,
            #"{"usageEventsDisplay":[],"totalUsageEventsCount":-1}"#,
            #"{"usageEventsDisplay":[],"totalUsageEventsCount":0.5}"#,
            #"{"usageEventsDisplay":[],"totalUsageEventsCount":true}"#,
            #"{"usageEventsDisplay":[]}"#,
            #"{"usageEventsDisplay":[],"totalUsageEventsCount":"9223372036854775808"}"#,
            #"{"usageEventsDisplay":[{"timestamp":"bad"}],"totalUsageEventsCount":1}"#,
            #"{"usageEventsDisplay":[{"timestamp":1790445600000}],"totalUsageEventsCount":0}"#,
            #"{"usageEventsDisplay":[{"timestamp":1790445600000,"tokenUsage":{"inputTokens":"NaN"}}],"totalUsageEventsCount":1}"#]
        let suite = "cursor-resilience-\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            preferences.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let now = Date()
        var body = "{\"usageEventsDisplay\":[{\"timestamp\":\(now.timeIntervalSince1970),\"tokenUsage\":{\"inputTokens\":99}}],\"totalUsageEventsCount\":1}"
        let accounts = AccountCache(preferences: preferences)
        let store = ActivityStore(accounts: accounts, preferences: preferences, cacheDirectory: directory, readCursor: { _ in
            let response = try CursorUsage.events(from: Data(body.utf8))
            var ledger = ActivityLedger()
            for event in response.events { ledger.add(event.date, model: event.model, event.counts, now: now) }
            return ledger
        })
        func refresh() async throws {
            await store.waitForCursorHistoryForTests()
            store.refresh(enabled: [.cursor], force: true)
            for _ in 0..<100 where store.loading.contains(.cursor) { try await Task.sleep(nanoseconds: 10_000_000) }
            precondition(!store.loading.contains(.cursor), "Cursor refresh releases single-flight state")
            await store.waitForCursorCacheForTests()
        }
        try await refresh()
        precondition(store.cursor.total(since: "") == 99, "Synthetic baseline is cached")
        let readAt = store.lastSuccessfulRead[.cursor]
        let cacheURL = directory.appendingPathComponent("activity-cursor.day-v1.plist")
        let saved = try Data(contentsOf: cacheURL)
        for invalid in malformed {
            body = invalid
            try await refresh()
            precondition(store.cursor.total(since: "") == 99, "Malformed Cursor success must retain cached history")
            precondition(store.errors[.cursor] != nil && store.lastSuccessfulRead[.cursor] == readAt,
                         "Malformed Cursor success reports an error without advancing coverage")
            let retained = try Data(contentsOf: cacheURL)
            precondition(retained == saved, "Malformed Cursor success never rewrites retained cache")
        }
        for count in ["0", "\"0\""] {
            let empty = try CursorUsage.events(from: Data("{\"usageEventsDisplay\":[],\"totalUsageEventsCount\":\(count)}".utf8))
            precondition(empty.events.isEmpty && empty.total == 0, "Explicit empty response remains supported")
        }
    }

    @MainActor static func cursorPersistence() async throws {
        let suite = "cursor-persistence-\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            preferences.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let now = Date()
        var tokens: Int64 = 10
        var readFails = false
        let store = ActivityStore(accounts: AccountCache(preferences: preferences), preferences: preferences,
                                  cacheDirectory: directory, readCursor: { _ in
            if readFails { throw ProviderError.invalidResponse("Synthetic Cursor read") }
            var result = ActivityLedger()
            result.add(now, model: "Synthetic model", TokenCounts(input: tokens), now: now)
            return result
        })
        var old = ActivityLedger()
        old.add(daysAgo(100, from: now), model: "Synthetic model", TokenCounts(input: 9), now: now)
        store.load(local: [:], cursor: old, at: now)
        func refresh() async throws {
            await store.waitForCursorHistoryForTests()
            store.refresh(enabled: [.cursor], force: true)
            for _ in 0..<100 where store.loading.contains(.cursor) { try await Task.sleep(nanoseconds: 10_000_000) }
            precondition(!store.loading.contains(.cursor), "Cursor read remains single-flight")
            await store.waitForCursorCacheForTests()
        }
        try await refresh()
        precondition(store.cursorPersistenceWarning == nil && store.cursor.total(since: "") == 19,
                     "Successful cache save retains old history without a warning")
        try FileManager.default.removeItem(at: directory)
        try Data("Synthetic unwritable directory".utf8).write(to: directory)
        tokens = 31
        try await refresh()
        precondition(store.cursorPersistenceWarning != nil, "A failed cache write is visible")
        precondition(store.errors[.cursor] == nil && store.hasRead(.cursor) && store.lastSuccessfulRead[.cursor] != nil,
                     "Persistence failure does not turn the successful read into a provider error")
        precondition(store.cursor.total(since: "") == 40 && store.sourceCoverage(.cursor).status == "complete",
                     "Read values, older history and source coverage survive the failed save")
        let warning = store.cursorPersistenceWarning
        let readAt = store.lastSuccessfulRead[.cursor]
        readFails = true
        try await refresh()
        precondition(store.cursorPersistenceWarning == warning && store.errors[.cursor] != nil,
                     "A failed provider retry cannot clear the unsaved-history warning")
        precondition(store.lastSuccessfulRead[.cursor] == readAt && store.cursor.total(since: "") == 40,
                     "A failed provider retry retains history and read freshness")
        readFails = false
        tokens = 0
        try await refresh()
        precondition(store.cursorPersistenceWarning != nil && store.hasRead(.cursor) && store.cursor.total(since: "") == 9,
                     "Explicit zero activity is still a successful read when persistence fails")
        try FileManager.default.removeItem(at: directory)
        tokens = 55
        try await refresh()
        precondition(store.cursorPersistenceWarning == nil && store.errors[.cursor] == nil,
                     "A later successful write clears the warning")
        let restored = ActivityStore(accounts: AccountCache(preferences: preferences), preferences: preferences,
                                     cacheDirectory: directory)
        await restored.waitForCursorHistoryForTests()
        precondition(restored.cursorUnownedActivity == store.cursor && restored.cursorUnownedActivity.total(since: "") == 64
                     && restored.cursor.isEmpty && !restored.hasRead(.cursor),
                     "Unowned cache survives restart as separate evidence without claiming the current account")
    }

    @MainActor static func savedQuotaDisplay() async throws {
        let suite = "saved-quota-display-\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let now = Date(), readAt = now.addingTimeInterval(-120)
        let reset = now.addingTimeInterval(-60).timeIntervalSince1970
        let owner = ProviderAccountIdentity(cursorSubject: "synthetic|original")!
        let other = ProviderAccountIdentity(cursorSubject: "synthetic|new-account")!
        let cursorEntry = UsageEntry(id: "cursor/plan", bucketId: "cursor", bucketName: "Cursor",
            window: .init(usedPercent: 65, windowDurationMins: 60, resetsAt: reset, periodName: "Included"))
        let cursorReport = UsageReport(entries: [cursorEntry], accountIdentity: owner)
        CursorAccountCache(preferences: preferences).record(cursorReport, at: readAt)
        let model = "Gemini Flash"
        let modelEntry = UsageEntry(id: AntigravityUsage.modelID(model), bucketId: "antigravity", bucketName: "Antigravity",
            window: .init(usedPercent: 40, windowDurationMins: nil, resetsAt: reset, periodName: model))
        let antigravity = AntigravityAccountCache(preferences: preferences)
        antigravity.record(UsageReport(entries: [modelEntry], account: "previous@example.test"),
                           at: readAt.addingTimeInterval(-10))
        antigravity.record(UsageReport(entries: [modelEntry]), at: readAt)

        var cursorError: Error? = CursorClientError.notSignedIn
        var antigravityAvailable = false
        let store = MeterStore(preferences: preferences, readers: [
            .cursor: {
                if let cursorError { throw cursorError }
                let fresh = UsageEntry(id: cursorEntry.id, bucketId: cursorEntry.bucketId, bucketName: cursorEntry.bucketName,
                    window: .init(usedPercent: 12, windowDurationMins: 60, resetsAt: now.addingTimeInterval(3_600).timeIntervalSince1970))
                return UsageReport(entries: [fresh], accountIdentity: other)
            },
            .antigravity: {
                if !antigravityAvailable { throw AntigravityClientError.notRunning }
                return UsageReport(entries: [modelEntry], account: "current@example.test")
            }
        ])
        func refresh(_ meter: ProviderMeter) async throws {
            meter.refresh()
            for _ in 0..<500 where meter.refreshing { try await Task.sleep(nanoseconds: 1_000_000) }
            precondition(!meter.refreshing)
        }
        func checkSaved(_ meter: ProviderMeter, percent: Double) {
            let state = StripState(meter)
            precondition(meter.report == nil && meter.updatedAt == nil && meter.showingSavedQuota)
            precondition(state.readAt == readAt && state.left == percent && state.lastKnown && state.resetPassed)
            precondition(state.assumedReset == nil && !state.current && meter.seat(now: now) == nil)
        }
        let cursor = store.meter(.cursor), gravity = store.meter(.antigravity)
        checkSaved(cursor, percent: 35)
        checkSaved(gravity, percent: 60)
        precondition(gravity.displayReport?.account == nil && gravity.headlineEntry?.id == modelEntry.id
            && gravity.headlineEntry?.window.label == model)
        try await refresh(cursor)
        try await refresh(gravity)
        checkSaved(cursor, percent: 35)
        checkSaved(gravity, percent: 60)
        precondition(store.burn.samples.isEmpty, "Fallback does not become a quota sample")
        cursorError = CursorReadFailure(identity: other, cause: CursorClientError.loginExpired)
        try await refresh(cursor)
        precondition(cursor.displayReport == nil, "A failed read with a known new owner does not borrow the old owner's quota")
        cursorError = nil
        antigravityAvailable = true
        try await refresh(cursor)
        try await refresh(gravity)
        precondition(!cursor.showingSavedQuota && StripState(cursor).left == 88 && cursor.report?.accountIdentity == other)
        precondition(!gravity.showingSavedQuota && gravity.report?.account == "current@example.test")
        cursorError = CursorClientError.notSignedIn
        try await refresh(cursor)
        precondition(cursor.showingSavedQuota && StripState(cursor).left == 88 && cursor.displayReport?.accountIdentity == other)
    }

    @MainActor static func peerHealth() async throws {
        let suite = "provider-resilience-\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let observed = Date().addingTimeInterval(-60)
        var report = UsageReport(entries: [], observedAt: observed, sourceDevice: "Synthetic peer")
        report.sourceUnavailable = true
        let meter = ProviderMeter(provider: .claude, preferences: preferences, read: { report })
        var sampled = false
        meter.onSample = { _, _ in sampled = true }
        meter.refresh()
        for _ in 0..<100 where meter.refreshing { try await Task.sleep(nanoseconds: 10_000_000) }
        precondition(!meter.refreshing, "Peer refresh completes")
        precondition(meter.report != nil && meter.updatedAt == observed, "Peer windows retain their observation time")
        precondition(meter.error != nil && meter.stale && meter.uncertain, "Origin failure remains stale after a successful relay fetch")
        precondition(!sampled, "Relayed windows never train local burn history")
    }
}
