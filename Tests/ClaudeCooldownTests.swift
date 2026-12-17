import Foundation

/// Deterministic synthetic responses only; no credentials, provider requests or app settings.
@main enum ClaudeCooldownTests {
    static let epoch = Date(timeIntervalSince1970: 1_800_000_000)
    static let body = Data(#"{"five_hour":{"utilization":25,"resets_at":"2030-01-01T00:00:00Z"}}"#.utf8)
    static let identity = ClaudeIdentity(email: "synthetic@example.test", accountUuid: "account-a", organizationUuid: "org-a")
    static let otherIdentity = ClaudeIdentity(email: "other@example.test", accountUuid: "account-b", organizationUuid: "org-b")

    static func credentials(_ bearer: String = "synthetic-only", expiresAt: Date? = nil) -> ClaudeCredentials {
        var oauth: [String: Any] = ["accessToken": bearer, "rateLimitTier": "max_20x"]
        if let expiresAt { oauth["expiresAt"] = expiresAt.timeIntervalSince1970 }
        let data = try! JSONSerialization.data(withJSONObject: ["claudeAiOauth": oauth])
        return ClaudeCredentials(data: data)!
    }

    static func profile(_ identity: ClaudeIdentity?, plan: String = "Ultra") -> Data {
        let account: [String: String?] = ["uuid": identity?.accountUuid, "email": identity?.email]
        let organization: [String: String?] = ["uuid": identity?.organizationUuid, "plan_display_name": plan]
        return try! JSONSerialization.data(withJSONObject: ["account": account.compactMapValues { $0 },
                                                           "organization": organization.compactMapValues { $0 }])
    }
    static func revision(_ identity: ClaudeIdentity?) -> ClaudeIdentityRevision {
        ClaudeIdentityRevision(identity: identity, modified: nil, size: nil, file: nil)
    }
    static func login(_ name: String, identity: ClaudeIdentity? = identity) -> ClaudeLogin {
        ClaudeLogin(directory: URL(fileURLWithPath: "/synthetic/" + name), configDir: name, identity: identity)
    }

    final class Fixture {
        var now = epoch
        var status = 429
        var header: String? = "900"
        var calls = 0
        var loads = 0
        var profileCalls = 0
        var selected: ClaudeIdentity? = identity
        let cooldown: ClaudeUsageCooldown
        let profiles = ClaudeVerifiedProfiles()
        init(directory: URL? = nil, writer: ((Data, URL) throws -> Void)? = nil) {
            cooldown = ClaudeUsageCooldown(directory: directory, writeRegistry: writer)
        }
        var client: ClaudeClient {
            ClaudeClient(cooldown: cooldown, profileCache: profiles, loadCredentials: { _ in
                self.loads += 1
                return credentials()
            }, identityRevision: { _ in revision(self.selected) }, clock: { self.now }, request: { _ in
                self.calls += 1
                return ProviderHTTP.Response(data: body, status: self.status, retryAfter: self.header)
            }, requestProfile: { _ in
                self.profileCalls += 1
                return ProviderHTTP.Response(data: profile(self.selected), status: 200)
            }, desktopUsage: { _ in nil })
        }

        // Registry tests that need a warm account seed only the same metadata a valid profile can cache.
        func prime(_ login: ClaudeLogin) async {
            let entry = ClaudeVerifiedProfiles.Entry(fingerprint: credentials().fingerprint,
                profile: ClaudeOAuthProfile(data: profile(login.identity ?? selected))!, verifiedAt: now, expiresAt: now.addingTimeInterval(1_800))
            await profiles.store(entry, for: login.key, at: now)
        }
    }

    @MainActor static func main() async throws {
        if CommandLine.arguments.contains("--cooldown-child") { try await child(); return }
        headers()
        retryMessage()
        try stableOwnership()
        try await stableAccountGates()
        try await partialOwners()
        try await interruptedPersistence()
        try await abandonedReservation()
        try await processes()
        try await coordinationFailure()
        try await oversizedTransportCooldown()
        try await cooldownAndIsolation()
        try await duplicateProfileReads()
        try await attestationAndAlternatives()
        try await credentialReplacement()
        try await profileFailures()
        try await profileCooldown()
        try await fallback()
        try await concurrentReads()
        try await cancelledWaiter()
        try await cancelledActive()
        try await ownership()
        try await cacheAndRefreshPaths()
        try await unverifiedQuotaDoesNotRoute()
        distinctOrganizationsWithSharedLabels()
        print("Claude usage cooldown tests passed.")
    }

    static func oversizedTransportCooldown() async throws {
        let fixture = Fixture()
        let oversized = Data(repeating: 0x61, count: 1_048_577)
        let url = URL(string: "https://synthetic.example.test/usage")!
        let limitedResponse = HTTPURLResponse(url: url, statusCode: 429, httpVersion: nil,
                                              headerFields: ["Retry-After": "900"])!
        var client = fixture.client
        client.request = { _ in
            fixture.calls += 1
            return try ProviderHTTP.normalize(data: oversized, response: limitedResponse,
                                              service: "Claude", maximumBytes: 1_048_576,
                                              preserveRateLimitMetadata: true)
        }
        let metadata = try ProviderHTTP.normalize(data: oversized, response: limitedResponse,
                                                  service: "Claude", maximumBytes: 1_048_576,
                                                  preserveRateLimitMetadata: true)
        precondition(metadata.data.isEmpty && metadata.retryAfter == "900", "Oversized 429 keeps only retry metadata")
        do {
            _ = try ProviderHTTP.normalize(data: oversized, response: limitedResponse, service: "Other", maximumBytes: 1_048_576)
            preconditionFailure("Legacy tuple callers reject oversized 429 responses")
        } catch ProviderError.invalidResponse { }
        _ = try await limited { _ = try await client.readUsage(login("oversized")) }
        let deadline = try await limited { _ = try await client.readUsage(login("oversized")) }
        precondition(deadline == epoch.addingTimeInterval(900) && fixture.calls == 1 && fixture.loads == 2,
                     "Oversized 429 establishes cooldown before another credential load or request")
        let ok = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        do {
            _ = try ProviderHTTP.normalize(data: oversized, response: ok, service: "Claude", maximumBytes: 1_048_576,
                                           preserveRateLimitMetadata: true)
            preconditionFailure("Oversized successful responses must be rejected")
        } catch ProviderError.invalidResponse { }
    }

    static func stableOwnership() throws {
        let renamed = ClaudeIdentity(email: "renamed@example.test", accountType: "enterprise",
                                     workspace: "Renamed workspace", accountUuid: "account-a", organizationUuid: "org-a")
        precondition(renamed.cooldownKey.matches(identity.cooldownKey),
                     "Same UUID retains its gate across mutable display metadata")
        precondition(ClaudeCooldownOwner(account: "account-a").matches(identity.cooldownKey),
                     "Opaque retry ownership survives incomplete display metadata")
        var orgA = identity, orgB = identity
        orgA.organizationUuid = "org-a"; orgB.organizationUuid = "org-b"
        precondition(!orgA.cooldownKey.matches(orgB.cooldownKey), "Verified organization IDs keep rate-limit scopes separate")
    }

    static func stableAccountGates() async throws {
        let fixture = Fixture()
        fixture.selected?.organizationUuid = "org-a"
        _ = try await limited { _ = try await fixture.client.readUsage(login("original", identity: fixture.selected)) }
        fixture.selected = ClaudeIdentity(email: "renamed@example.test", accountType: "enterprise",
                                          workspace: "Renamed workspace", accountUuid: "account-a", organizationUuid: "org-a")
        _ = try await limited { _ = try await fixture.client.readUsage(login("renamed", identity: fixture.selected)) }
        precondition(fixture.calls == 1 && fixture.loads == 2,
                     "Duplicate UUIDs cannot bypass cooldown through stale or renamed display metadata")
        fixture.selected?.organizationUuid = "org-b"; fixture.status = 200
        let independent = login("org-b", identity: fixture.selected)
        _ = try await limited { _ = try await fixture.client.readUsage(independent) }
        precondition(fixture.calls == 1 && fixture.loads == 2, "An unknown bearer waits for every active cooldown")
        await fixture.prime(independent)
        let result = try await fixture.client.readUsage(independent)
        precondition(fixture.calls == 2 && result.calibrationOrganizationID == "org-b",
                     "A different verified organization has an independent gate and owns its report")
    }

    static func partialOwners() async throws {
        var noAccount = identity; noAccount.accountUuid = nil
        var noOrganization = identity; noOrganization.organizationUuid = nil
        for partial in [noAccount, noOrganization, nil] {
            let fixture = Fixture(); fixture.selected = partial
            do {
                _ = try await fixture.client.readUsage(login("partial", identity: partial))
                preconditionFailure("Incomplete metadata cannot establish the intended owner")
            } catch ClaudeClientError.credentialOwnerMismatch {}
            precondition(fixture.profileCalls == 0 && fixture.calls == 0)
            fixture.selected = identity
            _ = try await limited { _ = try await fixture.client.readUsage(login("full")) }
            fixture.selected = partial
            _ = try await limited { _ = try await fixture.client.readUsage(login("partial", identity: partial)) }
            precondition(fixture.calls == 1 && fixture.loads == 3, "Partial aliases cannot bypass a known cooldown")
        }
    }

    static func interruptedPersistence() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("claude-cooldown-write-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var writes = 0
        let fixture = Fixture(directory: directory, writer: { data, url in
            writes += 1
            if writes == 2 { throw CocoaError(.fileWriteOutOfSpace) }
            try data.write(to: url, options: .atomic)
        })
        fixture.header = "7200"
        await fixture.prime(login("a"))
        do { _ = try await fixture.client.readUsage(login("a")); preconditionFailure("Completion write must fail") }
        catch let error as CocoaError { precondition(error.code == .fileWriteOutOfSpace) }
        let local = try await limited { _ = try await fixture.client.readUsage(login("a")) }
        precondition(local == epoch.addingTimeInterval(7200) && fixture.calls == 1,
                     "A failed completion retains the strongest known local deadline")
        let peer = Fixture(directory: directory)
        let uncertain = try await limited { _ = try await peer.client.readUsage(login("a")) }
        precondition(uncertain == epoch.addingTimeInterval(3600) && peer.calls == 0 && peer.loads == 0,
                     "Prewritten abandoned reservation protects other processes with conservative recovery")
        fixture.selected = otherIdentity
        fixture.status = 200
        let independent = login("other", identity: fixture.selected)
        await fixture.prime(independent)
        _ = try await fixture.client.readUsage(independent)
        fixture.selected = identity
        peer.now = uncertain; peer.status = 200
        _ = try await peer.client.readUsage(login("a"))
        fixture.now = uncertain.addingTimeInterval(1)
        _ = try await limited { _ = try await fixture.client.readUsage(login("a")) }
        precondition(fixture.calls == 2, "Unrelated success and peer recovery cannot erase a stronger unsaved local deadline")
        let blockedDirectory = directory.appendingPathComponent("blocked")
        let blocked = Fixture(directory: blockedDirectory, writer: { _, _ in throw CocoaError(.fileWriteOutOfSpace) })
        do { _ = try await blocked.client.readUsage(login("a")); preconditionFailure("Reservation write must fail") }
        catch let error as CocoaError { precondition(error.code == .fileWriteOutOfSpace) }
        precondition(blocked.calls == 0 && blocked.loads == 0, "No request or credentials before durable reservation")
    }

    static func abandonedReservation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("claude-cooldown-crash-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let result = try await ProcessRunner.run(URL(fileURLWithPath: CommandLine.arguments[0]),
            ["--cooldown-child", directory.path, "crash"], timeout: 10)
        precondition(result.status == 0)
        let fixture = Fixture(directory: directory)
        let until = try await limited { _ = try await fixture.client.readUsage(login("a")) }
        precondition(until == epoch.addingTimeInterval(3600) && fixture.calls == 0)
        fixture.now = until; fixture.status = 200
        _ = try await fixture.client.readUsage(login("a"))
        precondition(fixture.calls == 1, "A dead process's reservation recovers after bounded uncertainty")
    }

    static func child() async throws {
        let arguments = CommandLine.arguments
        let index = arguments.firstIndex(of: "--cooldown-child")!
        let directory = URL(fileURLWithPath: arguments[index + 1])
        let mode = arguments[index + 2]
        let fixture = Fixture(directory: directory)
        if mode == "success" || mode == "after-success" { fixture.now = epoch.addingTimeInterval(900) }
        if mode == "success" { fixture.status = 200 }
        if mode == "other" || mode == "cold-other" {
            fixture.status = 200
            fixture.selected = otherIdentity
        }
        if mode == "after-success" { fixture.header = nil }
        var client = fixture.client
        if mode == "hold" {
            let original = client.request
            client.request = { headers in
                try Data().write(to: directory.appendingPathComponent("entered"))
                for _ in 0..<1000 where !FileManager.default.fileExists(atPath: directory.appendingPathComponent("allow-release").path) {
                    try await Task.sleep(nanoseconds: 5_000_000)
                }
                precondition(FileManager.default.fileExists(atPath: directory.appendingPathComponent("allow-release").path))
                return try await original(headers)
            }
        }
        if mode == "crash" { client.request = { _ in _exit(0) } }
        if mode == "other" { await fixture.prime(login("child", identity: fixture.selected)) }
        do {
            _ = try await client.readUsage(login("child", identity: fixture.selected))
            print("success calls=\(fixture.calls)")
        } catch ClaudeClientError.rateLimitedUntil(let until) {
            print("limited calls=\(fixture.calls) loads=\(fixture.loads) until=\(Int(until.timeIntervalSince1970))")
        } catch ClaudeClientError.identityVerificationLimitedUntil(let until) {
            print("limited calls=\(fixture.calls) loads=\(fixture.loads) until=\(Int(until.timeIntervalSince1970))")
        }
    }

    static func processes() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("claude-cooldown-process-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        func run(_ mode: String) async throws -> String {
            let result = try await ProcessRunner.run(URL(fileURLWithPath: CommandLine.arguments[0]),
                ["--cooldown-child", directory.path, mode], timeout: 10)
            precondition(result.status == 0, "Synthetic subprocess must complete")
            return String(decoding: result.output, as: UTF8.self)
        }
        let first = Task { try await run("hold") }
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: directory.appendingPathComponent("entered").path) {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        precondition(FileManager.default.fileExists(atPath: directory.appendingPathComponent("entered").path))
        let second = Task { try await run("limited") }
        let unknown = Task { try await run("cold-other") }
        let independent = try await run("other")
        precondition(independent.contains("success calls=1"), "An unrelated verified owner can read while the first account remains in flight")
        try Data().write(to: directory.appendingPathComponent("allow-release"))
        let a = try await first.value, b = try await second.value, cold = try await unknown.value
        precondition(a.contains("calls=1") && b.contains("calls=0 loads=0") && cold.contains("calls=0 loads=0"),
                     "Concurrent processes without verification recheck every persisted cooldown before credentials")
        let fresh = try await run("limited")
        precondition(fresh.contains("calls=0 loads=0"), "A fresh CLI/GUI process honors the saved deadline")
        let success = try await run("success")
        precondition(success.contains("success calls=1"), "The saved deadline permits a read at its exact boundary")
        let reset = try await run("after-success")
        precondition(reset.contains("until=\(Int(epoch.timeIntervalSince1970 + 1200))"),
                     "Success in another process resets the fallback count")
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).filter { $0.pathExtension == "json" }
        precondition(files.count == 1 && files[0].lastPathComponent == "registry.json")
        let saved = try String(contentsOf: files[0])
        precondition(!saved.contains("synthetic") && !saved.contains("account-a"), "Persist only retry metadata under hashed filenames")
    }

    static func coordinationFailure() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("claude-cooldown-corrupt-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = Fixture(directory: directory)
        _ = try await limited { _ = try await fixture.client.readUsage(login("a")) }
        let file = directory.appendingPathComponent("registry.json")
        try Data("broken".utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: fixture.now], ofItemAtPath: file.path)
        let fresh = Fixture(directory: directory)
        do { _ = try await fresh.client.readUsage(login("a")); preconditionFailure("Corrupt retry state cannot allow a request") }
        catch ClaudeClientError.identityVerificationLimitedUntil(let until) { precondition(until == epoch.addingTimeInterval(3600)) }
        precondition(fresh.calls == 0 && fresh.loads == 0)
        fresh.now = epoch.addingTimeInterval(3600); fresh.status = 200
        _ = try await fresh.client.readUsage(login("a"))
        precondition(fresh.calls == 1, "Corrupt metadata recovery is bounded")
        try Data().write(to: file)
        try FileManager.default.setAttributes([.modificationDate: epoch], ofItemAtPath: file.path)
        let empty = Fixture(directory: directory)
        _ = try await limited { _ = try await empty.client.readUsage(login("a")) }
        precondition(empty.calls == 0 && empty.loads == 0, "Interrupted empty metadata is never a cleared cooldown")
        try FileManager.default.removeItem(at: file)
        let target = directory.appendingPathComponent("synthetic-target")
        try Data("preserved".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
        do { _ = try await fresh.client.readUsage(login("a")); preconditionFailure("Retry files cannot follow symlinks") }
        catch ClaudeClientError.cooldownUnavailable {}
        let preserved = try String(contentsOf: target)
        precondition(preserved == "preserved")
    }

    static func headers() {
        func delay(_ value: String?, server: String? = nil) -> TimeInterval? {
            ClaudeUsageCooldown.retryDelay(value, serverDate: server, now: epoch)
        }
        precondition(delay(" 900 ") == 900 && delay("0") == 0)
        precondition(delay("9999999999999999999999999999999999999999") == 86_400,
                     "Huge integer Retry-After is bounded to one day")
        precondition(delay("86400") == ClaudeUsageCooldown.maximumRetryDelay)
        precondition(delay("Wed, 21 Oct 2099 07:38:00 GMT") == 86_400,
                     "Far-future HTTP Retry-After is bounded to one day")
        for invalid in [nil, "", "-2", "+2", "1.5", "NaN", "Infinity", "soon", String(repeating: "9", count: 400)] {
            precondition(delay(invalid) == nil, "Invalid Retry-After uses fallback")
        }
        let server = "Wed, 21 Oct 2015 07:28:00 GMT"
        precondition(delay("Wed, 21 Oct 2015 07:38:00 GMT", server: server) == 600,
                     "HTTP date delay follows server clock, even when local clock differs")
        precondition(delay("Wednesday, 21-Oct-15 07:38:00 GMT", server: server) == 600)
        precondition(delay("Wed Oct 21 07:38:00 2015", server: server) == 600)
        precondition(delay(server) == nil && delay(server, server: server) == nil,
                     "Past and equal dates use fallback")
    }

    static func retryMessage() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        let now = calendar.date(from: DateComponents(year: 2026, month: 10, day: 29, hour: 18, minute: 40))!
        let later = calendar.date(from: DateComponents(year: 2026, month: 10, day: 29, hour: 18, minute: 59, second: 12))!
        let tomorrow = calendar.date(from: DateComponents(year: 2026, month: 10, day: 30, hour: 0, minute: 5))!
        precondition(ClaudeClientError.retryMessage(until: later, now: now, calendar: calendar)
                     == "Claude is limiting usage reads. Meter will retry after 18:59.", "Same-day retry shows the short time only")
        precondition(ClaudeClientError.retryMessage(until: tomorrow, now: now, calendar: calendar)
                     == "Claude is limiting usage reads. Meter will retry after 30 Oct, 00:05.", "Another day adds the short date")
    }

    static func limited(_ operation: () async throws -> Void) async throws -> Date {
        do { try await operation(); preconditionFailure("Expected rate limit") }
        catch ClaudeClientError.rateLimitedUntil(let until) { return until }
        catch ClaudeClientError.identityVerificationLimitedUntil(let until) { return until }
    }

    static func cooldownAndIsolation() async throws {
        let fixture = Fixture(), a = login("a"), duplicate = login("a-duplicate")
        let until = try await limited { _ = try await fixture.client.readUsage(a) }
        precondition(until == epoch.addingTimeInterval(900) && fixture.calls == 1)
        fixture.now = epoch.addingTimeInterval(899)
        _ = try await limited { _ = try await fixture.client.readUsage(duplicate) }
        _ = try await limited { _ = try await fixture.client.rawUsage() }
        let results = await ClaudeClient.readAll([a, duplicate], client: fixture.client)
        precondition(results.allSatisfy { if case .failure = $0 { return true }; return false })
        precondition(fixture.calls == 1 && fixture.loads == 2,
                     "Probe, readAll and duplicate account folders share cooldown before credentials")
        fixture.selected = otherIdentity
        fixture.status = 200
        let bLogin = login("b", identity: fixture.selected)
        await fixture.prime(bLogin)
        let b = try await fixture.client.readUsage(bLogin)
        precondition(b.accountUuid == "account-b" && fixture.calls == 2, "Another account can read immediately")
        fixture.selected = identity
        fixture.now = until
        _ = try await fixture.client.readUsage(a)
        precondition(fixture.calls == 3, "Exact cooldown boundary permits a read")
        fixture.status = 429; fixture.header = nil
        let restarted = try await limited { _ = try await fixture.client.readUsage(a) }
        precondition(restarted == until.addingTimeInterval(300), "Success resets fallback progression")
    }

    static func duplicateProfileReads() async throws {
        var owner = identity
        owner.organizationUuid = "synthetic-org"
        var alias = owner
        alias = ClaudeIdentity(email: "alias@example.test", accountUuid: owner.accountUuid,
                               organizationUuid: owner.organizationUuid)
        let logins = [login("a", identity: owner), login("alias", identity: alias)]
        for status in [200, 429, 503] {
            let fixture = Fixture()
            fixture.status = status
            var client = fixture.client
            client.identityRevision = { revision($0.identity) }
            client.requestProfile = { _ in ProviderHTTP.Response(data: profile(owner), status: 200) }
            let results = await ClaudeClient.readAll(logins, now: epoch, client: client)
            let preferred = ClaudeClient.preferredReadings(logins, results: results)
            precondition(fixture.calls == 1 && fixture.loads == 2 && preferred.logins == [logins[0]],
                         "Success, rate limits and indeterminate errors all stop duplicate reads")
            if status == 429 {
                guard case .failure(ClaudeClientError.rateLimitedUntil) = preferred.results[0] else {
                    preconditionFailure("The real cooldown failure wins over a skipped duplicate")
                }
            }
        }
        let fixture = Fixture()
        fixture.status = 200
        var client = fixture.client
        client.identityRevision = { revision($0.identity) }
        client.requestProfile = { _ in ProviderHTTP.Response(data: profile(owner), status: 200) }
        let load = client.loadCredentials
        for expired in [true, false] {
            client.loadCredentials = { login in
                if login == logins[0] {
                    if !expired { throw ClaudeClientError.notSignedIn() }
                    return ClaudeCredentials(data: Data(#"{"claudeAiOauth":{"accessToken":"synthetic-expired","expiresAt":1000}}"#.utf8))!
                }
                return try await load(login)
            }
            let previousCalls = fixture.calls
            let results = await ClaudeClient.readAll(logins, now: epoch, client: client)
            let preferred = ClaudeClient.preferredReadings(logins, results: results)
            precondition(fixture.calls == previousCalls + 1 && preferred.logins == [logins[1]]
                         && (try? preferred.results[0].get())?.accountUuid == owner.accountUuid,
                         "A missing or expired first profile still permits a working duplicate")
        }
    }

    static func attestationAndAlternatives() async throws {
        // The first profile claims A but has B's bearer. Either differing ID must block it.
        var differentAccount = identity; differentAccount.accountUuid = "account-b"
        var differentOrganization = identity; differentOrganization.organizationUuid = "org-b"
        for actual in [otherIdentity, differentAccount, differentOrganization] {
            let fixture = Fixture()
            let logins = [login("default"), login("matching")]
            var client = fixture.client
            var quotaHeaders: [String] = []
            client.loadCredentials = { credentials($0 == logins[0] ? "bearer-b" : "bearer-a") }
            client.requestProfile = { headers in
                fixture.profileCalls += 1
                let canonical = ClaudeIdentity(email: "renamed@example.test", accountUuid: "ACCOUNT-A", organizationUuid: "ORG-A")
                let owner = headers["Authorization"] == "Bearer bearer-b" ? actual : canonical
                return ProviderHTTP.Response(data: profile(owner), status: 200)
            }
            client.request = { headers in
                quotaHeaders.append(headers["Authorization"] ?? "")
                return ProviderHTTP.Response(data: body, status: 200)
            }

            let results = await ClaudeClient.readAll(logins, now: epoch, client: client)
            guard case .failure(let mismatch as ClaudeClientError) = results[0],
                  case .credentialOwnerMismatch = mismatch else {
                preconditionFailure("The mismatched bearer must never become a successful duplicate")
            }
            precondition(!mismatch.needsSignIn && mismatch.offersSignIn && ProviderFix.suggested(for: mismatch) == .renewClaude
                         && mismatch.errorDescription?.contains("matching sign-in") == true)
            let preferred = ClaudeClient.preferredReadings(logins, results: results)
            let report = try preferred.results[0].get()
            precondition(preferred.logins == [logins[1]] && quotaHeaders == ["Bearer bearer-a"])
            precondition(report.accountUuid == "ACCOUNT-A" && report.calibrationOrganizationID == "ORG-A"
                         && report.account == "renamed@example.test" && report.providerPlan == "Ultra",
                         "Server account and organization identity and plan own the report")
            _ = await ClaudeClient.readAll(logins, now: epoch, client: client)
            precondition(fixture.profileCalls == 2 && quotaHeaders == ["Bearer bearer-a", "Bearer bearer-a"],
                         "Both successful and mismatched attestations are bound to the exact bearer")

            let failure = ClaudeReadFailure(cause: mismatch, selected: identity, desktop: identity.accountUuid)
            precondition(failure.invalidates(report), "A proven mismatch clears an earlier live headline")
        }
    }

    static func credentialReplacement() async throws {
        let fixture = Fixture(); fixture.status = 200
        let signIn = login("rotating")
        var client = fixture.client
        var bearer = "first-bearer"
        let firstExpiry = epoch.addingTimeInterval(60)
        var expiresAt = firstExpiry
        client.loadCredentials = { _ in credentials(bearer, expiresAt: expiresAt) }
        client.requestProfile = { headers in
            fixture.profileCalls += 1
            let owner = headers["Authorization"] == "Bearer other-bearer" ? otherIdentity : identity
            return ProviderHTTP.Response(data: profile(owner), status: 200)
        }
        _ = try await client.readUsage(signIn)
        _ = try await client.readUsage(signIn)
        precondition(fixture.profileCalls == 1 && fixture.calls == 2, "Repeated usage reads reuse fresh attestation")
        fixture.now = firstExpiry
        expiresAt = epoch.addingTimeInterval(7_200)
        _ = try await client.readUsage(signIn)
        precondition(fixture.profileCalls == 2 && fixture.calls == 3, "Credential expiry bounds cached attestation")
        fixture.now = firstExpiry.addingTimeInterval(1_800)
        _ = try await client.readUsage(signIn)
        precondition(fixture.profileCalls == 3 && fixture.calls == 4, "Attestation has a bounded lifetime")
        fixture.now = firstExpiry
        _ = try await client.readUsage(signIn)
        precondition(fixture.profileCalls == 4 && fixture.calls == 5, "Clock rollback discards future attestations")
        bearer = "other-bearer"
        do {
            _ = try await client.readUsage(signIn)
            preconditionFailure("Replacing a bearer cannot inherit the old owner's proof")
        } catch ClaudeClientError.credentialOwnerMismatch {}
        precondition(fixture.profileCalls == 5 && fixture.calls == 5)

        let racing = Fixture(); var racer = racing.client
        bearer = "first-bearer"
        racer.loadCredentials = { _ in credentials(bearer) }
        racer.requestProfile = { _ in
            bearer = "other-bearer"
            return ProviderHTTP.Response(data: profile(identity), status: 200)
        }
        do {
            _ = try await racer.readUsage(signIn)
            preconditionFailure("The bearer changed between the profile request and the quota request")
        } catch ClaudeClientError.credentialsChangedDuringRead {}
        precondition(racing.calls == 0)

        racer.requestProfile = { _ in
            racing.selected = otherIdentity
            return ProviderHTTP.Response(data: profile(identity), status: 200)
        }
        do {
            _ = try await racer.readUsage(login("revision-change"))
            preconditionFailure("The selected owner changed during attestation")
        } catch ClaudeClientError.accountChanged {}
        precondition(racing.calls == 0)
    }

    static func profileFailures() async throws {
        let fixture = Fixture()
        var client = fixture.client
        var missingOrg = identity; missingOrg.organizationUuid = nil
        let failures = [
            ProviderHTTP.Response(data: Data(), status: 200),
            ProviderHTTP.Response(data: profile(missingOrg), status: 200),
            ProviderHTTP.Response(data: profile(identity), status: 403),
            ProviderHTTP.Response(data: profile(identity), status: 503)
        ]
        for failure in failures {
            client.requestProfile = { _ in failure }
            do {
                _ = try await client.readUsage(login("malformed"))
                preconditionFailure("Unverified profile must not return quota")
            } catch ClaudeClientError.identityUnavailable {}
            let aliases = await ClaudeClient.readAll([login("malformed"), login("alias")], client: client)
            guard case .failure(ClaudeClientError.duplicateNotRead) = aliases[1] else {
                preconditionFailure("An indeterminate profile response stops duplicate reads")
            }
        }
        client.requestProfile = { _ in ProviderHTTP.Response(data: Data(), status: 401) }
        do {
            _ = try await client.readUsage(login("rejected"))
            preconditionFailure("A rejected profile cannot produce quota")
        } catch let issue as ClaudeClientError {
            precondition(issue.needsSignIn && issue.ownershipUnverified && issue.invalidatesLiveIdentity,
                         "Cold auth rejection offers sign-in and invalidates previous unverified quota")
        }
        client.requestProfile = { _ in throw ProviderError.network("Claude") }
        do {
            _ = try await client.rawUsage()
            preconditionFailure("The diagnostic probe must verify ownership before reading quota")
        } catch ClaudeClientError.identityUnavailable {}
        precondition(fixture.calls == 0)

        client.requestProfile = { _ in ProviderHTTP.Response(data: profile(identity, plan: "Untrusted\nLabel"), status: 200) }
        fixture.status = 200
        let report = try await client.readUsage(login("invalid-label"))
        precondition(report.providerPlan == "Max 20x", "Malformed optional plan labels are ignored")
    }

    static func profileCooldown() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("claude-profile-cooldown-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = Fixture(directory: directory)
        var client = fixture.client
        client.requestProfile = { _ in
            fixture.profileCalls += 1
            return ProviderHTTP.Response(data: Data(), status: 429, retryAfter: "900")
        }
        let deadline = try await limited { _ = try await client.readUsage(login("unverified")) }
        precondition(deadline == epoch.addingTimeInterval(900) && fixture.calls == 0
                     && fixture.profileCalls == 1 && fixture.loads == 1)
        let peer = Fixture(directory: directory)
        peer.selected = otherIdentity; peer.status = 200
        let other = login("different", identity: otherIdentity)
        await peer.prime(other)
        let persisted = try await limited { _ = try await peer.client.readUsage(other) }
        _ = try await limited { _ = try await peer.client.rawUsage() }
        precondition(persisted == deadline && peer.loads == 0 && peer.calls == 0 && peer.profileCalls == 0,
                     "An unattributed 429 is durable and blocks even a previously verified owner")
        peer.now = deadline
        let report = try await peer.client.readUsage(other)
        precondition(report.accountUuid == otherIdentity.accountUuid && peer.calls == 1,
                     "Retry-After permits verified usage at the exact deadline")
    }

    static func fallback() async throws {
        let fixture = Fixture(); fixture.header = nil
        for delay in [300.0, 600, 1200, 2400, 3600, 3600, 3600] {
            let start = fixture.now
            let until = try await limited { _ = try await fixture.client.readUsage(login("a")) }
            precondition(until == start.addingTimeInterval(delay), "Fallback backs off with a one-hour ceiling")
            fixture.now = until
        }
        fixture.status = 500
        do { _ = try await fixture.client.readUsage(login("a")); preconditionFailure() } catch ProviderError.requestFailed {}
        fixture.status = 429
        let until = try await limited { _ = try await fixture.client.readUsage(login("a")) }
        precondition(until == fixture.now.addingTimeInterval(3600), "Non-success cannot erase rate-limit history")
    }

    actor Latch {
        var entered = false
        var continuation: CheckedContinuation<Void, Never>?
        func suspend() async { entered = true; await withCheckedContinuation { continuation = $0 } }
        func release() { continuation?.resume(); continuation = nil }
    }

    static func concurrentReads() async throws {
        let fixture = Fixture(), latch = Latch()
        var client = fixture.client
        let original = client.request
        client.request = { headers in await latch.suspend(); return try await original(headers) }
        let first = Task { try await limited { _ = try await client.readUsage(login("a")) } }
        while !(await latch.entered) { await Task.yield() }
        let second = Task { try await limited { _ = try await client.readUsage(login("duplicate")) } }
        await Task.yield()
        await latch.release()
        let a = try await first.value, b = try await second.value
        precondition(a == b && fixture.calls == 1 && fixture.loads == 2,
                     "Already queued readers recheck cooldown after the first 429")
    }

    static func cancelledWaiter() async throws {
        let fixture = Fixture(), latch = Latch()
        fixture.status = 200
        var client = fixture.client
        let original = client.request
        client.request = { headers in await latch.suspend(); return try await original(headers) }
        let first = Task { try await client.readUsage(login("a")) }
        while !(await latch.entered) { await Task.yield() }
        let second = Task { try await client.readUsage(login("duplicate")) }
        await Task.yield(); second.cancel(); await latch.release()
        _ = try await first.value
        do { _ = try await second.value; preconditionFailure("Cancelled queued request must not run") }
        catch is CancellationError {}
        precondition(fixture.calls == 1 && fixture.loads == 2)
    }

    static func cancelledActive() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("claude-cooldown-cancel-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = Fixture(directory: directory), latch = Latch()
        fixture.status = 200
        var client = fixture.client
        client.request = { _ in
            await latch.suspend()
            try Task.checkCancellation()
            return ProviderHTTP.Response(data: body, status: 200)
        }
        let pending = Task { try await client.readUsage(login("a")) }
        while !(await latch.entered) { await Task.yield() }
        pending.cancel(); await latch.release()
        do { _ = try await pending.value; preconditionFailure("Cancelled active request must remain cancelled") }
        catch is CancellationError {}
        _ = try await fixture.client.readUsage(login("a"))
        precondition(fixture.calls == 1, "Cancelled active request removes its durable reservation before immediate retry")
    }

    static func ownership() async throws {
        let fixture = Fixture()
        fixture.status = 200
        var client = fixture.client
        let original = client.request
        client.request = { headers in
            fixture.selected = otherIdentity
            return try await original(headers)
        }
        do { _ = try await client.readUsage(login("a")); preconditionFailure("Changed owner cannot publish") }
        catch ClaudeClientError.accountChanged {}
        let changed = try await fixture.client.readUsage(login("same-folder", identity: fixture.selected))
        precondition(changed.accountUuid == "account-b", "Same folder with new verified owner is isolated")
    }

    @MainActor static func cacheAndRefreshPaths() async throws {
        let fixture = Fixture(), suite = "claude-cooldown-test-" + UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let accounts = AccountCache(preferences: preferences, key: "claudeAccountCache")
        let logins = [login("a")]
        let selection = ClaudeSelection(desktop: nil, pinned: nil, profiles: [])
        let loginsStore = ClaudeLogins(preferences: preferences, selection: { selection }, discover: { logins }, readAll: {
            await ClaudeClient.readAll($0, client: fixture.client)
        })
        let meter = ProviderMeter(provider: .claude, preferences: preferences, publicationRead: {
            try await loginsStore.readForPublication()
        })
        var samples = 0
        meter.onSample = { _, _ in samples += 1 }
        meter.onResult = { report, at in if let report { accounts.record(report, at: at) } }
        func settle() async {
            while meter.refreshing { await Task.yield() }
        }
        fixture.status = 200
        meter.refresh(); await settle()
        let savedReport = meter.report, savedTime = meter.updatedAt
        let encoded = preferences.data(forKey: "claudeAccountCache")
        precondition(encoded != nil, "The successful account reading is durably cached")
        precondition(savedReport?.entries.first?.window.usedPercent == 25 && samples == 1)
        fixture.status = 429
        meter.refresh(); await settle()
        precondition(meter.error != nil && meter.stale && meter.report?.accountUuid == "account-a")
        precondition(meter.updatedAt == savedTime && samples == 1,
                     "429 retains prior quota and timestamp without recording a successful sample")
        meter.refresh(); await settle()
        meter.tick(Date(timeIntervalSince1970: 2_000_000_000)); await settle()
        meter.universalReset = UniversalReset(id: "synthetic", provider: .claude, date: Date(), note: "Synthetic", url: nil)
        meter.refresh(); await settle()
        let automatic = ProviderMeter(provider: .claude, preferences: preferences, read: {
            try await fixture.client.readUsage(login("a"))
        })
        automatic.refreshIfDue(); while automatic.refreshing { await Task.yield() }
        precondition(automatic.error != nil)
        precondition(fixture.calls == 2 && fixture.loads == 3,
                     "Automatic, manual, timed-window and announced-reset refreshes cannot bypass cooldown")
        precondition(meter.report?.entries.first?.window.usedPercent == 25 && meter.updatedAt == savedTime && samples == 1)
        precondition(preferences.data(forKey: "claudeAccountCache") == encoded,
                     "Suppressed reads cannot overwrite retained successful account data")
        var otherCalls = 0
        let other = ProviderMeter(provider: .codex, preferences: preferences, read: {
            otherCalls += 1; return UsageReport(entries: [])
        })
        other.refresh(); while other.refreshing { await Task.yield() }
        precondition(otherCalls == 1 && other.error == nil, "Claude cooldown cannot block another provider")
    }
    @MainActor static func unverifiedQuotaDoesNotRoute() async throws {
        let fixture = Fixture(), suite = "claude-owner-routing-test-" + UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        preferences.set(["claude"], forKey: "enabledProviders")
        preferences.set(false, forKey: "showActivity")
        let logins = [login("a")], selection = ClaudeSelection(desktop: nil, pinned: nil, profiles: [])
        var bearer = "verified-first"
        var client = fixture.client
        client.loadCredentials = { _ in credentials(bearer) }
        client.requestProfile = { headers in
            if headers["Authorization"] == "Bearer verified-first" {
                return ProviderHTTP.Response(data: profile(identity), status: 200)
            }
            return ProviderHTTP.Response(data: Data(), status: 503)
        }
        let tracker = ClaudeLogins(preferences: preferences, selection: { selection }, discover: { logins }, readAll: {
            await ClaudeClient.readAll($0, now: epoch, client: client)
        })
        let store = MeterStore(preferences: preferences,
            activity: ActivityStore(accounts: AccountCache(preferences: preferences), preferences: preferences, cacheDirectory: nil),
            burn: BurnHistory(url: nil), officialUpdates: OfficialUpdates(cacheURL: nil),
            sync: SyncClient(ownID: "synthetic-claude-owner-routing", cacheDirectory: nil),
            overrides: UserOverrides(), claudeLogins: tracker)
        let meter = store.meter(.claude), cache = store.claudeAccounts
        fixture.status = 200
        meter.refresh()
        while meter.refreshing { await Task.yield() }
        precondition(meter.report?.accountUuid == identity.accountUuid && store.seats(at: epoch)[.claude]?.count == 1)

        let previous = cache.accounts[0]
        var legacy = previous
        legacy.workspace = "Legacy workspace"
        legacy.claudeOrganizationUuid = nil
        var other = previous
        other.workspace = "Other workspace"
        other.claudeOrganizationUuid = "different-org"
        cache.replaceAccountsForTests([previous, legacy, other])

        bearer = "unverified-replacement"
        meter.refresh()
        while meter.refreshing { await Task.yield() }
        precondition(meter.report == nil && meter.updatedAt == nil && meter.error != nil && fixture.calls == 1,
                     "A profile failure for a changed bearer clears the previous live reading")
        precondition(cache.accounts == [previous, legacy, other], "Ownership failures preserve retained evidence")
        let projected = cache.currentAccounts
        precondition(projected[0].quotaUnconfirmed && projected[1].quotaUnconfirmed && !projected[2].quotaUnconfirmed,
                     "Legacy rows match conservatively; a known different organization retains capacity")
        precondition(store.seats(at: epoch)[.claude]?.count == 1,
                     "Only the known unrelated organization remains eligible for local routing")
        let capture = SnapshotCapture(store, now: epoch)
        precondition(capture.claudeAccounts == projected, "Snapshot routing uses the same unavailable-account projection")
        let device: [String: Any] = ["id": "synthetic", "name": "Synthetic", "platform": "macos"]
        let snapshot = SnapshotAssembler().document(capture, now: epoch, device: device)
        let published = snapshot["claude_accounts"] as? [[String: Any]] ?? []
        let withheld = published.first { $0["workspace"] as? String == legacy.workspace }
        let current = withheld?["windows"] as? [[String: Any]]
        let evidence = withheld?["reported_windows"] as? [[String: Any]]
        let knownOrganization = published.first { $0["workspace"] as? String == other.workspace }
        precondition(knownOrganization?["organization_uuid"] as? String == other.claudeOrganizationUuid,
                     "Known organizations are exported without assigning one to legacy evidence")
        precondition(withheld?["source_unavailable"] as? Bool == true && current?.first?["used_pct"] is NSNull
                     && evidence?.first?["used_pct"] as? Double == 25,
                     "Export retains raw evidence separately and withholds current percentages")

        bearer = "verified-first"
        meter.refresh()
        while meter.refreshing { await Task.yield() }
        precondition(meter.report?.accountUuid == identity.accountUuid && !cache.currentAccounts[0].quotaUnconfirmed,
                     "A later verified reading restores capacity")

        var partial = identity
        partial.organizationUuid = nil
        let partialFailure = ClaudeLoginStatus(login: login("a", identity: partial),
            result: .failure(ClaudeClientError.credentialOwnerMismatch(folder: "a")), readAt: epoch, headline: true)
        let otherFolder = ClaudeLoginStatus(login: login("other-folder"),
            result: .success(meter.report!), readAt: epoch, headline: false)
        for batch in [[partialFailure, otherFolder], [otherFolder, partialFailure]] {
            cache.updateClaudeOwnership(batch)
            precondition(cache.currentAccounts.allSatisfy(\.quotaUnconfirmed),
                         "A different folder's success cannot erase the active incomplete owner in either order")
            cache.updateClaudeOwnership([otherFolder])
            precondition(cache.currentAccounts.allSatisfy(\.quotaUnconfirmed),
                         "Only the affected folder can resolve its earlier incomplete identity")
            cache.updateClaudeOwnership(tracker.statuses)
            precondition(cache.currentAccounts.first { $0.claudeOwnerKey == previous.claudeOwnerKey }?.quotaUnconfirmed == false,
                         "A strong read in the affected folder resolves its earlier incomplete owner")
        }
        precondition(cache.currentAccounts.first { $0.id == legacy.id }?.quotaUnconfirmed == true,
                     "The old row still has no verified organization")

        var renamed = meter.report!
        renamed.account = "renamed@example.test"
        renamed.observedAt = epoch.addingTimeInterval(1)
        cache.record(renamed, at: epoch.addingTimeInterval(1))
        let aliases = cache.currentAccounts.filter { $0.claudeOwnerKey == previous.claudeOwnerKey }
        precondition(aliases.count == 1 && aliases[0].email == renamed.account && aliases[0].updatedAt == renamed.observedAt
                     && cache.accounts.filter { $0.claudeOwnerKey == previous.claudeOwnerKey && $0.device == nil }.count == 1,
                     "A renamed email keeps history while the latest strong owner supplies current quota once")
        precondition(store.seats(at: epoch.addingTimeInterval(1))[.claude]?.count == 2,
                     "A live old alias and a saved new alias do not create two seats")
        let planning = CapacityOverview(store: store, width: 430)
        let dock = DockAccountsHoverSnapshot(meter: meter, store: store,
            classifications: AccountClassificationStore(preferences: preferences))
        func isLiveOwner(_ report: UsageReport) -> Bool {
            report.accountUuid == identity.accountUuid && report.calibrationOrganizationID == identity.organizationUuid
        }
        precondition(CapacityOverviewModel.deduplicated(planning.inputsForTests()).filter { isLiveOwner($0.report) }.count == 1
                     && dock.accounts.filter { isLiveOwner($0.input.report) }.count == 1,
                     "All plans and dock show one row when the live and saved emails differ")
    }

    @MainActor static func distinctOrganizationsWithSharedLabels() {
        let suite = "claude-shared-label-tests-" + UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        preferences.set(["claude"], forKey: "enabledProviders")
        preferences.set(false, forKey: "showActivity")
        let history = BurnHistory(url: nil)
        let store = MeterStore(preferences: preferences,
            activity: ActivityStore(accounts: AccountCache(preferences: preferences), preferences: preferences, cacheDirectory: nil),
            burn: history, officialUpdates: OfficialUpdates(cacheURL: nil),
            sync: SyncClient(ownID: "synthetic-shared-claude-labels", cacheDirectory: nil),
            overrides: UserOverrides())
        let cache = store.claudeAccounts
        let meter = store.meter(.claude)
        let classifications = AccountClassificationStore(preferences: preferences)
        func report(organization: String?, used: Double, opus: Double, at date: Date) -> UsageReport {
            func entry(_ bucket: String, name: String, used: Double) -> UsageEntry {
                .init(id: bucket + "/week", bucketId: bucket, bucketName: name,
                    window: .init(usedPercent: used, windowDurationMins: 10080,
                                  resetsAt: epoch.addingTimeInterval(7200).timeIntervalSince1970))
            }
            var report = UsageReport(entries: [entry("claude", name: "Claude", used: used),
                                                entry("opus", name: "Opus", used: opus)],
                plan: "Max 5x", accountType: "team", workspace: "Shared label", account: "shared@example.test")
            report.accountUuid = "same-account"
            report.calibrationOrganizationID = organization
            report.observedAt = date
            return report
        }
        let legacy = report(organization: nil, used: 35, opus: 10, at: epoch.addingTimeInterval(-90))
        let local = report(organization: "org-local", used: 60, opus: 100, at: epoch)
        let peer = report(organization: "org-peer", used: 30, opus: 20, at: epoch)
        cache.record(legacy, at: epoch)
        classifications.set(.personal, provider: .claude, report: legacy)
        cache.record(local, at: epoch)
        cache.record(peer, at: epoch, device: "Synthetic PC")
        let restored = AccountCache(preferences: preferences, key: "claudeAccountCache")
        precondition(restored.accounts.count == 3 && Set(restored.accounts.map(\.id)).count == 3,
                     "Both organization observations and the original legacy row survive a disk round trip")
        precondition(restored.currentAccounts.first { $0.claudeOwnerKey == nil }?.quotaUnconfirmed == true
                     && restored.accounts.first { $0.claudeOwnerKey == nil }?.quotaUnconfirmed == false)
        precondition(restored.peerReading(accountUuid: "same-account") == nil,
                     "A Desktop account UUID alone cannot choose between retained organizations")
        precondition(classifications.category(provider: .claude, report: local) == .uncategorized
                     && classifications.category(provider: .claude, report: peer) == .uncategorized,
                     "An ambiguous display label's category cannot label either verified organization")
        classifications.set(.work, provider: .claude, report: local)
        classifications.set(.personal, provider: .claude, report: peer)

        meter.report = local
        meter.updatedAt = epoch
        meter.now = epoch
        let inputs = CapacityOverviewModel.deduplicated(CapacityOverview(store: store, width: 430).inputsForTests())
        let plan = AccountPlanningModel.make(inputs.map {
            .init(source: $0, category: classifications.category(provider: .claude, report: $0.report), cadence: [:])
        }, now: epoch, grouping: .account, scenario: .idle)
        precondition(plan.memberCount == 2 && Set(plan.accounts.map(\.label)).count == 2
                     && Set(plan.accounts.map { $0.input.category }) == [.work, .personal],
                     "Planning uses two distinguishable account layers and no extra ambiguous legacy capacity")
        let dock = DockAccountsHoverSnapshot(meter: meter, store: store, classifications: classifications)
        precondition(dock.accountCount == 2 && Set(dock.accounts.map(\.identity)).count == 2
                     && dock.accounts.first?.input.report.claudeOwnerKey == local.claudeOwnerKey)
        let seats = store.seats(at: epoch)[.claude] ?? []
        precondition(seats.count == 2 && seats.first { $0.live }?.modelCaps.first?.remaining == 0
                     && seats.first { !$0.live }?.modelCaps.first?.remaining == 80,
                     "Each seat keeps its own Opus cap for routing")

        let expiredIdentity = ClaudeIdentity(email: local.account!, accountType: local.accountType, workspace: local.workspace,
            accountUuid: local.accountUuid, organizationUuid: local.calibrationOrganizationID)
        let expired = ClaudeLoginStatus(login: login("local", identity: expiredIdentity),
            result: .failure(ClaudeClientError.notSignedIn(folder: "local")), readAt: epoch, headline: false)
        precondition(restored.accounts.filter { expired.matches($0) }.map(\.claudeOwnerKey) == [local.claudeOwnerKey],
                     "A sign-in action for a declared profile cannot attach to the identical-looking peer organization")

        history.record(.claude, report: legacy, at: epoch)
        history.record(.claude, report: local, at: epoch)
        history.record(.claude, report: peer, at: epoch)
        var renamed = local
        renamed.account = "renamed@example.test"
        let scopedHistory = history.retainedHistory(.claude, window: renamed.entries[0], report: renamed, now: epoch)
        let peerHistory = history.retainedHistory(.claude, window: peer.entries[0], report: peer, now: epoch)
        precondition(scopedHistory.verified.map(\.used) == [60] && peerHistory.verified.map(\.used) == [30]
                     && peerHistory.providerReference.map(\.used) == [35],
                     "The renamed owner keeps its exact series while the old display series remains separate evidence")
        precondition(classifications.category(provider: .claude, report: renamed) == .work)

        let collidingIDs = ["aaaa1111-aaaa-4aaa-8aaa-aaaaaaaa9999", "aaaa2222-aaaa-4aaa-8aaa-aaaaaaaa9999"]
        let opaqueReports = collidingIDs.map { organization -> UsageReport in
            var report = local
            report.calibrationOrganizationID = organization
            return report
        }
        let shortLabels = ClaudeQuotaOwner.displayLabels(opaqueReports)
        precondition(shortLabels.count == 2 && Set(shortLabels.values).count == 2
                     && shortLabels.values.allSatisfy { $0.count < collidingIDs[0].count },
                     "Organization abbreviations expand shared prefixes and suffixes until distinct")

        var directSibling = peer
        directSibling.account = "older-direct-alias@example.test"
        directSibling.observedAt = epoch.addingTimeInterval(-60)
        cache.record(directSibling, at: epoch)
        precondition(cache.currentAccounts.first { $0.claudeOwnerKey == peer.claudeOwnerKey }?.device == "Synthetic PC",
                     "The newer peer still supplies local display for the owner")
        let capture = SnapshotCapture(store, now: epoch)
        let document = SnapshotAssembler().document(capture, now: epoch,
            device: ["id": "synthetic-mac", "name": "Synthetic Mac", "platform": "macos"])
        let received = try! PeerDevice.parse(JSONSerialization.data(withJSONObject: document), fetchedAt: epoch)
        let imported = received?.accounts.first { $0.1.claudeOwnerKey == peer.claudeOwnerKey }?.1
        precondition(imported?.account == directSibling.account && imported?.observedAt == directSibling.observedAt,
                     "Snapshot and peer import retain the non-headline direct origin even when its peer alias is newer")
        let capabilities = ModelCapabilities(version: 1, as_of: "2026-11-06", work_types: ["writing"],
            models: [.init(id: "synthetic-opus", provider: "claude", display: "Opus", scores: ["writing": 80])])
        let picks = Router.recommend(.writing, table: capabilities, seats: [.claude: seats])
        precondition(picks.count == 1 && picks[0].seat.ownerLabel?.contains("org-peer") == true
                     && picks[0].snapshot["organization_uuid"] as? String == peer.calibrationOrganizationID,
                     "Only the owner with available Opus quota is recommended, with its exact organization and collision label")

        var active = local
        active.entries[1] = peer.entries[1]
        let liveSeat = Router.liveSeat(.claude, report: active, now: epoch)!
        let modelLimits = Router.modelLimits(table: capabilities, reports: [.claude: active], now: epoch)
        let livePick = Router.recommend(.writing, table: capabilities, seats: [.claude: [liveSeat, seats[1]]],
                                        modelLimits: modelLimits).first { $0.seat.live }
        precondition(livePick?.seat.remaining == 40 && livePick?.seat.ownerLabel?.contains("org-local") == true
                     && livePick?.snapshot["organization_uuid"] as? String == local.calibrationOrganizationID,
                     "Applying the live model-limit adapter preserves the live seat's exact organization and collision label")
    }

}
