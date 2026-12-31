import Combine
import CryptoKit
import Darwin
import Foundation
import LocalAuthentication
import Security

/// Reads Claude plan limits with the sign-ins Claude Code already keeps on this Mac: the default
/// config folder (`~/.claude`, or `CLAUDE_CONFIG_DIR`), other `~/.claude-*` folders and folders from
/// settings. Each token stays in memory for a single request; it is never refreshed, stored or logged.
struct ClaudeClient {
    static let endpoint = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    static let profileEndpoint = URL(string: "https://api.anthropic.com/api/oauth/profile")!

    var cooldown: ClaudeUsageCooldown = .shared
    var profileCache: ClaudeVerifiedProfiles = .shared
    /// Minimum pause between distinct owner groups in `readAll` (nil uses 1.25s for `.shared` cooldown and 0 for isolated test fixtures).
    var requestSpacing: TimeInterval? = nil
    var loadCredentials: (ClaudeLogin) async throws -> ClaudeCredentials = { try await ClaudeCredentials.load($0) }
    var identityRevision: (ClaudeLogin) -> ClaudeIdentityRevision = { $0.identityRevision() }
    var clock: () -> Date = { Date() }
    var request: ([String: String]) async throws -> ProviderHTTP.Response = {
        try await ProviderHTTP.getResponse(Self.endpoint, headers: $0, service: "Claude")
    }
    var requestProfile: ([String: String]) async throws -> ProviderHTTP.Response = {
        try await ProviderHTTP.getResponse(Self.profileEndpoint, headers: $0, service: "Claude", maximumBytes: 65_536)
    }
    /// Claude Desktop's own latest usage sample for an organization (see `DesktopPlanUsage`).
    var desktopUsage: (String) -> DesktopPlanUsage.Sample? = { DesktopPlanUsage.latest(organization: $0) }

    /// The probe uses the same account gate as regular and manual reads.
    func rawUsage() async throws -> Data {
        try await response(.defaultLogin).response.data
    }

    private struct UsageRead {
        let response: ProviderHTTP.Response
        let identity: ClaudeIdentity
        let plan: String?
        let source: String
    }

    private func response(_ login: ClaudeLogin) async throws -> UsageRead {
        let revision = identityRevision(login)
        if let identity = login.identity, identity != revision.identity {
            throw identity.routingKey == revision.identity?.routingKey
                ? ClaudeClientError.profileChangedDuringRead : ClaudeClientError.accountChanged
        }
        if let cached = await profileCache.entry(for: login.key, at: clock()),
           let read = try await usage(login, revision: revision, profile: cached) {
            return read
        }
        let verified: ClaudeVerifiedProfiles.Entry
        do { verified = try await attest(login, revision: revision) }
        catch ClaudeClientError.rateLimitedUntil(let until) {
            throw ClaudeClientError.identityVerificationLimitedUntil(until)
        }
        guard verified.profile.identity.ownerKey == revision.identity?.ownerKey else {
            throw ClaudeClientError.credentialOwnerMismatch(folder: login.customName)
        }
        guard let read = try await usage(login, revision: revision, profile: verified) else {
            throw ClaudeClientError.credentialsChangedDuringRead
        }
        return read
    }

    private func currentCredentials(_ login: ClaudeLogin, revision: ClaudeIdentityRevision) async throws -> ClaudeCredentials {
        try validateRevision(login, revision)
        let credentials = try await loadCredentials(login)
        try Task.checkCancellation()
        try validateRevision(login, revision)
        let now = clock()
        if let expiry = credentials.expiresAt, expiry <= now {
            throw ClaudeClientError.loginExpired("\(credentials.source) sign-in expired \(ageText(expiry, now: now))", folder: login.customName)
        }
        return credentials
    }

    private func attest(_ login: ClaudeLogin, revision: ClaudeIdentityRevision) async throws
        -> ClaudeVerifiedProfiles.Entry {
        // Until the server establishes ownership, any retry deadline must apply to every owner.
        let entry = try await cooldown.perform(scope: ClaudeCooldownOwner(), clock: clock) {
            let credentials: ClaudeCredentials
            do { credentials = try await currentCredentials(login, revision: revision) }
            catch ClaudeClientError.notSignedIn(let folder, _) {
                throw ClaudeClientError.notSignedIn(folder: folder, unverified: true)
            } catch ClaudeClientError.loginExpired(let detail, let folder, _) {
                throw ClaudeClientError.loginExpired(detail, folder: folder, unverified: true)
            }
            guard revision.identity?.ownerKey != nil else {
                throw ClaudeClientError.credentialOwnerMismatch(folder: login.customName)
            }
            let response: ProviderHTTP.Response
            do { response = try await requestProfile(credentials.requestHeaders) }
            catch {
                try Task.checkCancellation()
                throw ClaudeClientError.identityUnavailable
            }
            if response.status == 429 { return (nil as ClaudeVerifiedProfiles.Entry?, response) }
            if response.status == 401 {
                throw ClaudeClientError.loginExpired("\(credentials.source) sign-in was rejected", folder: login.customName, unverified: true)
            }
            guard response.status == 200, let profile = ClaudeOAuthProfile(data: response.data) else {
                throw ClaudeClientError.identityUnavailable
            }
            let verifiedAt = clock()
            let ttl = profileCache.profileTTL
            let expiry = min(credentials.expiresAt ?? .distantFuture, verifiedAt.addingTimeInterval(ttl))
            // A verified profile clears only unknown-owner backoff. Quota owners keep their own history.
            let success = ProviderHTTP.Response(data: Data(), status: 200)
            return (ClaudeVerifiedProfiles.Entry(fingerprint: credentials.fingerprint, profile: profile, verifiedAt: verifiedAt,
                                               expiresAt: expiry), success)
        }
        try validateRevision(login, revision)
        guard let entry else { throw ClaudeClientError.rateLimited }
        await profileCache.store(entry, for: login.key, at: clock())
        return entry
    }

    private func usage(_ login: ClaudeLogin, revision: ClaudeIdentityRevision,
                       profile entry: ClaudeVerifiedProfiles.Entry) async throws -> UsageRead? {
        let expected = revision.identity
        let verified = entry.profile.identity
        let ownerMatches = expected?.ownerKey == verified.ownerKey
        // On a mismatch this gate only covers a local fingerprint comparison, never a request.
        let scope = ownerMatches ? verified.cooldownKey : (expected?.cooldownKey ?? ClaudeCooldownOwner())
        let read = try await cooldown.perform(scope: scope, clock: clock) {
            let credentials = try await currentCredentials(login, revision: revision)
            guard entry.isFresh(at: clock()), entry.matches(credentials.fingerprint) else {
                return (nil as UsageRead?, nil)
            }
            guard ownerMatches, let expected else {
                throw ClaudeClientError.credentialOwnerMismatch(folder: login.customName)
            }
            let identity = ClaudeIdentity(email: verified.email, accountType: expected.accountType,
                                          workspace: expected.workspace, accountUuid: verified.accountUuid,
                                          organizationUuid: verified.organizationUuid)
            let response = try await request(credentials.requestHeaders)
            return (UsageRead(response: response, identity: identity, plan: entry.profile.plan ?? credentials.plan,
                              source: credentials.source), response)
        }
        try validateRevision(login, revision)
        return read
    }

    /// Reads one sign-in's plan limits.
    func readUsage(_ login: ClaudeLogin = .defaultLogin, now: Date = Date()) async throws -> UsageReport {
        let read = try await response(login)
        switch read.response.status {
        case 200:
            var report = try ClaudeUsage.report(from: read.response.data, plan: read.plan)
            report.account = read.identity.email
            report.accountUuid = read.identity.accountUuid
            report.calibrationOrganizationID = read.identity.organizationUuid
            report.accountType = read.identity.accountType
            report.workspace = read.identity.workspace
            report.observedAt = now
            report.applyPlanCorrection(UserOverrides.shared.plan(reported:email:))
            if let organization = read.identity.organizationUuid {
                report = DesktopPlanUsage.reconcile(report, with: desktopUsage(organization), now: now)
            }
            return report
        case 401: throw ClaudeClientError.loginExpired("\(read.source) sign-in was rejected", folder: login.customName)
        case 403: throw ClaudeClientError.forbidden
        case 429: throw ClaudeClientError.rateLimited
        default: throw ProviderError.requestFailed("Claude")
        }
    }

    private func validateRevision(_ login: ClaudeLogin, _ captured: ClaudeIdentityRevision) throws {
        let current = identityRevision(login)
        guard current != captured else { return }
        throw current.identity?.routingKey == captured.identity?.routingKey
            ? ClaudeClientError.profileChangedDuringRead : ClaudeClientError.accountChanged
    }

    fileprivate var effectiveRequestSpacing: TimeInterval {
        max(0, requestSpacing ?? (cooldown === ClaudeUsageCooldown.shared ? 1.25 : 0))
    }

    private static func usedNetworkOrAuthCheck(_ result: Result<UsageReport, Error>) -> Bool {
        guard case .failure(let error) = result, let claude = error as? ClaudeClientError else { return true }
        switch claude {
        case .notSignedIn, .rateLimitedUntil, .identityVerificationLimitedUntil:
            return false
        case .loginExpired(let detail, _, _):
            return detail.contains("was rejected")
        default:
            return true
        }
    }

    /// Read known accounts sequentially with pacing between distinct owners to avoid burst 429s,
    /// trying duplicate profiles for an owner in order when the first could not authenticate or verify ownership.
    static func readAll(_ logins: [ClaudeLogin], now: Date = Date(), client: ClaudeClient = ClaudeClient()) async -> [Result<UsageReport, Error>] {
        var groups: [[Int]] = []
        var declaredOwners: [String: Int] = [:]
        for index in logins.indices {
            let owner = logins[index].identity?.ownerKey
            if let owner, let group = declaredOwners[owner] { groups[group].append(index) }
            else {
                if let owner { declaredOwners[owner] = groups.count }
                groups.append([index])
            }
        }
        var results = [Result<UsageReport, Error>](repeating: .failure(ClaudeClientError.duplicateNotRead), count: logins.count)
        let spacing = client.effectiveRequestSpacing
        var shouldPaceNext = false
        for group in groups {
            if Task.isCancelled { break }
            if shouldPaceNext, spacing > 0 {
                let jitter = Double.random(in: 0...0.25)
                do { try await Task.sleep(nanoseconds: UInt64((spacing + jitter) * 1_000_000_000)) }
                catch { break }
            }
            var attemptedNetwork = false
            for index in group {
                if Task.isCancelled { break }
                do {
                    try Task.checkCancellation()
                    let report = try await client.readUsage(logins[index], now: now)
                    results[index] = .success(report)
                    attemptedNetwork = true
                    break
                } catch is CancellationError {
                    results[index] = .failure(CancellationError())
                    break
                } catch {
                    let result: Result<UsageReport, Error> = .failure(error)
                    results[index] = result
                    if Self.usedNetworkOrAuthCheck(result) { attemptedNetwork = true }
                    if (error as? ClaudeClientError)?.permitsDuplicateRead != true { break }
                }
            }
            if attemptedNetwork { shouldPaceNext = true }
        }
        return results
    }

    /// Keep the best available outcome per account, with skipped duplicates ranked last.
    /// A working custom folder wins over stale metadata or expired credentials in an earlier one.
    static func preferredReadings(_ logins: [ClaudeLogin], results: [Result<UsageReport, Error>])
        -> (logins: [ClaudeLogin], results: [Result<UsageReport, Error>]) {
        precondition(logins.count == results.count)
        var selected: [Int] = []
        var accounts: [String: Int] = [:]
        func priority(_ result: Result<UsageReport, Error>) -> Int {
            switch result {
            case .success: return 4
            case .failure(let error as ClaudeClientError):
                switch error {
                case .duplicateNotRead: return -1
                case .notSignedIn: return 0
                case .loginExpired: return 1
                case .credentialOwnerMismatch, .identityUnavailable, .credentialsChangedDuringRead: return 2
                default: return 3
                }
            case .failure: return 3
            }
        }
        for index in logins.indices {
            if let account = logins[index].identity?.routingKey, let position = accounts[account] {
                if priority(results[index]) > priority(results[selected[position]]) { selected[position] = index }
            } else {
                if let account = logins[index].identity?.routingKey { accounts[account] = selected.count }
                selected.append(index)
            }
        }
        return (selected.map { logins[$0] }, selected.map { results[$0] })
    }
}

enum ClaudeClientError: LocalizedError {
    /// `folder` names a custom Claude Code config folder (`.claude-work`); nil for the default one.
    case notSignedIn(folder: String? = nil, unverified: Bool = false)
    case loginExpired(String, folder: String? = nil, unverified: Bool = false)
    case forbidden
    case rateLimited
    case rateLimitedUntil(Date)
    case cooldownUnavailable
    case accountChanged
    case profileChangedDuringRead
    case duplicateNotRead
    case desktopNotLinked
    case credentialOwnerMismatch(folder: String?)
    case identityUnavailable
    case identityVerificationLimitedUntil(Date)
    case credentialsChangedDuringRead

    var needsSignIn: Bool {
        switch self { case .notSignedIn, .loginExpired: return true; default: return false }
    }

    var offersSignIn: Bool {
        if case .credentialOwnerMismatch = self { return true }
        return needsSignIn
    }

    var permitsDuplicateRead: Bool {
        switch self {
        case .credentialOwnerMismatch, .credentialsChangedDuringRead: return true
        default: return needsSignIn
        }
    }

    var ownershipUnverified: Bool {
        switch self {
        case .credentialOwnerMismatch, .identityUnavailable, .identityVerificationLimitedUntil, .credentialsChangedDuringRead:
            return true
        case .notSignedIn(_, let unverified), .loginExpired(_, _, let unverified):
            return unverified
        default: return false
        }
    }

    var invalidatesLiveIdentity: Bool {
        switch self {
        case .accountChanged, .desktopNotLinked: return true
        default: return ownershipUnverified
        }
    }

    var errorDescription: String? {
        switch self {
        case .notSignedIn(let folder, _):
            if let folder { return "Not signed in to Claude Code in \(folder). Run `claude auth login` with CLAUDE_CONFIG_DIR set to that folder." }
            return "Sign in to Claude Code with your Claude account to read plan usage."
        case .loginExpired(let detail, let folder, _):
            if let folder { return "Claude sign-in in \(folder) expired (\(detail)). Sign in again, or run `claude auth login` with CLAUDE_CONFIG_DIR set to that folder." }
            return "Claude sign-in expired (\(detail)). Run `claude auth login` in Terminal to sign in again."
        case .forbidden: return "This Claude sign-in cannot read plan usage. Sign in to Claude Code with a Claude subscription."
        case .rateLimited: return "Claude is limiting usage reads. Meter will try again later."
        case .rateLimitedUntil(let date), .identityVerificationLimitedUntil(let date):
            return Self.retryMessage(until: date, now: Date())
        case .cooldownUnavailable: return "Could not coordinate Claude usage reads. Try again later."
        case .accountChanged: return "Claude account changed while reading usage. Reading the selected account again."
        case .profileChangedDuringRead: return "Claude Code changed the sign-in during the usage read."
        case .duplicateNotRead: return "Another Claude Code profile was used for this account."
        case .desktopNotLinked: return "Claude Desktop's selected account needs a matching Claude Code sign-in to read usage."
        case .credentialOwnerMismatch(let folder):
            if let folder {
                return "Claude Code in \(folder) needs a matching sign-in. Run `claude auth login` with CLAUDE_CONFIG_DIR set to that folder and choose the intended account and organization."
            }
            return "Claude Code needs a matching sign-in. Run `claude auth login` in Terminal and choose the intended account and organization."
        case .identityUnavailable: return "Could not verify which account and organization own this Claude Code sign-in. Meter will try again later."
        case .credentialsChangedDuringRead: return "Claude Code changed the sign-in credentials during verification. Meter will try again later."
        }
    }

    /// "18:59" today, else "30 Oct, 18:59": the panel's short reset style, date only when it is not today.
    static func retryMessage(until date: Date, now: Date, calendar: Calendar = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_GB")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = calendar.isDate(date, inSameDayAs: now) ? "HH:mm" : "d MMM, HH:mm"
        return "Claude is limiting usage reads. Meter will retry after \(formatter.string(from: date))."
    }
}

/// Hashes only ownership metadata, never credentials. Missing identifiers match conservatively;
/// two known different accounts or organizations retain independent cooldowns.
struct ClaudeCooldownOwner: Codable, Equatable {
    var account: String? = nil
    var email: String? = nil
    var organization: String? = nil

    init(email: String? = nil, account: String? = nil, organization: String? = nil) {
        func hash(_ text: String?) -> String? {
            guard let value = text?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !value.isEmpty else { return nil }
            return SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        self.account = hash(account); self.email = hash(email); self.organization = hash(organization)
    }
    func matches(_ other: Self) -> Bool {
        if let organization, let theirs = other.organization, organization != theirs { return false }
        if let account, let theirs = other.account { return account == theirs }
        // A UUID on only one side cannot disprove a renamed email alias.
        if account != nil || other.account != nil { return true }
        if let email, let theirs = other.email { return email == theirs }
        return true
    }
    func provesSame(_ other: Self) -> Bool {
        if let account, account == other.account { return organization == other.organization }
        return self == other
    }
}

/// Every process uses a short-held metadata registry lock. A separate OS lock proves each
/// reservation's liveness, so unrelated accounts remain concurrent during credentials/network I/O.
actor ClaudeUsageCooldown {
    static let shared = ClaudeUsageCooldown(directory: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)
        .first!.appendingPathComponent("AI Meter/claude-usage-cooldowns-v1", isDirectory: true))
    private let directory: URL?
    private let writeRegistry: ((Data, URL) throws -> Void)?
    private var memory = ClaudeCooldownRegistry()
    private var unsaved: [ClaudeCooldownRegistry.Entry] = []
    init(directory: URL? = nil, writeRegistry: ((Data, URL) throws -> Void)? = nil) {
        self.directory = directory; self.writeRegistry = writeRegistry
    }

    func perform<T>(scope: ClaudeCooldownOwner, clock: @escaping () -> Date,
                    operation: () async throws -> (T, ProviderHTTP.Response?)) async throws -> T {
        let lease = try directory.map { try ClaudeCooldownLease(directory: $0) }
        defer { lease?.close() }
        let id = lease?.id ?? UUID().uuidString
        let started = ProcessInfo.processInfo.systemUptime
        while !(try await reserve(scope, id: id, clock: clock)) {
            guard ProcessInfo.processInfo.systemUptime - started < 90 else { throw ClaudeClientError.cooldownUnavailable }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let result: (T, ProviderHTTP.Response?)
        do { try Task.checkCancellation(); result = try await operation() }
        catch {
            // Cleanup must run even when the request task is cancelled, so it cannot strand a lease.
            _ = try? await finish(scope, id: id, response: nil, clock: clock)
            throw error
        }
        let until = try await finish(scope, id: id, response: result.1, clock: clock)
        try Task.checkCancellation()
        if let until { throw ClaudeClientError.rateLimitedUntil(until) }
        return result.0
    }

    private func reserve(_ owner: ClaudeCooldownOwner, id: String, clock: () -> Date) async throws -> Bool {
        try Task.checkCancellation()
        return try await change(clock: clock) { registry in
            if let until = registry.unknownUntil, until > clock() { throw ClaudeClientError.rateLimitedUntil(until) }
            registry.recover(directory: directory, now: clock())
            let relevant = (registry.entries + memory.entries + unsaved).filter { $0.owner.matches(owner) }
            if let until = relevant.map(\.until).filter({ $0 > clock() }).max() { throw ClaudeClientError.rateLimitedUntil(until) }
            if registry.pending.contains(where: { $0.owner.matches(owner) }) { return false }
            guard registry.pending.count < 128, registry.entries.count < 256 else { throw ClaudeClientError.cooldownUnavailable }
            registry.pending.append(.init(id: id, owner: owner, started: clock()))
            return true
        }
    }

    private func finish(_ owner: ClaudeCooldownOwner, id: String, response: ProviderHTTP.Response?,
                        clock: @escaping () -> Date) async throws -> Date? {
        try await Task.detached { try await self.complete(owner, id: id, response: response, clock: clock) }.value
    }

    @discardableResult private func complete(_ owner: ClaudeCooldownOwner, id: String,
        response: ProviderHTTP.Response?, clock: () -> Date) async throws -> Date? {
        var entry: ClaudeCooldownRegistry.Entry?
        if response?.status == 429 {
            let failures = min(5, (memory.entries.filter { $0.owner.matches(owner) }.map(\.failures).max() ?? 0) + 1)
            let now = clock()
            let delay = Self.retryDelay(response?.retryAfter, serverDate: response?.serverDate, now: now)
                ?? min(3_600, 300 * pow(2, Double(failures - 1)))
            entry = .init(owner: owner, until: now.addingTimeInterval(delay), failures: failures)
            memory.entries.removeAll { $0.owner == owner }; memory.entries.append(entry!)
            unsaved.removeAll { $0.owner == owner }; unsaved.append(entry!)
        }
        let until = try await change(clock: clock) { registry in
            registry.pending.removeAll { $0.id == id }
            if let entry { registry.entries.removeAll { $0.owner == owner }; registry.entries.append(entry) }
            if response?.status == 200 {
                registry.entries.removeAll { owner.provesSame($0.owner) }
                memory.entries.removeAll { owner.provesSame($0.owner) }
            }
            return entry?.until
        }
        if let entry { unsaved.removeAll { $0 == entry } }
        return until
    }

    /// Disk writes precede requests. A failed completion retains both the durable reservation and
    /// the strongest local deadline; another process recovers an abandoned reservation conservatively.
    private func change<T>(clock: () -> Date, operation: (inout ClaudeCooldownRegistry) throws -> T) async throws -> T {
        if let directory {
            let file = try await ClaudeCooldownRegistryFile(directory: directory).lock()
            defer { file.close() }
            var registry = try file.read(now: clock())
            let original = registry
            let result = try operation(&registry)
            if registry != original { try file.write(registry, writer: writeRegistry) }
            memory.entries = registry.entries
            return result
        }
        var registry = memory
        let result = try operation(&registry)
        memory = registry
        return result
    }

    static let maximumRetryDelay: TimeInterval = 86_400

    /// Integer seconds or an HTTP date; server Date handles clock skew. Invalid/past dates back off.
    static func retryDelay(_ value: String?, serverDate: String?, now: Date) -> TimeInterval? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        if value.utf8.allSatisfy({ (48...57).contains($0) }), let seconds = Double(value),
           seconds.isFinite { return min(seconds, maximumRetryDelay) }
        guard let date = httpDate(value) else { return nil }
        let delay = date.timeIntervalSince(serverDate.flatMap(httpDate) ?? now)
        return delay > 0 ? min(delay, maximumRetryDelay) : nil
    }
    private static func httpDate(_ value: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.isLenient = false
        for format in ["EEE, dd MMM yyyy HH:mm:ss 'GMT'", "EEEE, dd-MMM-yy HH:mm:ss 'GMT'", "EEE MMM d HH:mm:ss yyyy"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: value) { return date }
        }
        return nil
    }
}

private struct ClaudeCooldownRegistry: Codable, Equatable {
    struct Entry: Codable, Equatable { let owner: ClaudeCooldownOwner; let until: Date; let failures: Int }
    struct Pending: Codable, Equatable { let id: String; let owner: ClaudeCooldownOwner; let started: Date }
    var entries: [Entry] = []
    var pending: [Pending] = []
    var unknownUntil: Date? = nil

    mutating func recover(directory: URL?, now: Date) {
        guard let directory else { return }
        let abandoned = pending.filter { !ClaudeCooldownLease.alive($0.id, directory: directory) }
        for item in abandoned {
            let until = item.started.addingTimeInterval(3_600)
            if until > now { entries.append(.init(owner: item.owner, until: until, failures: 5)) }
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(item.id + ".lease"))
        }
        pending.removeAll { item in abandoned.contains { $0.id == item.id } }
        // Old fallback history may expire; active server deadlines are always retained.
        entries.removeAll { $0.until.addingTimeInterval(7 * 86_400) < now }
    }
}

private final class ClaudeCooldownLease {
    let id = UUID().uuidString
    private let url: URL
    private let descriptor: Int32
    private var closed = false
    init(directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        url = directory.appendingPathComponent(id + ".lease")
        descriptor = Darwin.open(url.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0, flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            if descriptor >= 0 { Darwin.close(descriptor) }
            throw ClaudeClientError.cooldownUnavailable
        }
    }
    static func alive(_ id: String, directory: URL) -> Bool {
        guard UUID(uuidString: id) != nil else { return true }
        let descriptor = Darwin.open(directory.appendingPathComponent(id + ".lease").path, O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { return errno != ENOENT }
        defer { Darwin.close(descriptor) }
        if flock(descriptor, LOCK_EX | LOCK_NB) == 0 { flock(descriptor, LOCK_UN); return false }
        return true
    }
    func close() {
        guard !closed else { return }
        closed = true
        flock(descriptor, LOCK_UN); Darwin.close(descriptor)
        try? FileManager.default.removeItem(at: url)
    }
    deinit { close() }
}

/// The registry lock is held only for bounded local reads/writes, never during provider requests.
private final class ClaudeCooldownRegistryFile {
    private var closed = false
    private let descriptor: Int32
    private let url: URL
    init(directory: URL) throws {
        url = directory.appendingPathComponent("registry.json")
        descriptor = Darwin.open(directory.appendingPathComponent("registry.lock").path,
                                 O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        var info = stat()
        guard descriptor >= 0, fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_nlink == 1 else {
            if descriptor >= 0 { Darwin.close(descriptor) }
            throw ClaudeClientError.cooldownUnavailable
        }
    }
    func lock() async throws -> ClaudeCooldownRegistryFile {
        let started = ProcessInfo.processInfo.systemUptime
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK, ProcessInfo.processInfo.systemUptime - started < 2 else { throw ClaudeClientError.cooldownUnavailable }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try Task.checkCancellation()
        return self
    }
    func read(now: Date) throws -> ClaudeCooldownRegistry {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return .init() }
            throw ClaudeClientError.cooldownUnavailable
        }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_size <= 262_144 else { throw ClaudeClientError.cooldownUnavailable }
        let data = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).readToEnd() ?? Data()
        if let registry = try? JSONDecoder().decode(ClaudeCooldownRegistry.self, from: data),
           registry.entries.count <= 256, registry.pending.count <= 128,
           registry.entries.allSatisfy({ $0.until.timeIntervalSince1970.isFinite && (1...5).contains($0.failures) }),
           registry.pending.allSatisfy({ UUID(uuidString: $0.id) != nil && $0.started.timeIntervalSince1970.isFinite }),
           registry.unknownUntil?.timeIntervalSince1970.isFinite != false {
            return registry
        }
        // Interrupted/empty metadata is unknown, never a cleared cooldown. Its one-hour recovery
        // uses file time, so repeated reads cannot keep extending the fallback indefinitely.
        let modified = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec))
        return ClaudeCooldownRegistry(unknownUntil: modified.addingTimeInterval(3_600))
    }
    func write(_ registry: ClaudeCooldownRegistry, writer: ((Data, URL) throws -> Void)?) throws {
        let data = try JSONEncoder().encode(registry)
        if let writer { try writer(data, url) } else { try data.write(to: url, options: .atomic) }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.synchronize()
    }
    func close() {
        guard !closed else { return }
        closed = true
        flock(descriptor, LOCK_UN); Darwin.close(descriptor)
    }
    deinit { close() }
}

struct ClaudeCredentials {
    let accessToken: String
    let expiresAt: Date?
    let plan: String?
    /// Where the sign-in was found, for diagnostics: "File" or "Keychain".
    var source = "Saved"

    var fingerprint: SHA256.Digest { SHA256.hash(data: Data(accessToken.utf8)) }
    var requestHeaders: [String: String] {
        ["Authorization": "Bearer \(accessToken)", "anthropic-beta": "oauth-2025-04-20", "Accept": "application/json"]
    }

    static var configDirectory: URL { ClaudeLogin.defaultLogin.directory }

    init?(data: Data) {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let oauth = root["claudeAiOauth"] as? [String: Any],
              let token = oauth["accessToken"] as? String, !token.isEmpty else { return nil }
        accessToken = token
        expiresAt = parseTimestamp(oauth["expiresAt"]).map { Date(timeIntervalSince1970: $0) }
        plan = Self.planLabel(subscription: oauth["subscriptionType"] as? String,
                              tier: oauth["rateLimitTier"] as? String)
    }

    static func planLabel(subscription: String?, tier: String?) -> String? {
        let tier = tier?.lowercased() ?? ""
        if tier.contains("max_20x") { return "Max 20x" }
        if tier.contains("max_5x") { return "Max 5x" }
        guard let subscription = subscription?.lowercased(), !subscription.isEmpty else { return nil }
        return subscription.prefix(1).uppercased() + subscription.dropFirst()
    }

    /// The signed-in account's email from Claude Code's config (`~/.claude.json` → oauthAccount),
    /// used only to tell accounts apart.
    static func identity(from data: Data) -> ClaudeIdentity? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let account = root["oauthAccount"] as? [String: Any],
              let email = account["emailAddress"] as? String, !email.isEmpty else { return nil }
        return ClaudeIdentity(email: email, accountType: account["organizationType"] as? String,
                              workspace: account["organizationName"] as? String, accountUuid: account["accountUuid"] as? String,
                              organizationUuid: account["organizationUuid"] as? String)
    }

    static func accountEmail() -> String? { ClaudeLogin.defaultLogin.readIdentity()?.email }

    /// Claude Code keeps the same JSON in the folder's `.credentials.json` or, on macOS, the login
    /// keychain. Both are checked and the sign-in that expires last wins, so a stale copy never hides a fresh one.
    static func load(_ login: ClaudeLogin) async throws -> ClaudeCredentials {
        var candidates: [ClaudeCredentials] = []
        if let data = try? Data(contentsOf: login.credentialsFile), var credentials = ClaudeCredentials(data: data) {
            credentials.source = "File"
            candidates.append(credentials)
        }
        // macOS may ask once to allow access; a generous timeout leaves time to answer.
        let result = try? await ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/security"),
            ["find-generic-password", "-s", login.keychainService, "-w"], timeout: 60)
        if let result, result.status == 0, var credentials = ClaudeCredentials(data: result.output) {
            credentials.source = "Keychain"
            candidates.append(credentials)
        }
        guard let best = newest(candidates) else { throw ClaudeClientError.notSignedIn(folder: login.customName) }
        return best
    }

    static func newest(_ candidates: [ClaudeCredentials]) -> ClaudeCredentials? {
        candidates.max { ($0.expiresAt ?? .distantFuture) < ($1.expiresAt ?? .distantFuture) }
    }
}

/// Who a sign-in belongs to, from Claude Code's config (`oauthAccount`): used only to tell
/// accounts apart and to find the one Claude Desktop uses.
struct ClaudeIdentity: Equatable {
    let email: String
    var accountType: String? = nil
    var workspace: String? = nil
    var accountUuid: String? = nil
    var organizationUuid: String? = nil

    var accountId: String { CachedAccount.identity(email: email, accountType: accountType, workspace: workspace) }
    /// Runtime cooldown ownership excludes mutable account/workspace display labels.
    var cooldownKey: ClaudeCooldownOwner { ClaudeCooldownOwner(email: email, account: accountUuid, organization: organizationUuid) }
    /// Discovery must not collapse distinct Desktop accounts with identical display metadata.
    var selectionKey: String { quotaOwner.selectionKey }
    /// Strong identifiers for grouping or comparison. Local metadata only declares these IDs.
    var ownerKey: String? { ClaudeQuotaOwner.ownerKey(account: accountUuid, organization: organizationUuid) }
    var quotaOwner: ClaudeQuotaOwner {
        ClaudeQuotaOwner(email: email, accountId: accountId, accountUuid: accountUuid, organizationUuid: organizationUuid)
    }
    var routingKey: String { ownerKey ?? selectionKey }
}

/// Server-owned account and organization identifiers for the bearer that made the request.
struct ClaudeOAuthProfile {
    let identity: ClaudeIdentity
    let plan: String?

    init(identity: ClaudeIdentity, plan: String?) {
        self.identity = identity
        self.plan = plan
    }

    init?(data: Data) {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let account = root["account"] as? [String: Any],
              let organization = root["organization"] as? [String: Any],
              let accountID = Self.text(account["uuid"], maxBytes: 128),
              let email = Self.text(account["email"], maxBytes: 320), email.contains("@"),
              let organizationID = Self.text(organization["uuid"], maxBytes: 128) else { return nil }
        identity = ClaudeIdentity(email: email, accountUuid: accountID, organizationUuid: organizationID)
        plan = Self.text(organization["plan_display_name"], maxBytes: 80)
    }

    private static func text(_ field: Any?, maxBytes: Int) -> String? {
        guard let value = field as? String, value.utf8.count <= maxBytes,
              !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// A folder locates a potential cache entry. Only a matching bearer fingerprint authorizes its use.
actor ClaudeVerifiedProfiles {
    #if METER_TESTS
    /// Test builds never read or write the user's real cache.
    static let shared = ClaudeVerifiedProfiles(directory: nil, profileTTL: 6 * 3_600)
    #else
    static let shared = ClaudeVerifiedProfiles(directory: LocalLogScanner.defaultCacheURL, profileTTL: 6 * 3_600)
    #endif

    struct Entry {
        let fingerprintData: Data
        let profile: ClaudeOAuthProfile
        let verifiedAt: Date
        let expiresAt: Date

        init(fingerprint: SHA256.Digest, profile: ClaudeOAuthProfile, verifiedAt: Date, expiresAt: Date) {
            self.fingerprintData = Data(fingerprint)
            self.profile = profile
            self.verifiedAt = verifiedAt
            self.expiresAt = expiresAt
        }

        fileprivate init(fingerprintData: Data, profile: ClaudeOAuthProfile, verifiedAt: Date, expiresAt: Date) {
            self.fingerprintData = fingerprintData
            self.profile = profile
            self.verifiedAt = verifiedAt
            self.expiresAt = expiresAt
        }

        func matches(_ digest: SHA256.Digest) -> Bool {
            fingerprintData == Data(digest)
        }

        func isFresh(at now: Date) -> Bool { verifiedAt <= now && now < expiresAt }
    }

    private struct PersistedEntry: Codable {
        let fingerprint: Data
        let email: String
        let accountUuid: String
        let organizationUuid: String
        let plan: String?
        let verifiedAt: Date
        let expiresAt: Date
    }

    let profileTTL: TimeInterval
    private let fileURL: URL?
    private var entries: [String: Entry] = [:]

    init(directory: URL? = nil, profileTTL: TimeInterval = 1_800) {
        self.profileTTL = profileTTL
        self.fileURL = directory?.appendingPathComponent("claude-verified-profiles.v1.plist")
        self.entries = Self.load(from: self.fileURL, profileTTL: profileTTL)
    }

    func entry(for key: String, at now: Date) -> Entry? {
        guard let entry = entries[key], entry.isFresh(at: now) else {
            if entries.removeValue(forKey: key) != nil { save() }
            return nil
        }
        return entry
    }

    func store(_ entry: Entry, for key: String, at now: Date) {
        entries = entries.filter { $0.value.isFresh(at: now) }
        if entries[key] == nil, entries.count >= 64,
           let oldest = entries.min(by: { $0.value.expiresAt < $1.value.expiresAt }) {
            entries.removeValue(forKey: oldest.key)
        }
        entries[key] = entry
        save()
    }

    private static func load(from url: URL?, profileTTL: TimeInterval) -> [String: Entry] {
        guard let url else { return [:] }
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return [:] }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_size <= 262_144,
              let data = try? FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: 262_145),
              data.count <= 262_144,
              let decoded = try? PropertyListDecoder().decode([String: PersistedEntry].self, from: data) else {
            return [:]
        }
        var loaded: [String: Entry] = [:]
        for (key, row) in decoded where row.fingerprint.count == 32 && !row.email.isEmpty && !row.accountUuid.isEmpty && !row.organizationUuid.isEmpty {
            let identity = ClaudeIdentity(email: row.email, accountUuid: row.accountUuid, organizationUuid: row.organizationUuid)
            // A stored expiry never outlives the attestation lifetime this build grants.
            let expiresAt = min(row.expiresAt, row.verifiedAt.addingTimeInterval(profileTTL))
            loaded[key] = Entry(fingerprintData: row.fingerprint,
                                profile: ClaudeOAuthProfile(identity: identity, plan: row.plan),
                                verifiedAt: row.verifiedAt, expiresAt: expiresAt)
        }
        return loaded
    }

    private func save() {
        guard let url = fileURL else { return }
        let payload = entries.mapValues {
            PersistedEntry(fingerprint: $0.fingerprintData,
                           email: $0.profile.identity.email,
                           accountUuid: $0.profile.identity.accountUuid ?? "",
                           organizationUuid: $0.profile.identity.organizationUuid ?? "",
                           plan: $0.profile.plan,
                           verifiedAt: $0.verifiedAt,
                           expiresAt: $0.expiresAt)
        }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        guard let data = try? encoder.encode(payload) else { return }
        _ = PrivateFile.write(data, to: url)
    }
}

/// One Claude Code sign-in: a config folder whose credentials are in its `.credentials.json` or the
/// login Keychain. `configDir` is the exact `CLAUDE_CONFIG_DIR` string Claude Code sees for the
/// folder (nil for `~/.claude`), so renewals and the Keychain item name use the same bytes.
struct ClaudeLogin: Equatable {
    let directory: URL
    let configDir: String?
    /// Who the sign-in belongs to, read once at discovery; nil before the first sign-in.
    var identity: ClaudeIdentity? = nil

    /// Claude Code runs with `CLAUDE_CONFIG_DIR` set, which also moves its `.claude.json` into the
    /// folder. False only for `~/.claude`, whose config is `~/.claude.json`.
    var custom: Bool { configDir != nil }
    /// The folder's name (`.claude-work`), which tells sign-ins apart.
    var name: String { directory.lastPathComponent }
    /// The folder's name for messages about a custom folder; nil for the default one.
    var customName: String? { custom ? name : nil }
    /// The folder's full path, without a trailing slash.
    var key: String { directory.standardizedFileURL.path }
    var credentialsFile: URL { directory.appendingPathComponent(".credentials.json") }
    var configFile: URL {
        custom ? directory.appendingPathComponent(".claude.json")
            : FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude.json")
    }

    /// Claude Code's Keychain item: `Claude Code-credentials`, or with `CLAUDE_CONFIG_DIR` set, that
    /// name plus the first 8 hex digits of the SHA-256 of the NFC-normalized folder string.
    var keychainService: String {
        guard let configDir else { return "Claude Code-credentials" }
        let digest = SHA256.hash(data: Data(configDir.precomposedStringWithCanonicalMapping.utf8))
        return "Claude Code-credentials-" + digest.prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    func readIdentity() -> ClaudeIdentity? {
        ClaudeMetadataCache.identityRevision(at: configFile).identity
    }

    func identityRevision() -> ClaudeIdentityRevision {
        ClaudeMetadataCache.identityRevision(at: configFile)
    }

    func readingIdentity() -> ClaudeLogin {
        var login = self
        login.identity = readIdentity()
        return login
    }

    fileprivate func readingIdentityAndRevision() -> (login: ClaudeLogin, revision: ClaudeIdentityRevision) {
        let revision = identityRevision()
        var login = self
        login.identity = revision.identity
        return (login, revision)
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.key == rhs.key && lhs.configDir == rhs.configDir }

    /// The folder Claude Code uses without options: `CLAUDE_CONFIG_DIR`, else `~/.claude`.
    static var defaultLogin: ClaudeLogin {
        if let custom = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"], !custom.isEmpty {
            return ClaudeLogin(directory: URL(fileURLWithPath: custom), configDir: custom)
        }
        return ClaudeLogin(directory: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude"), configDir: nil)
    }

    /// Claude Code sign-ins on this Mac, the default first: `~/.claude` and `~/.claude-*` folders
    /// with a sign-in, then folders from the `claudeConfigDirs` preference. A default folder with
    /// no sign-in at all (no saved file, no Keychain item) drops out when others exist.
    static func discover(preferences: UserDefaults = .standard) async -> [ClaudeLogin] {
        var logins = listed(preferences: preferences)
        if logins.count > 1, !FileManager.default.fileExists(atPath: logins[0].credentialsFile.path) {
            // The item's presence only; the secret itself (`-w`) is read when the sign-in is used.
            let result = try? await ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/security"),
                ["find-generic-password", "-s", logins[0].keychainService], timeout: 60)
            if result?.status != 0 { logins.removeFirst() }
        }
        return logins
    }

    /// `discover` without its Keychain check, so the default folder always stays first.
    static func listed(preferences: UserDefaults = .standard) -> [ClaudeLogin] {
        listedWithRevisions(preferences: preferences).map(\.login)
    }

    fileprivate static func listedWithRevisions(preferences: UserDefaults = .standard)
        -> [(login: ClaudeLogin, revision: ClaudeIdentityRevision)] {
        let manager = FileManager.default
        let home = manager.homeDirectoryForCurrentUser
        var folders = ((try? manager.contentsOfDirectory(atPath: home.path)) ?? [])
            .filter { $0.lowercased() == ".claude" || $0.lowercased().hasPrefix(".claude-") }.sorted()
            .map { home.appendingPathComponent($0) }
        folders += (preferences.array(forKey: "claudeConfigDirs") as? [String] ?? []).compactMap(folderURL)
        return candidatesWithRevisions(defaultLogin: defaultLogin, folders: folders, homeDefault: home.appendingPathComponent(".claude"))
    }

    /// Keeps every distinct folder with saved credentials or account metadata. Matching metadata
    /// does not prove that the earlier folder has usable credentials; account rows are deduplicated
    /// by the best read outcome. The default stays until `discover` checks its Keychain too.
    static func candidates(defaultLogin: ClaudeLogin, folders: [URL], homeDefault: URL) -> [ClaudeLogin] {
        candidatesWithRevisions(defaultLogin: defaultLogin, folders: folders, homeDefault: homeDefault).map(\.login)
    }

    fileprivate static func candidatesWithRevisions(defaultLogin: ClaudeLogin, folders: [URL], homeDefault: URL)
        -> [(login: ClaudeLogin, revision: ClaudeIdentityRevision)] {
        var list = [defaultLogin.readingIdentityAndRevision()]
        for folder in folders where !list.contains(where: { sameFolder($0.login.directory, folder) }) {
            let custom = !sameFolder(folder, homeDefault)
            let candidate = ClaudeLogin(directory: folder, configDir: custom ? folder.standardizedFileURL.path : nil)
                .readingIdentityAndRevision()
            guard FileManager.default.fileExists(atPath: candidate.login.credentialsFile.path) || candidate.login.identity != nil else { continue }
            list.append(candidate)
        }
        return list
    }

    static func sameFolder(_ a: URL, _ b: URL) -> Bool {
        a.standardizedFileURL.path.lowercased() == b.standardizedFileURL.path.lowercased()
    }

    /// A folder named in settings: whitespace trimmed, `~` expanded.
    static func folderURL(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath)
    }

    /// The account Claude Desktop last signed in with: the plain `lastKnownAccountUuid` value in
    /// `~/Library/Application Support/Claude/config.json`. Only that key is decoded; Desktop's own
    /// sign-in (its token cache, cookies and Keychain items) is never read.
    static func desktopAccount(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> String? {
        ClaudeMetadataCache.desktopAccount(at: home.appendingPathComponent("Library/Application Support/Claude/config.json"))
    }

    static func desktopAccount(from data: Data) -> String? {
        struct DesktopConfig: Decodable { let lastKnownAccountUuid: String? }
        let uuid = (try? JSONDecoder().decode(DesktopConfig.self, from: data))?.lastKnownAccountUuid?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return uuid?.isEmpty == false ? uuid : nil
    }

    /// Desktop selects only a matching account. Without Desktop metadata use the pinned folder,
    /// else the default. Desktop names only an account, so when one account has
    /// sign-ins for two organizations the first listed wins.
    static func headline(_ logins: [ClaudeLogin], desktop: String?, pinned: String?,
                         pinnedIdentity: ClaudeIdentity? = nil) -> (index: Int?, basis: String) {
        if let desktop, let index = logins.firstIndex(where: { $0.identity?.accountUuid?.caseInsensitiveCompare(desktop) == .orderedSame }) {
            return (index, "Follows Claude Desktop's account")
        }
        if desktop != nil { return (nil, "Follows Claude Desktop's account · Usage sign-in needed") }
        if let pinned = pinned.flatMap(folderURL), let index = logins.firstIndex(where: { sameFolder($0.directory, pinned) }) {
            return (index, "Pinned in settings")
        }
        if let key = pinnedIdentity?.routingKey, let index = logins.firstIndex(where: { $0.identity?.routingKey == key }) {
            return (index, "Pinned account · using another Claude Code sign-in")
        }
        return (logins.isEmpty ? nil : 0, "Default Claude Code sign-in")
    }
}

/// Stat-keyed cache for non-secret identity metadata (`ClaudeIdentity?` and Desktop's
/// `lastKnownAccountUuid`). Never caches tokens, cookies, or credential contents.
private enum ClaudeMetadataCache {
    struct Stamp: Equatable {
        let modified: Date?
        let size: UInt64?
        let file: UInt64?
        let targetInode: UInt64
        let targetSize: Int64
        let mtimeSec: Int64
        let mtimeNsec: Int64
        let ctimeSec: Int64
        let ctimeNsec: Int64
    }

    private static let maxEntries = 64
    private static let lock = NSLock()
    private static var identityOrder: [String] = []
    private static var identities: [String: (stamp: Stamp, revision: ClaudeIdentityRevision)] = [:]
    private static var desktopOrder: [String] = []
    private static var desktopAccounts: [String: (stamp: Stamp, uuid: String?)] = [:]

    private static func stamp(atPath path: String) -> Stamp? {
        var info = stat()
        guard fstatat(AT_FDCWD, path, &info, 0) == 0,
              let attributes = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        return Stamp(
            modified: attributes[.modificationDate] as? Date,
            size: attributes[.size] as? UInt64,
            file: attributes[.systemFileNumber] as? UInt64,
            targetInode: UInt64(info.st_ino),
            targetSize: Int64(info.st_size),
            mtimeSec: Int64(info.st_mtimespec.tv_sec),
            mtimeNsec: Int64(info.st_mtimespec.tv_nsec),
            ctimeSec: Int64(info.st_ctimespec.tv_sec),
            ctimeNsec: Int64(info.st_ctimespec.tv_nsec)
        )
    }

    static func identityRevision(at url: URL) -> ClaudeIdentityRevision {
        let path = url.path
        guard let before = stamp(atPath: path) else {
            lock.lock()
            if identities.removeValue(forKey: path) != nil { identityOrder.removeAll { $0 == path } }
            lock.unlock()
            let attributes = try? FileManager.default.attributesOfItem(atPath: path)
            let identity = (try? Data(contentsOf: url)).flatMap(ClaudeCredentials.identity(from:))
            return ClaudeIdentityRevision(identity: identity, modified: attributes?[.modificationDate] as? Date,
                                          size: attributes?[.size] as? UInt64, file: attributes?[.systemFileNumber] as? UInt64)
        }
        lock.lock()
        if let cached = identities[path], cached.stamp == before {
            lock.unlock()
            return cached.revision
        }
        lock.unlock()

        let identity = (try? Data(contentsOf: url)).flatMap(ClaudeCredentials.identity(from:))
        let after = stamp(atPath: path)
        let effective = after ?? before
        let revision = ClaudeIdentityRevision(identity: identity, modified: effective.modified,
                                              size: effective.size, file: effective.file)
        if let after, after == before {
            lock.lock()
            if identities[path] == nil {
                if identities.count >= maxEntries, let evicted = identityOrder.first {
                    identityOrder.removeFirst()
                    identities.removeValue(forKey: evicted)
                }
                identityOrder.append(path)
            }
            identities[path] = (before, revision)
            lock.unlock()
        }
        return revision
    }

    static func desktopAccount(at url: URL) -> String? {
        let path = url.path
        guard let before = stamp(atPath: path) else {
            lock.lock()
            if desktopAccounts.removeValue(forKey: path) != nil { desktopOrder.removeAll { $0 == path } }
            lock.unlock()
            return (try? Data(contentsOf: url)).flatMap(ClaudeLogin.desktopAccount(from:))
        }
        lock.lock()
        if let cached = desktopAccounts[path], cached.stamp == before {
            lock.unlock()
            return cached.uuid
        }
        lock.unlock()

        let uuid = (try? Data(contentsOf: url)).flatMap(ClaudeLogin.desktopAccount(from:))
        let after = stamp(atPath: path)
        if let after, after == before {
            lock.lock()
            if desktopAccounts[path] == nil {
                if desktopAccounts.count >= maxEntries, let evicted = desktopOrder.first {
                    desktopOrder.removeFirst()
                    desktopAccounts.removeValue(forKey: evicted)
                }
                desktopOrder.append(path)
            }
            desktopAccounts[path] = (before, uuid)
            lock.unlock()
        }
        return uuid
    }
}

/// Only plain identity metadata and file revisions; no Desktop credentials or cookies.
struct ClaudeIdentityRevision: Equatable {
    let identity: ClaudeIdentity?
    let modified: Date?
    let size: UInt64?
    let file: UInt64?
}

struct ClaudeSelection: Equatable {
    struct CredentialFile: Equatable {
        let modified: Date?
        let size: UInt64?
        let file: UInt64?
    }
    struct Profile: Equatable {
        let key: String
        let revision: ClaudeIdentityRevision
        let hasCredentialsFile: Bool
        let credentialsModified: Date?
        var credentialsFile: CredentialFile? = nil
    }
    let desktop: String?
    let pinned: String?
    let profiles: [Profile]

    /// Polling reacts to account/profile selection; receipt validation still compares full revisions.
    func hasSameRouting(as other: Self) -> Bool {
        desktop == other.desktop && pinned == other.pinned && profiles.count == other.profiles.count
            && zip(profiles, other.profiles).allSatisfy { a, b in
                a.key == b.key && a.revision.identity?.routingKey == b.revision.identity?.routingKey
            }
    }

    static func capture(preferences: UserDefaults) -> Self {
        Self(desktop: ClaudeLogin.desktopAccount()?.lowercased(),
             pinned: preferences.string(forKey: "claudePrimaryConfigDir").flatMap(ClaudeLogin.folderURL)?.path,
             profiles: ClaudeLogin.listedWithRevisions(preferences: preferences).map { entry in
                let attrs = try? FileManager.default.attributesOfItem(atPath: entry.login.credentialsFile.path)
                let modified = attrs?[.modificationDate] as? Date
                return Profile(key: entry.login.key, revision: entry.revision,
                    hasCredentialsFile: attrs != nil, credentialsModified: modified,
                    credentialsFile: attrs.map { CredentialFile(modified: modified,
                        size: $0[.size] as? UInt64, file: $0[.systemFileNumber] as? UInt64) })
             })
    }

    func profile(_ login: ClaudeLogin) -> Profile? { profiles.first { $0.key == login.key } }
}

/// Keychain change detection requests item attributes only. A missing or unreadable item does
/// not prove a credential changed, and the observer never prompts for the password.
struct ClaudeKeychainRevision: Equatable {
    let created: Date?
    let modified: Date?

    static func read(_ login: ClaudeLogin) async -> Self? {
        await Task.detached(priority: .utility) {
            let context = LAContext()
            context.interactionNotAllowed = true
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: login.keychainService,
                kSecMatchLimit as String: kSecMatchLimitOne,
                kSecReturnAttributes as String: true,
                kSecUseAuthenticationContext as String: context
            ]
            var result: CFTypeRef?
            guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
                  let attrs = result as? [String: Any] else { return nil as Self? }
            let created = attrs[kSecAttrCreationDate as String] as? Date
            let modified = attrs[kSecAttrModificationDate as String] as? Date
            guard created != nil || modified != nil else { return nil }
            return Self(created: created, modified: modified)
        }.value
    }
}

struct ClaudeReadFailure: LocalizedError {
    let cause: Error
    let selected: ClaudeIdentity?
    let desktop: String?
    var ownershipUnverified = false

    var errorDescription: String? { (cause as? LocalizedError)?.errorDescription ?? "Could not read Claude usage. Try again shortly." }

    func invalidates(_ report: UsageReport?) -> Bool {
        guard let report else { return false }
        if ownershipUnverified || (cause as? ClaudeClientError)?.invalidatesLiveIdentity == true { return true }
        if let desktop, report.accountUuid?.caseInsensitiveCompare(desktop) != .orderedSame { return true }
        guard let selected else { return true }
        if let uuid = selected.accountUuid, report.accountUuid?.caseInsensitiveCompare(uuid) != .orderedSame { return true }
        if selected.ownerKey != nil, let organization = selected.organizationUuid,
           let reported = report.calibrationOrganizationID {
            return organization.caseInsensitiveCompare(reported) != .orderedSame
        }
        return report.account.map { _ in CachedAccount.identity(report) != selected.accountId } ?? true
    }
}

/// One Claude Code sign-in and its latest read. `headline` marks the one shown as the Claude
/// reading (menu bar, dock, card headline).
struct ClaudeLoginStatus: Identifiable {
    let login: ClaudeLogin
    let report: UsageReport?
    var error: String?
    let expired: Bool
    /// The sign-in needs attention in Claude Code's own sign-in flow.
    let offersSignIn: Bool
    let ownershipUnverified: Bool
    let readAt: Date
    let headline: Bool

    init(login: ClaudeLogin, result: Result<UsageReport, Error>, readAt: Date, headline: Bool,
         duplicateOwnershipFailure: Bool = false) {
        self.login = login
        self.readAt = (try? result.get())?.observedAt ?? readAt
        self.headline = headline
        switch result {
        case .success(let report):
            self.report = report
            error = nil
            expired = false
            offersSignIn = false
            ownershipUnverified = false
        case .failure(let failure):
            report = nil
            error = (failure as? LocalizedError)?.errorDescription ?? "Could not read Claude usage. Try again shortly."
            let issue = failure as? ClaudeClientError
            expired = issue?.needsSignIn == true
            offersSignIn = issue?.offersSignIn == true
            ownershipUnverified = duplicateOwnershipFailure || issue?.ownershipUnverified == true
        }
    }

    var id: String { login.key }
    var accountId: String? { report.flatMap(CachedAccount.identity) ?? login.identity?.accountId }

    /// A declared profile can identify its own sign-in action, even when the
    /// bearer is unavailable. It cannot lend quota to that profile.
    func matches(_ account: CachedAccount) -> Bool {
        if let report { return account.matches(report) }
        guard let identity = login.identity else { return false }
        if let expected = identity.ownerKey { return account.claudeOwnerKey == expected }
        guard account.claudeOwnerKey == nil else { return false }
        if let declared = identity.accountUuid, let saved = account.accountUuid,
           declared.caseInsensitiveCompare(saved) != .orderedSame { return false }
        return identity.accountId == account.displayIdentity
    }
}

extension AccountCache {
    func updateClaudeOwnership(_ statuses: [ClaudeLoginStatus]) {
        let updates: [ClaudeQuotaOwnershipUpdate] = statuses.compactMap { status in
            guard let identity = status.login.identity else { return nil }
            let outcome: ClaudeQuotaOwnershipUpdate.Outcome
            if let report = status.report, let uuid = report.accountUuid,
               let owner = ClaudeQuotaOwner.ownerKey(account: uuid, organization: report.calibrationOrganizationID) {
                outcome = .verified(accountUuid: uuid, ownerKey: owner)
            } else if status.ownershipUnverified {
                outcome = .unverified
            } else {
                return nil
            }
            return ClaudeQuotaOwnershipUpdate(folder: status.login.key, declared: identity.quotaOwner, outcome: outcome)
        }
        applyClaudeOwnershipUpdates(updates)
    }
}

/// Claude Code sign-ins on this Mac with their latest read, in memory only: nothing here is saved.
@MainActor
final class ClaudeLogins: ObservableObject {
    @Published private(set) var statuses: [ClaudeLoginStatus] = []
    /// Why the Claude reading shows the sign-in it does, when there are several.
    @Published private(set) var basis: String?
    /// Set while Claude Desktop's account has no Claude Code sign-in here: offers a one-time setup.
    @Published private(set) var desktopSetup: DesktopSetup?
    private let discover: () async -> [ClaudeLogin]
    private let readAll: ([ClaudeLogin]) async -> [Result<UsageReport, Error>]
    private let selection: () -> ClaudeSelection
    private var observedSelection: ClaudeSelection
    /// Full revision that owns the visible account rows.
    private(set) var publishedSelection: ClaudeSelection
    private let keychainRevision: (ClaudeLogin) async -> ClaudeKeychainRevision?
    private var authFailures: [String: AuthFailure] = [:]
    private var credentialRetries: Set<String> = []
    private var checkingCredentials = false

    private struct AuthFailure {
        let login: ClaudeLogin
        let profile: ClaudeSelection.Profile?
        let keychain: ClaudeKeychainRevision?

        func fileChanged(_ current: ClaudeSelection.Profile?) -> Bool {
            guard let current, current.hasCredentialsFile else { return false }
            return profile?.hasCredentialsFile != true || profile?.credentialsModified != current.credentialsModified
                || profile?.credentialsFile != current.credentialsFile
        }
    }

    init(preferences: UserDefaults = .standard,
         selection: (() -> ClaudeSelection)? = nil,
         discover: (() async -> [ClaudeLogin])? = nil,
         readAll: (([ClaudeLogin]) async -> [Result<UsageReport, Error>])? = nil,
         keychainRevision: ((ClaudeLogin) async -> ClaudeKeychainRevision?)? = nil) {
        let selection = selection ?? { ClaudeSelection.capture(preferences: preferences) }
        self.selection = selection
        let initialSelection = selection()
        observedSelection = initialSelection
        publishedSelection = initialSelection
        // An injected usage reader supplies its own metadata or leaves Keychain untouched.
        self.keychainRevision = keychainRevision ?? (readAll == nil ? ClaudeKeychainRevision.read : { _ in nil })
        self.discover = discover ?? { await ClaudeLogin.discover(preferences: preferences) }
        self.readAll = readAll ?? { await ClaudeClient.readAll($0) }
    }

    /// The sign-in shown as the Claude reading, once read.
    var headline: ClaudeLogin? { statuses.first { $0.headline }?.login }

    func contains(_ login: ClaudeLogin) -> Bool { statuses.contains { $0.login == login && $0.login.identity == login.identity } }
    var currentSelection: ClaudeSelection { selection() }

    /// Called by the existing UI clock. This never reads secrets or contacts a provider.
    func selectionChanged() -> Bool {
        let current = selection()
        guard !current.hasSameRouting(as: observedSelection) else { return false }
        observedSelection = current
        authFailures = [:]
        credentialRetries = []
        statuses = []
        basis = current.desktop == nil ? nil : "Follows Claude Desktop's account · Reading usage…"
        desktopSetup = nil
        return true
    }

    /// A previous missing, expired or mismatched sign-in gets one early retry when credential metadata changes.
    /// Unchanged credentials and repeat writes after that retry wait for the normal cadence.
    func retryChangedCredentials(ifEligible: () -> Bool, retry: () -> Void) async {
        guard ifEligible(), !checkingCredentials,
              authFailures.keys.contains(where: { !credentialRetries.contains($0) }) else { return }
        checkingCredentials = true
        defer { checkingCredentials = false }
        let current = selection()
        let captured = publishedSelection
        guard current.hasSameRouting(as: captured) else { return }
        var changed: Set<String> = []
        for (key, failure) in authFailures where !credentialRetries.contains(key) {
            if failure.fileChanged(current.profile(failure.login)) {
                changed.insert(key)
            } else if let keychain = await keychainRevision(failure.login), keychain != failure.keychain {
                changed.insert(key)
            }
        }
        guard !Task.isCancelled, !changed.isEmpty, publishedSelection == captured,
              selection() == current, ifEligible() else { return }
        credentialRetries.formUnion(changed)
        retry()
    }

    func allowCredentialRetry(for login: ClaudeLogin) { credentialRetries.remove(login.key) }

    /// All usage and accompanying login metadata publish together, after a final selection check.
    func readForPublication(peerReading: (String) -> UsageReport? = { _ in nil }) async throws -> ProviderRead {
        let captured = selection()
        let candidates = await discover()
        try validate(captured)
        // A login can complete during a failing read. Keep the metadata that preceded it
        // so the observer can still see that change and schedule a retry.
        var keychainBeforeRead: [String: ClaudeKeychainRevision] = [:]
        for login in candidates {
            try Task.checkCancellation()
            keychainBeforeRead[login.key] = await keychainRevision(login)
        }
        try validate(captured)
        let readings = await readAll(candidates)
        try validate(captured)
        let (logins, results) = ClaudeClient.preferredReadings(candidates, results: readings)
        let unverifiedOwners: Set<String> = Set(zip(candidates, readings).compactMap { login, result in
            if case .failure(let issue as ClaudeClientError) = result, issue.ownershipUnverified {
                return login.identity?.routingKey
            }
            return nil
        })
        let ownershipFailures = logins.map { login in
            login.identity.map { unverifiedOwners.contains($0.routingKey) } ?? false
        }
        let pinnedFolder = captured.pinned.flatMap(ClaudeLogin.folderURL)
        let pinnedIdentity = candidates.first { login in pinnedFolder.map { ClaudeLogin.sameFolder(login.directory, $0) } ?? false }?.identity
        let (index, selectedBasis) = ClaudeLogin.headline(logins, desktop: captured.desktop,
                                                       pinned: captured.pinned, pinnedIdentity: pinnedIdentity)
        let peer = Self.desktopPeerReading(logins, desktop: captured.desktop, peerReading: peerReading)
        let failedOwners = Set(zip(logins, results).compactMap { login, result in
            Self.offersSignIn(result) ? login.identity?.ownerKey : nil
        })
        var failures: [String: AuthFailure] = [:]
        for (login, result) in zip(candidates, readings) where Self.offersSignIn(result) {
            guard login.identity?.ownerKey.map({ failedOwners.contains($0) }) ?? true else { continue }
            failures[login.key] = AuthFailure(login: login, profile: captured.profile(login),
                                              keychain: keychainBeforeRead[login.key])
        }
        try validate(captured)
        let setup = captured.desktop.flatMap { uuid in
            index == nil ? DesktopSetup(accountUuid: uuid, email: peer?.account) : nil
        }
        let selected = index.flatMap { logins[$0].identity }
        let publish: () throws -> Void = {
            try self.validate(captured)
            self.observedSelection = captured
            self.publishedSelection = captured
            self.authFailures = failures
            for (login, result) in zip(logins, results) {
                if case .success = result {
                    self.credentialRetries.remove(login.key)
                    for duplicate in candidates where login.identity?.ownerKey != nil
                        && duplicate.identity?.ownerKey == login.identity?.ownerKey {
                        self.credentialRetries.remove(duplicate.key)
                    }
                }
            }
            let now = Date()
            self.statuses = logins.indices.map {
                ClaudeLoginStatus(login: logins[$0], result: results[$0], readAt: now,
                                  headline: peer == nil && $0 == index, duplicateOwnershipFailure: ownershipFailures[$0])
            }
            self.desktopSetup = setup
            self.basis = peer.map { "Follows Claude Desktop's account · read on \($0.sourceDevice ?? "another device")" }
                ?? selectedBasis
        }
        if let peer { return ProviderRead(report: peer, validate: publish) }
        guard let index else {
            try publish()
            throw ClaudeReadFailure(cause: ClaudeClientError.desktopNotLinked, selected: nil, desktop: captured.desktop)
        }
        switch results[index] {
        case .success(let report): return ProviderRead(report: report, validate: publish)
        case .failure(let error):
            if let error = error as? ClaudeClientError, case .profileChangedDuringRead = error { throw error }
            try publish()
            throw ClaudeReadFailure(cause: error, selected: selected, desktop: captured.desktop,
                                    ownershipUnverified: ownershipFailures[index])
        }
    }

    private static func offersSignIn(_ result: Result<UsageReport, Error>) -> Bool {
        if case .failure(let error as ClaudeClientError) = result { return error.offersSignIn }
        return false
    }

    private func validate(_ captured: ClaudeSelection) throws {
        try Task.checkCancellation()
        let current = selection()
        guard current != captured else { return }
        throw current.hasSameRouting(as: captured)
            ? ClaudeClientError.profileChangedDuringRead : ClaudeClientError.accountChanged
    }

    /// Another device's reading of Claude Desktop's account, used only when no sign-in here belongs to
    /// that account (a local sign-in is always read directly instead).
    nonisolated static func desktopPeerReading(_ logins: [ClaudeLogin], desktop: String?,
                                               peerReading: (String) -> UsageReport?) -> UsageReport? {
        guard let desktop, !logins.contains(where: {
            $0.identity?.accountUuid?.caseInsensitiveCompare(desktop) == .orderedSame
        }) else { return nil }
        return peerReading(desktop)
    }

    /// A row's renewal failed: show why on that row.
    func noteRenewalFailure(_ login: ClaudeLogin, message: String) {
        guard let index = statuses.firstIndex(where: { $0.login == login && $0.login.identity == login.identity }) else { return }
        statuses[index].error = message
    }
}

/// Claude Desktop's own plan-usage samples in `~/Library/Application Support/Claude/plan-usage-history.json`
/// (`{"version":2,"samples":[{"t":ms,"org":uuid,"u":{"fh":5h%,"sd":7d%}}]}`), written when its usage
/// tray opens. After a redeemed reset the OAuth usage endpoint can keep reporting the old window
/// while Desktop already shows the new one. Usage never falls inside one window, so Desktop's own
/// samples dropping inside the API's current window (an earlier, higher figure followed by the
/// latest, lower one) prove a reset the API has not caught up with; that window then shows
/// Desktop's latest figure. A single Desktop sample below the API's figure proves nothing: it is
/// older than the API read, and usage normally grows between the two. Samples carry no reset
/// times, so the old reset time is dropped rather than shown.
enum DesktopPlanUsage {
    struct Sample: Equatable {
        let time: Date
        let session: Double?
        let week: Double?
        /// The organization's earlier samples from the 8 days before this one, oldest first, each
        /// without its own `earlier`. A higher figure among them is the evidence of a reset.
        var earlier: [Sample] = []

        func percent(minutes: Int) -> Double? { minutes == 300 ? session : minutes == 10080 ? week : nil }
    }

    static func latest(organization: String, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Sample? {
        let file = home.appendingPathComponent("Library/Application Support/Claude/plan-usage-history.json")
        guard let size = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? UInt64,
              size <= 4_194_304, let data = try? Data(contentsOf: file) else { return nil }
        return latest(from: data, organization: organization)
    }

    static func latest(from data: Data, organization: String) -> Sample? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let samples = root["samples"] as? [[String: Any]] else { return nil }
        var found: [Sample] = []
        for sample in samples {
            guard (sample["org"] as? String)?.caseInsensitiveCompare(organization) == .orderedSame,
                  let millis = jsonNumber(sample["t"]), millis > 0,
                  let usage = sample["u"] as? [String: Any] else { continue }
            let percent = { (key: String) in jsonNumber(usage[key]).flatMap { (0...100).contains($0) ? $0 : nil } }
            let candidate = Sample(time: Date(timeIntervalSince1970: millis / 1000), session: percent("fh"), week: percent("sd"))
            guard candidate.session != nil || candidate.week != nil else { continue }
            found.append(candidate)
        }
        found.sort { $0.time < $1.time }
        guard let latest = found.popLast() else { return nil }
        let horizon = latest.time.addingTimeInterval(-8 * 86_400)
        var best = latest
        best.earlier = found.filter { $0.time >= horizon && $0.time < latest.time }
        return best
    }

    static func reconcile(_ report: UsageReport, with sample: Sample?, now: Date) -> UsageReport {
        guard let sample, sample.time.timeIntervalSince1970.isFinite, sample.time <= now else { return report }
        var corrected: [String] = []
        var result = report
        result.entries = report.entries.map { entry in
            guard entry.bucketId == "claude", let minutes = entry.window.windowDurationMins,
                  let desktop = sample.percent(minutes: minutes), desktop.isFinite, (0...100).contains(desktop),
                  let used = entry.window.usedPercent, let reset = entry.window.resetsAt, reset.isFinite else { return entry }
            let start = reset - Double(minutes) * 60
            // Desktop's own figure fell inside the API's window: an earlier, higher sample there.
            let dropped = sample.earlier.contains { earlier in
                earlier.time < sample.time && earlier.time.timeIntervalSince1970 > start && (earlier.percent(minutes: minutes) ?? -1) > desktop + 1
            }
            guard sample.time.timeIntervalSince1970 > start, desktop + 1 < used, dropped else { return entry }
            corrected.append("\(entry.window.label) \(Int(desktop.rounded()))% (API \(Int(used.rounded()))%)")
            return UsageEntry(id: entry.id, bucketId: entry.bucketId, bucketName: entry.bucketName,
                              window: RateLimitWindow(usedPercent: desktop, windowDurationMins: minutes, resetsAt: nil,
                                                      periodName: entry.window.periodName))
        }
        guard !corrected.isEmpty else { return report }
        // A successful API request does not make Desktop's retained observation new. Mixed
        // reports conservatively use the oldest contributing clock for every downstream consumer.
        result.observedAt = min(report.observedAt ?? now, sample.time)
        result.quotaSource = "claude_desktop"
        result.planYieldReading = nil
        let time = sample.time.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened))
        result.details.insert(UsageDetail(label: "From Claude Desktop", value: corrected.joined(separator: " · ") + " at \(time)",
                                          highlight: true,
                                          help: "Claude's usage API still reports the window from before a reset. These figures are Claude Desktop's own reading, which only updates when its usage view opens. The new reset time is not known yet."), at: 0)
        return result
    }
}

/// Claude Desktop's account with no Claude Code sign-in on this Mac. `email` comes from a synced
/// reading when another device has one.
struct DesktopSetup: Equatable {
    let accountUuid: String
    let email: String?
    var label: String { email ?? "Claude Desktop's account" }
}

enum ClaudeUsage {
    static let settingsURL = URL(string: "https://claude.ai/settings/usage")!

    /// Prefers the `limits` list (session, weekly and model-scoped weekly limits); falls back to the
    /// older `five_hour`/`seven_day[_model]` keys. Percentages are already 0–100.
    static func report(from data: Data, plan: String?) throws -> UsageReport {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw ProviderError.invalidResponse("Claude")
        }
        let limits = root["limits"]
        if let limits, !(limits is NSNull), !(limits is [[String: Any]]) {
            throw ProviderError.invalidResponse("Claude")
        }
        var entries = limitEntries(limits as? [[String: Any]] ?? [])
        if entries.isEmpty { entries = legacyEntries(root) }
        guard !entries.isEmpty else { throw ProviderError.invalidResponse("Claude") }
        var report = UsageReport(entries: leadingWithMainLimit(entries, bucket: "claude", name: "Claude"), plan: plan,
                                 details: details(root), promotions: promotions(root))
        report.planYieldScopes = yieldScopes(limits as? [[String: Any]] ?? [], entries: entries)
        return report
    }

    /// Preserve typed source scope; display names alone cannot establish token membership.
    private static func yieldScopes(_ limits: [[String: Any]], entries: [UsageEntry]) -> [String: PlanYieldScope] {
        var result: [String: PlanYieldScope] = [:]
        for limit in limits {
            guard let entry = limitEntries([limit]).first else { continue }
            guard limit["scope"] == nil || limit["scope"] is NSNull || limit["scope"] is [String: Any] else {
                result[entry.id] = .unsupported("This limit has an invalid token scope")
                continue
            }
            let scope = limit["scope"] as? [String: Any] ?? [:]
            let surface = (scope["surface"] as? String)
                ?? ((scope["surface"] as? [String: Any])?["id"] as? String)
            if scope["surface"] != nil, !["code", "claude_code", "claude-code"].contains(surface?.lowercased() ?? "") {
                result[entry.id] = .unsupported("This usage surface does not export account-matched token metrics")
            } else if scope["model"] != nil {
                if let model = scope["model"] as? [String: Any], let id = model["id"] as? String, !id.isEmpty {
                    result[entry.id] = .model(id)
                } else { result[entry.id] = .unsupported("This limit has no exact model identifier") }
            } else if scope.isEmpty || surface != nil {
                result[entry.id] = .all
            } else {
                result[entry.id] = .unsupported("This limit has no exact token scope")
            }
        }
        for entry in entries where result[entry.id] == nil {
            if entry.bucketId == "claude" { result[entry.id] = .all }
            else if ["opus", "sonnet", "haiku"].contains(entry.bucketId) { result[entry.id] = .family(entry.bucketId) }
            else { result[entry.id] = .unsupported("This limit has no exact token scope") }
        }
        return result
    }

    /// Whether a limit's `scope` narrows it: null, empty and nested empty fields leave it account-wide.
    private static func isScoped(_ scope: Any?) -> Bool {
        guard let scope, !(scope is NSNull) else { return false }
        if let fields = scope as? [String: Any] { return fields.values.contains { isScoped($0) } }
        if let name = scope as? String { return !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return true
    }

    private static func limitEntries(_ limits: [[String: Any]]) -> [UsageEntry] {
        var ordered: [(order: Int, entry: UsageEntry)] = []
        for limit in limits {
            let used = jsonNumber(limit["percent"]).flatMap { $0 >= 0 ? $0 : nil }
            let group = (limit["group"] as? String ?? "").lowercased()
            let kind = (limit["kind"] as? String ?? group).lowercased()
            let minutes = group == "session" || kind.hasPrefix("session") ? 300 : (group == "weekly" || kind.hasPrefix("weekly") ? 10080 : nil)
            let scope = limit["scope"] as? [String: Any]
            let namedScope = ((scope?["model"] as? [String: Any])?["display_name"] as? String)
                ?? ((scope?["model"] as? [String: Any])?["id"] as? String)
                ?? ((scope?["surface"] as? [String: Any])?["display_name"] as? String)
                ?? (scope?["surface"] as? String)
            let surfaceID = (scope?["surface"] as? [String: Any])?["id"] as? String
            // A scope without a recognized name is still a separate cap, never the main limit.
            let scopeName = namedScope ?? surfaceID ?? (isScoped(limit["scope"]) ? "Scoped limit" : nil)
            // A recognized cap with malformed usage still constrains routing. Only an
            // unrecognized row may be skipped; unknown usage must not become no cap.
            guard minutes != nil || scopeName != nil || used != nil else { continue }
            let bucketId = scopeName.map { $0.lowercased().replacingOccurrences(of: " ", with: "_") } ?? "claude"
            let window = RateLimitWindow(usedPercent: used, windowDurationMins: minutes, resetsAt: parseTimestamp(limit["resets_at"]))
            let order = (scopeName == nil ? 0 : 10) + (minutes == 300 ? 0 : 1)
            ordered.append((order, UsageEntry(id: "\(bucketId)/\(kind)", bucketId: bucketId, bucketName: scopeName ?? "Claude", window: window)))
        }
        return ordered.sorted { ($0.order, $0.entry.id) < ($1.order, $1.entry.id) }.map(\.entry)
    }

    private static func legacyEntries(_ root: [String: Any]) -> [UsageEntry] {
        var entries: [(order: Int, entry: UsageEntry)] = []
        for (key, value) in root {
            guard !(value is NSNull) else { continue }
            let period: (prefix: String, minutes: Int)
            if key.hasPrefix("five_hour") { period = ("five_hour", 300) }
            else if key.hasPrefix("seven_day") { period = ("seven_day", 10080) }
            else { continue }
            let model = String(key.dropFirst(period.prefix.count).drop(while: { $0 == "_" }))
            guard model != "breakdown" else { continue }
            let limit = value as? [String: Any] ?? [:]
            let used = jsonNumber(limit["utilization"]).flatMap { $0 >= 0 ? $0 : nil }
            let bucketId = model.isEmpty ? "claude" : model
            let bucketName = model.isEmpty ? "Claude" : bucketLabel(model)
            let window = RateLimitWindow(usedPercent: used, windowDurationMins: period.minutes,
                                         resetsAt: parseTimestamp(limit["resets_at"]))
            // Main limits first (session, then week), then model limits alphabetically.
            let order = (model.isEmpty ? 0 : 1) * 10 + (period.minutes == 300 ? 0 : 1)
            entries.append((order, UsageEntry(id: "\(bucketId)/\(period.prefix)", bucketId: bucketId,
                                              bucketName: bucketName, window: window)))
        }
        return entries.sorted { ($0.order, $0.entry.id) < ($1.order, $1.entry.id) }.map(\.entry)
    }

    /// Weekly use by surface (Claude Code, chats, Cowork) and paid extra usage when enabled.
    private static func details(_ root: [String: Any]) -> [UsageDetail] {
        var details: [UsageDetail] = []
        if let rows = (root["seven_day_breakdown"] as? [String: Any])?["rows"] as? [[String: Any]] {
            let parts = rows.compactMap { row -> String? in
                guard let name = row["display_name"] as? String, let percent = jsonNumber(row["percent"]), percent > 0 else { return nil }
                return "\(name) \(Int(percent.rounded()))%"
            }
            if !parts.isEmpty {
                details.append(UsageDetail(label: "Week by surface", value: parts.joined(separator: " · "),
                                           help: "Share of this week's usage by where it happened."))
            }
        }
        if let extra = root["extra_usage"] as? [String: Any], extra["is_enabled"] as? Bool == true,
           let used = jsonNumber(extra["used_credits"]) {
            let limit = jsonNumber(extra["monthly_limit"])
            details.append(UsageDetail(label: "Extra usage", value: String(format: "$%.2f", used / 100)
                                       + (limit.map { String(format: " of $%.0f", $0 / 100) } ?? ""),
                                       help: "Paid usage beyond the plan this month."))
        }
        return details
    }

    /// Dollar credits appear as objects with `limit_dollars`; their field names are internal codenames,
    /// so any such object with a positive limit counts, whatever it is called.
    static func promotions(_ root: [String: Any]) -> [Promotion] {
        var promotions: [Promotion] = []
        for key in root.keys.sorted() {
            guard let object = root[key] as? [String: Any], let limit = jsonNumber(object["limit_dollars"]), limit > 0 else { continue }
            let remaining = jsonNumber(object["remaining_dollars"]).flatMap { (0...limit).contains($0) ? $0 : nil }
                ?? jsonNumber(object["used_dollars"]).flatMap { $0 >= 0 ? max(0, limit - $0) : nil }
            if let remaining, remaining <= 0 { continue }
            let expires = parseTimestamp(object["resets_at"]).map { Date(timeIntervalSince1970: $0) }
            let title = key.contains("promo") ? "Promotional credit" : "Usage credit"
            promotions.append(Promotion(id: "claude/credit/\(key)", provider: .claude, kind: .credit, title: title,
                                        value: remaining.map { $0 == limit ? String(format: "$%.0f unused", limit)
                                            : String(format: "$%.0f of $%.0f left", $0, limit) }
                                            ?? String(format: "Balance unavailable · $%.0f limit", limit),
                                        expires: expires, url: settingsURL, actionable: remaining != nil))
        }
        return promotions
    }

    static func bucketLabel(_ model: String) -> String {
        if model == "oauth_apps" { return "OAuth apps" }
        return model.split(separator: "_").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }
}
