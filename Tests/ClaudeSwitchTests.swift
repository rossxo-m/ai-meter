import Foundation

/// Account-selection regressions use synthetic metadata and injected readers only.
@main enum ClaudeSwitchTests {
    @MainActor final class Fixture {
        let preferences: UserDefaults
        let suite = "claude-switch-" + UUID().uuidString
        var desktop: String? = "a"
        var revision = 0
        var credentialRevisions: [String: Date] = [:]
        var keychainRevisions: [String: Date] = [:]
        var failures: Set<String> = []
        var reads = 0
        var beforeRead: (() async -> Void)?
        var beforeKeychainRevision: ((ClaudeLogin) async -> Void)?
        let logins = ["a", "b"].map { id in
            ClaudeLogin(directory: URL(fileURLWithPath: "/synthetic/.claude-" + id), configDir: "/synthetic/.claude-" + id,
                        identity: ClaudeIdentity(email: id + "@example.test", accountUuid: id))
        }
        lazy var tracker = ClaudeLogins(preferences: preferences, selection: { self.context() },
                                       discover: { self.logins }, readAll: { logins in
            self.reads += 1
            if let hook = self.beforeRead { await hook() }
            return logins.map { login in
                let id = login.identity!.accountUuid!
                if self.failures.contains(id) { return .failure(ClaudeClientError.loginExpired("synthetic", folder: login.name)) }
                return .success(Self.report(id))
            }
        }, keychainRevision: { login in
            await self.beforeKeychainRevision?(login)
            return self.keychainRevisions[login.key].map { ClaudeKeychainRevision(created: nil, modified: $0) }
        })
        init() {
            preferences = UserDefaults(suiteName: suite)!
            preferences.set(["claude"], forKey: "enabledProviders")
            preferences.set(false, forKey: "showActivity")
            preferences.set(true, forKey: "autoRenewSignIns") // A retained setting must never launch a sign-in.
        }
        func context() -> ClaudeSelection {
            ClaudeSelection(desktop: desktop, pinned: preferences.string(forKey: "claudePrimaryConfigDir"), profiles: logins.map {
                ClaudeSelection.Profile(key: $0.key,
                    revision: ClaudeIdentityRevision(identity: $0.identity, modified: Date(timeIntervalSince1970: Double(revision)), size: 1, file: 1),
                    hasCredentialsFile: true, credentialsModified: credentialRevisions[$0.key])
            })
        }
        static func report(_ id: String) -> UsageReport {
            UsageReport(entries: [UsageEntry(id: "claude/weekly", bucketId: "claude", bucketName: "Claude",
                window: RateLimitWindow(usedPercent: id == "a" ? 20 : 80, windowDurationMins: 10080,
                                        resetsAt: 2_000_000_000))],
                plan: "Pro", account: id + "@example.test", accountUuid: id)
        }
        func store(renewal: SignInRenewal? = nil) -> MeterStore {
            let accounts = AccountCache(preferences: preferences)
            return MeterStore(preferences: preferences,
                activity: ActivityStore(accounts: accounts, preferences: preferences, cacheDirectory: nil),
                renewal: renewal, burn: BurnHistory(url: nil), officialUpdates: OfficialUpdates(cacheURL: nil),
                sync: SyncClient(ownID: "synthetic-claude-switch", cacheDirectory: nil),
                overrides: UserOverrides(), claudeLogins: tracker)
        }
        func clean() { preferences.removePersistentDomain(forName: suite) }
    }

    @MainActor static func settle(_ meter: ProviderMeter) async throws {
        for _ in 0..<300 where meter.refreshing { try await Task.sleep(nanoseconds: 5_000_000) }
        precondition(!meter.refreshing, "Synthetic read must finish")
    }

    @MainActor static func main() async throws {
        try await switchFailureAndRecovery()
        try await inFlightAndCancellation()
        try await sameOwnerWritesDoNotChurn()
        try await credentialChangeRetry()
        try await keychainWriteDuringFailedRead()
        try await credentialRetryYieldsToRegularRefresh()
        try await explicitSignInDoesNotReadUsage()
        try await receiptPublication()
        try await peerAndUnlinked()
        try await lateRenewalFailure()
        try await staleRenewalAction()
        try await queuedRenewalAction()
        try identityRevisions()
        print("Claude Desktop switching tests passed.")
    }

    @MainActor static func switchFailureAndRecovery() async throws {
        let f = Fixture(); defer { f.clean() }
        let store = f.store(), meter = store.meter(.claude)
        meter.refresh(); try await settle(meter)
        precondition(meter.report?.accountUuid == "a" && store.claudeAccounts.accounts.count == 2)
        let savedA = store.claudeAccounts.accounts.first { $0.accountUuid == "a" }!
        store.refreshClaudeSelectionIfChanged()
        precondition(f.reads == 1 && !meter.refreshing, "Unchanged metadata never forces quota reads")
        f.desktop = "b"; f.failures = ["b"]
        store.refreshClaudeSelectionIfChanged()
        precondition(meter.report == nil && meter.updatedAt == nil && meter.refreshing,
                     "Switch clears A's live windows before the new request starts")
        try await settle(meter)
        precondition(meter.report == nil && meter.fix == .renewClaude && f.tracker.headline?.identity?.accountUuid == "b",
                     "Expired B stays selected, with unknown quota and B's renewal action")
        precondition(store.claudeAccounts.accounts.contains { $0.accountUuid == "a" && $0.entries == savedA.entries },
                     "A's accepted history remains available and is not relabeled")
        f.failures = []; meter.refresh(); try await settle(meter)
        precondition(meter.report?.accountUuid == "b" && meter.readEntry?.window.usedPercent == 80)
        f.desktop = "c"; store.refreshClaudeSelectionIfChanged(); try await settle(meter)
        precondition(meter.report == nil && f.tracker.desktopSetup?.accountUuid == "c" && f.tracker.headline == nil,
                     "Unlinked C shows setup and unknown quota instead of A or B")
        precondition(store.claudeAccounts.accounts.contains { $0.accountUuid == "a" }
                     && store.claudeAccounts.accounts.contains { $0.accountUuid == "b" })
        f.desktop = nil; f.preferences.set("/synthetic/.claude-b", forKey: "claudePrimaryConfigDir")
        store.refreshClaudeSelectionIfChanged(); try await settle(meter)
        precondition(meter.report?.accountUuid == "b" && f.tracker.basis == "Pinned in settings",
                     "Without Desktop identity the explicit pin still works")
    }

    @MainActor static func inFlightAndCancellation() async throws {
        let f = Fixture(); defer { f.clean() }
        var continuation: CheckedContinuation<Void, Never>?
        var first = true
        f.beforeRead = {
            if first { first = false; await withCheckedContinuation { continuation = $0 } }
        }
        let store = f.store(), meter = store.meter(.claude)
        meter.refresh()
        for _ in 0..<100 where continuation == nil { try await Task.sleep(nanoseconds: 5_000_000) }
        precondition(continuation != nil)
        f.desktop = "b"; store.refreshClaudeSelectionIfChanged(); try await settle(meter)
        precondition(meter.report?.accountUuid == "b")
        let acceptedCount = store.burn.samples.count
        continuation?.resume()
        try await Task.sleep(nanoseconds: 50_000_000)
        precondition(meter.report?.accountUuid == "b" && f.tracker.headline?.identity?.accountUuid == "b"
                     && store.burn.samples.count == acceptedCount,
                     "Cancelled A cannot restore its headline, login metadata or burn sample after B publishes")

        let g = Fixture(); defer { g.clean() }
        g.beforeRead = { g.desktop = "b" }
        do {
            _ = try await g.tracker.readForPublication()
            preconditionFailure("A selection changed during HTTP must be rejected")
        } catch ClaudeClientError.accountChanged {}
        precondition(g.tracker.statuses.isEmpty, "Rejected candidates cannot become saved account readings")
    }

    @MainActor static func sameOwnerWritesDoNotChurn() async throws {
        let f = Fixture(); defer { f.clean() }
        let store = f.store(), meter = store.meter(.claude)
        meter.refresh(); try await settle(meter)
        let accepted = meter.updatedAt
        for index in 1...4 {
            f.revision = index
            f.credentialRevisions[f.logins[0].key] = Date(timeIntervalSince1970: Double(index))
            store.refreshClaudeSelectionIfChanged()
            await store.refreshClaudeCredentialsIfChanged()
            precondition(f.reads == 1 && meter.report?.accountUuid == "a" && meter.updatedAt == accepted,
                         "Routine Claude Code writes cannot clear the headline or force a quota read")
        }
        f.beforeRead = { f.revision += 1 }
        meter.refresh(); try await settle(meter)
        store.refreshClaudeSelectionIfChanged()
        precondition(f.reads == 2 && meter.updatedAt == accepted && meter.error == nil,
                     "An obsolete same-owner receipt is discarded without invalidating accepted quota")
    }

    @MainActor static func credentialChangeRetry() async throws {
        for keychain in [false, true] {
            let f = Fixture(); defer { f.clean() }
            let key = f.logins[0].key
            f.failures = ["a"]
            let store = f.store(), meter = store.meter(.claude)
            meter.refresh(); try await settle(meter)
            precondition(meter.fix == .renewClaude && !store.renewal.renewing)
            f.revision += 1
            store.refreshClaudeSelectionIfChanged()
            await store.refreshClaudeCredentialsIfChanged()
            precondition(f.reads == 1, "An ordinary config write does not retry an expired sign-in")
            func writeCredential(_ value: Double) {
                let date = Date(timeIntervalSince1970: value)
                if keychain { f.keychainRevisions[key] = date } else { f.credentialRevisions[key] = date }
            }
            writeCredential(1)
            await store.refreshClaudeCredentialsIfChanged(); try await settle(meter)
            precondition(f.reads == 2, "New credential evidence gets one early usage check")
            writeCredential(2)
            await store.refreshClaudeCredentialsIfChanged()
            precondition(f.reads == 2 && meter.fix == .renewClaude,
                         "Repeated writes cannot drive a refresh loop when credentials still fail")
        }
    }

    @MainActor static func keychainWriteDuringFailedRead() async throws {
        let f = Fixture(); defer { f.clean() }
        let key = f.logins[0].key
        f.failures = ["a"]
        var reading: CheckedContinuation<Void, Never>?
        f.beforeRead = { await withCheckedContinuation { reading = $0 } }
        let store = f.store(), meter = store.meter(.claude)
        meter.refresh()
        for _ in 0..<100 where reading == nil { try await Task.sleep(nanoseconds: 5_000_000) }
        precondition(reading != nil)
        f.keychainRevisions[key] = Date(timeIntervalSince1970: 1)
        f.beforeRead = nil
        reading?.resume()
        try await settle(meter)
        precondition(f.reads == 1 && meter.fix == .renewClaude)

        f.failures = []
        await store.refreshClaudeCredentialsIfChanged()
        try await settle(meter)
        precondition(f.reads == 2 && meter.fix == nil,
                     "A Keychain write during the failed read remains visible to the retry observer")
    }

    @MainActor static func credentialRetryYieldsToRegularRefresh() async throws {
        let f = Fixture(); defer { f.clean() }
        let key = f.logins[0].key
        f.failures = ["a"]
        let store = f.store(), meter = store.meter(.claude)
        meter.refresh()
        try await settle(meter)
        var checking: CheckedContinuation<Void, Never>?
        f.beforeKeychainRevision = { login in
            if login.key == key { await withCheckedContinuation { checking = $0 } }
        }
        f.keychainRevisions[key] = Date(timeIntervalSince1970: 1)
        let observer = Task { await store.refreshClaudeCredentialsIfChanged() }
        for _ in 0..<100 where checking == nil { try await Task.sleep(nanoseconds: 5_000_000) }
        precondition(checking != nil)
        f.beforeKeychainRevision = nil

        var reading: CheckedContinuation<Void, Never>?
        f.beforeRead = { await withCheckedContinuation { reading = $0 } }
        meter.refresh()
        for _ in 0..<100 where reading == nil { try await Task.sleep(nanoseconds: 5_000_000) }
        precondition(reading != nil)
        checking?.resume()
        await observer.value
        precondition(f.reads == 2, "A regular refresh already in progress takes priority")
        f.beforeRead = nil
        reading?.resume()
        try await settle(meter)

        f.keychainRevisions[key] = Date(timeIntervalSince1970: 2)
        await store.refreshClaudeCredentialsIfChanged()
        try await settle(meter)
        precondition(f.reads == 3, "Yielding to a regular read does not spend the early retry")
    }

    @MainActor static func explicitSignInDoesNotReadUsage() async throws {
        let f = Fixture(); defer { f.clean() }
        f.failures = ["a"]
        var runs = 0, pending = true
        let renewal = SignInRenewal(run: { login in
            precondition(login == f.logins[0])
            runs += 1
            return ClaudeSignInHandoff(isPending: { pending })
        })
        let store = f.store(renewal: renewal), meter = store.meter(.claude)
        meter.refresh(); try await settle(meter)
        precondition(f.reads == 1 && runs == 0 && meter.fix == .renewClaude,
                     "A legacy auto-renew preference must not open sign-in")
        store.perform(.renewClaude, for: meter)
        for _ in 0..<100 where runs == 0 { try await Task.sleep(nanoseconds: 5_000_000) }
        store.renewClaudeLogin(f.logins[0])
        try await Task.sleep(nanoseconds: 30_000_000)
        precondition(f.reads == 1 && runs == 1 && renewal.renewing && meter.fix == .renewClaude,
                     "Opening login neither polls quota nor proves sign-in")
        f.failures = []
        f.credentialRevisions[f.logins[0].key] = Date(timeIntervalSince1970: 1)
        await store.refreshClaudeCredentialsIfChanged()
        precondition(f.reads == 1, "Do not check usage while the interactive sign-in is open")
        pending = false
        renewal.observeHandoff()
        await store.refreshClaudeCredentialsIfChanged(); try await settle(meter)
        precondition(f.reads == 2 && meter.fix == nil && meter.report?.accountUuid == "a",
                     "A changed credential after sign-in allows one normal authenticated usage check")
    }

    @MainActor static func receiptPublication() async throws {
        let f = Fixture(); defer { f.clean() }
        let receipt = try await f.tracker.readForPublication()
        precondition(f.tracker.statuses.isEmpty, "Read results stay pending until synchronous publication")
        f.desktop = "b"; f.desktop = "a"; f.revision += 2
        do { try receipt.validatePublication(); preconditionFailure("A→B→A metadata revision cannot publish an old receipt") }
        catch ClaudeClientError.profileChangedDuringRead {}
        precondition(f.tracker.statuses.isEmpty)
        let good = try await f.tracker.readForPublication()
        try good.validatePublication()
        precondition(f.tracker.headline?.identity?.accountUuid == "a")
    }

    @MainActor static func peerAndUnlinked() async throws {
        let f = Fixture(); defer { f.clean() }; f.desktop = "c"
        var peer = Fixture.report("c"); peer.sourceDevice = "Synthetic PC"
        peer.observedAt = Date(timeIntervalSince1970: 1_791_000_000)
        let receipt = try await f.tracker.readForPublication(peerReading: { $0 == "c" ? peer : nil })
        try receipt.validatePublication()
        precondition(receipt.report.accountUuid == "c" && receipt.report.observedAt == peer.observedAt
                     && receipt.report.sourceDevice == "Synthetic PC" && f.tracker.headline == nil)
        precondition(f.tracker.basis?.contains("read on Synthetic PC") == true && f.tracker.desktopSetup != nil)
        let g = Fixture(); defer { g.clean() }; g.desktop = "c"
        do {
            _ = try await g.tracker.readForPublication(peerReading: { _ in nil })
            preconditionFailure("No matching peer means unknown, never an unrelated default")
        } catch let error as ClaudeReadFailure {
            precondition(error.invalidates(Fixture.report("a")) && g.tracker.desktopSetup?.accountUuid == "c")
        }
    }

    struct SyntheticRenewalError: LocalizedError {
        var errorDescription: String? { "Synthetic renewal failure for the previous account" }
    }

    @MainActor static func staleRenewalAction() async throws {
        for rowAction in [false, true] {
            let f = Fixture(); defer { f.clean() }
            var runs = 0
            let renewal = SignInRenewal(run: { _ in runs += 1; return ClaudeSignInHandoff(isPending: { false }) })
            let store = f.store(renewal: renewal)
            let meter = store.meter(.claude)
            meter.refresh(); try await settle(meter)
            let old = f.tracker.headline!
            f.desktop = "b" // Before the 15-second clock has noticed it.
            if rowAction { store.renewClaudeLogin(old) } else { store.perform(.renewClaude, for: meter) }
            try await settle(meter)
            precondition(meter.report?.accountUuid == "b" && runs == 0,
                         "A stale renewal button must refresh B without renewing A")
        }
    }

    @MainActor static func queuedRenewalAction() async throws {
        for rowAction in [false, true] {
            let f = Fixture(); defer { f.clean() }; var runs = 0
            let renewal = SignInRenewal(run: { _ in runs += 1; return ClaudeSignInHandoff(isPending: { false }) })
            let store = f.store(renewal: renewal), meter = store.meter(.claude)
            meter.refresh(); try await settle(meter)
            if rowAction { store.renewClaudeLogin(f.tracker.headline!) } else { store.perform(.renewClaude, for: meter) }
            // Change the external selection before the queued MainActor task gets to execute.
            f.desktop = "b"
            for _ in 0..<100 where meter.report?.accountUuid != "b" { try await Task.sleep(nanoseconds: 5_000_000) }
            precondition(meter.report?.accountUuid == "b" && runs == 0,
                         "A queued renewal carries its published selection and revalidates before starting")
        }
    }

    @MainActor static func lateRenewalFailure() async throws {
        for rowAction in [false, true] {
            let f = Fixture(); defer { f.clean() }
            var continuation: CheckedContinuation<Void, Never>?
            let renewal = SignInRenewal(run: { _ in
                await withCheckedContinuation { continuation = $0 }
                throw SyntheticRenewalError()
            })
            let store = f.store(renewal: renewal)
            let meter = store.meter(.claude)
            meter.refresh(); try await settle(meter)
            if rowAction { store.renewClaudeLogin(f.tracker.headline!) }
            else { store.perform(.renewClaude, for: meter) }
            for _ in 0..<100 where continuation == nil { try await Task.sleep(nanoseconds: 5_000_000) }
            precondition(continuation != nil)
            f.desktop = "b"; store.refreshClaudeSelectionIfChanged(); try await settle(meter)
            precondition(meter.report?.accountUuid == "b" && meter.error == nil)
            continuation?.resume()
            try await Task.sleep(nanoseconds: 50_000_000)
            precondition(meter.report?.accountUuid == "b" && meter.error == nil
                         && f.tracker.statuses.allSatisfy { $0.error == nil },
                         "A late renewal error cannot be attached to B's headline or login row")
        }
    }

    static func identityRevisions() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("claude-revision-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let login = ClaudeLogin(directory: root, configDir: root.path)
        let a = Data(#"{"oauthAccount":{"emailAddress":"same@example.test","accountUuid":"a"}}"#.utf8)
        let b = Data(#"{"oauthAccount":{"emailAddress":"same@example.test","accountUuid":"b"}}"#.utf8)
        try a.write(to: login.configFile, options: .atomic); let original = login.identityRevision()
        try b.write(to: login.configFile, options: .atomic)
        precondition(login.identityRevision() != original)
        try a.write(to: login.configFile, options: .atomic)
        precondition(login.identityRevision() != original, "Same identity after a replacement still has a different source revision")
    }
}
