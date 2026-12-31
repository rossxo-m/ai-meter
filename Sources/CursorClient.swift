import CommonCrypto
import Foundation
import Darwin
import Security
import SQLite3

/// Reads Cursor plan usage with the Cursor app's own sign-in, the same session its dashboard uses.
/// The token stays in memory for a single request; it is never refreshed, stored or logged.
struct CursorClient {
    static let summaryEndpoint = URL(string: "https://cursor.com/api/usage-summary")!

    typealias SessionLoader = (CursorSession.ReadMode) throws -> CursorSession
    typealias Transport = (URL, [String: String]) async throws -> (Data, Int)
    typealias PostTransport = (URL, [String: Any], [String: String]) async throws -> (Data, Int)
    var loadSession: SessionLoader = { try CursorSession.load(mode: $0) }
    /// Background reads never start a Keychain lookup; they only wait for one the user started.
    var warmKeychain: () async -> Bool = { await CursorSafeStorage.joinInFlightAccess() }
    var keyCache: CursorSafeStorage.KeyCache = .shared
    var publicationClock: () -> Date = { Date() }
    var transport: Transport = { url, headers in
        try await ProviderHTTP.get(url, headers: headers, service: "Cursor")
    }
    var postTransport: PostTransport = { url, body, headers in
        try await ProviderHTTP.post(url, json: body, headers: headers, service: "Cursor")
    }

    var activityTransport: (URL, [String: Any], [String: String]) async throws -> (Data, Int) = { url, body, headers in
        try await ProviderHTTP.post(url, json: body, headers: headers, service: "Cursor")
    }
    #if METER_TESTS
    var activityDayContextForTests: (() -> ActivityDayContext)?
    #endif

    func readUsage(now: Date = Date()) async throws -> UsageReport {
        let read = try await readForPublication(now: now)
        try Task.checkCancellation()
        try read.validatePublication()
        return read.report
    }

    private func loadSessionForRequest() async throws -> CursorSession {
        do {
            return try loadSession(.request)
        } catch CursorClientError.encryptedStorage {
            guard await warmKeychain() else { throw CursorClientError.encryptedStorage }
            try Task.checkCancellation()
            return try loadSession(.request)
        }
    }

    func readForPublication(now: Date = Date()) async throws -> ProviderRead {
        try Task.checkCancellation()
        let session = try await loadSessionForRequest()
        return try await readForPublication(session: session, now: now)
    }

    /// Allows a bounded metadata read to bracket its requests with the same exact sign-in.
    func readForPublication(session: CursorSession, now: Date) async throws -> ProviderRead {
        try Task.checkCancellation()
        if let expiry = session.expiresAt, expiry <= now {
            keyCache.dropFallback(matching: session.accessToken)
            throw CursorReadFailure(identity: ProviderAccountIdentity(cursorSubject: session.subject)!,
                                    cause: CursorClientError.loginExpired)
        }
        let validate = { try Self.validate(session, loadSession: { try self.loadSession(.publication) }, clock: self.publicationClock) }
        do {
            var report = try await readUsage(session: session, now: now)
            try Task.checkCancellation()
            // Only a successfully parsed response through this exact session earns identity.
            report.accountIdentity = ProviderAccountIdentity(cursorSubject: session.subject)
            return ProviderRead(report: report, validate: validate)
        } catch {
            try Task.checkCancellation()
            // A network failure retains last-known data only while the captured session still matches.
            try validate()
            throw CursorReadFailure(identity: ProviderAccountIdentity(cursorSubject: session.subject)!, cause: error)
        }
    }

    private static func validate(_ captured: CursorSession, loadSession: () throws -> CursorSession,
                                 clock: () -> Date) throws {
        // Credential IO can block; compare expiry against time captured after it returns.
        guard let current = try? loadSession(), captured.subject == current.subject,
              captured.userId == current.userId, captured.accessToken == current.accessToken,
              captured.expiresAt == current.expiresAt,
              current.expiresAt.map({ $0 > clock() }) ?? true else { throw CursorClientError.sessionChanged(ProviderAccountIdentity(cursorSubject: captured.subject)!) }
    }

    private func readUsage(session: CursorSession, now: Date) async throws -> UsageReport {
        let headers = ["Cookie": "WorkosCursorSessionToken=\(session.cookieValue)", "Accept": "application/json"]
        let (data, status) = try await transport(Self.summaryEndpoint, headers)
        switch status {
        case 200: return try CursorUsage.report(from: data)
        case 401, 403: throw rejected(session)
        case 404: break
        default: throw ProviderError.requestFailed("Cursor")
        }
        // Legacy fallback uses exactly the captured summary session, never a second login.
        try Task.checkCancellation()
        var components = URLComponents(string: "https://cursor.com/api/usage")!
        components.queryItems = [URLQueryItem(name: "user", value: session.userId)]
        let (legacy, legacyStatus) = try await transport(components.url!, headers)
        switch legacyStatus {
        case 200: return try CursorUsage.legacyReport(from: legacy, now: now)
        case 401, 403: throw rejected(session)
        default: throw ProviderError.requestFailed("Cursor")
        }
    }

    /// A rejected Keychain fallback token is dropped at once; it is never retried.
    func rejected(_ session: CursorSession) -> CursorClientError {
        keyCache.dropFallback(matching: session.accessToken)
        return .loginExpired
    }
}

/// A completed event read is owned by the exact captured session. The validator is
/// ephemeral; no credential or closure enters durable account history.
struct CursorActivityRead {
    let subject: String
    let ledger: ActivityLedger
    let reportedCost: ActivityLedger
    let since: Date
    let through: Date
    let validatePublication: () throws -> Void
    var cloudLedger: ActivityLedger? = nil
    var cloudReportedCost: ActivityLedger? = nil
    var tokenFieldsComplete: Bool? = nil
    var cloudTokenFieldsComplete: Bool? = nil
}

struct CursorActivityAccount: Codable, Equatable {
    var subject: String
    var ledger = ActivityLedger()
    /// Models named reported/missing track cost-presence requests, separately from tokens.
    var reportedCost = ActivityLedger()
    var fetchedThrough: Date?
    var coveredSince: Date?
    /// nil in legacy caches means classification unknown, never verified zero.
    var cloudLedger: ActivityLedger?
    var cloudReportedCost: ActivityLedger?
    var attributionSince: Date?
    var tokenFieldsComplete: Bool?
    var cloudTokenFieldsComplete: Bool?

    /// Excluded contexts remain durable evidence, never part of the qualified subset.
    /// Hour-only remnants can come from a legacy partial-day replacement; they do not
    /// establish zero even when that older writer lost the corresponding day bucket.
    var cloudHasExcludedEvidence: Bool {
        [cloudLedger, cloudReportedCost].compactMap { $0 }.contains {
            $0.hasUnresolvedDays || $0.hasPotentialOverlap
                || ($0.dayBuckets.isEmpty && (!$0.hours.isEmpty || !$0.fine.isEmpty))
        }
    }
    var cloudZeroIsVerified: Bool {
        validCloudSubset && !cloudHasExcludedEvidence && cloudTokenFieldsComplete == true
            && cloudLedger?.dayBuckets.isEmpty == true && cloudReportedCost?.dayBuckets.isEmpty == true
            && attributionSince.flatMap { start in fetchedThrough.map { $0 > start } } == true
    }

    var validCloudSubset: Bool {
        guard let cloudLedger else {
            return cloudReportedCost == nil && attributionSince == nil && tokenFieldsComplete == nil && cloudTokenFieldsComplete == nil
        }
        guard cloudLedger.hasValidDayEvidence,
              let costs = cloudReportedCost, costs.hasValidDayEvidence,
              [cloudLedger, costs].allSatisfy({ $0.accountingRawEvidence == nil
                  && $0.tokenAccountingBasis == nil && $0.accountingDetailUnavailable == nil }),
              let since = attributionSince, let through = fetchedThrough, since <= through,
              since.timeIntervalSince1970.isFinite, through.timeIntervalSince1970.isFinite, tokenFieldsComplete != nil, cloudTokenFieldsComplete != nil,
              coveredSince.map({ since >= $0 }) ?? false else { return false }
        for (id, bucket) in cloudLedger.dayBuckets {
            guard bucket.start >= since, bucket.start <= through, bucket.end > since,
                  let total = ledger.dayBuckets[id] else { return false }
            for (model, count) in bucket.models {
                guard let parent = total.models[model], count.input <= parent.input, count.output <= parent.output,
                      count.cacheRead <= parent.cacheRead, count.cacheWrite <= parent.cacheWrite,
                      count.requests <= parent.requests, count.cents <= parent.cents + 1e-8 else { return false }
            }
        }
        for (id, bucket) in costs.dayBuckets {
            guard bucket.start >= since, bucket.start <= through, bucket.end > since,
                  let total = reportedCost.dayBuckets[id] else { return false }
            for (model, count) in bucket.models {
                guard let parent = total.models[model], count.requests <= parent.requests,
                      count.cents <= parent.cents + 1e-8 else { return false }
            }
        }
        return true
    }
}

struct CursorActivityAccounts: Codable {
    var version = 1
    var accounts: [String: CursorActivityAccount] = [:]
    var lastSelectedSubject: String?

    var valid: Bool {
        version == 1 && accounts.allSatisfy { key, account in
            key == account.subject && ProviderAccountIdentity(cursorSubject: key) != nil
                && key.utf8.count <= 1024 && !key.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
                && account.ledger.hasValidDayEvidence && account.reportedCost.hasValidDayEvidence && account.validCloudSubset
                && (account.fetchedThrough.map { $0.timeIntervalSince1970.isFinite } ?? true)
                && (account.coveredSince.map { since in account.fetchedThrough.map { since.timeIntervalSince1970.isFinite && since <= $0 } ?? false } ?? true)
        } && (lastSelectedSubject == nil || accounts[lastSelectedSubject!] != nil)
    }
}

/// One serial writer's last durable baseline. All processes use the permanent advisory
/// lock file; never unlink it, because replacing its inode would split the lock domain.
final class CursorOwnedCacheWriter: @unchecked Sendable {
    // Mutable baseline is protected even if a future caller stops using one serial queue.
    private let stateLock = NSLock()
    private var baseline: CursorActivityAccounts
    init(baseline: CursorActivityAccounts = CursorActivityAccounts()) { self.baseline = baseline }
    func loaded(_ history: CursorActivityAccounts) { stateLock.lock(); defer { stateLock.unlock() }; baseline = history }

    enum Failure: LocalizedError {
        case busy, conflict, invalid, capacity, storage
        var errorDescription: String? {
            switch self {
            case .busy: return "Cursor account cache is busy in another process. Unsaved history is retained in memory; refresh to retry."
            case .conflict: return "Cursor account history changed concurrently. Saved history is preserved and unsaved observations remain in memory; reconciliation is required before retrying."
            case .invalid: return "Cursor account cache is invalid or unsupported; original files and unsaved history are preserved."
            case .capacity: return "Cursor account cache exceeds 64 MiB; previous durable history is preserved."
            case .storage: return "Cursor account cache could not be saved; previous durable history and unsaved observations are preserved."
            }
        }
    }

    static func reconcile(_ candidate: CursorActivityAccounts, baseline: CursorActivityAccounts,
                          latest: CursorActivityAccounts) throws -> CursorActivityAccounts {
        guard candidate.valid, baseline.valid, latest.valid else { throw Failure.invalid }
        var result = latest
        for (subject, row) in candidate.accounts {
            guard let saved = latest.accounts[subject] else { result.accounts[subject] = row; continue }
            if row == saved || row == baseline.accounts[subject] { continue }
            if let submitted = row.fetchedThrough, let known = baseline.accounts[subject]?.fetchedThrough,
               submitted < known { continue } // A queued snapshot predates an already accepted durable generation.
            guard saved == baseline.accounts[subject],
                  let incomingTime = row.fetchedThrough, let savedTime = saved.fetchedThrough,
                  incomingTime > savedTime,
                  row.coveredSince.map({ lower in saved.coveredSince.map { lower <= $0 } ?? true }) ?? false
            else { throw Failure.conflict }
            result.accounts[subject] = row
        }
        // An older process must not move the durable last-read selection backward either.
        if let subject = candidate.lastSelectedSubject, let row = result.accounts[subject] {
            let previous = result.lastSelectedSubject.flatMap { result.accounts[$0]?.fetchedThrough }
            if result.lastSelectedSubject == nil || (row.fetchedThrough.map { incoming in previous.map { $0 <= incoming } ?? true } ?? false) {
                result.lastSelectedSubject = subject
            }
        }
        guard result.valid else { throw Failure.invalid }
        return result
    }

    func commit(_ candidate: CursorActivityAccounts, to url: URL,
                validate: () throws -> Void = {}) throws -> CursorActivityAccounts {
        guard stateLock.try() else { throw Failure.busy }
        defer { stateLock.unlock() }
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let lockURL = url.appendingPathExtension("lock")
        let descriptor = Darwin.open(lockURL.path, O_RDWR | O_CREAT | O_CLOEXEC, mode_t(0o600))
        guard descriptor >= 0 else { throw Failure.storage }
        defer { flock(descriptor, LOCK_UN); Darwin.close(descriptor) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { throw Failure.busy }
        var latest = CursorActivityAccounts()
        if FileManager.default.fileExists(atPath: url.path) {
            do { latest = try ActivityCacheDecoder.decode(CursorActivityAccounts.self, from: ActivityMigrationBackup.read(url)) }
            catch { throw Failure.invalid }
        }
        let merged = try Self.reconcile(candidate, baseline: baseline, latest: latest)
        let encoder = PropertyListEncoder(); encoder.outputFormat = .binary
        let bytes = try encoder.encode(merged)
        guard bytes.count <= 64 * 1_024 * 1_024 else { throw Failure.capacity }
        let temporary = directory.appendingPathComponent(".cursor-accounts-\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try bytes.write(to: temporary, options: .withoutOverwriting)
        let prepared = Darwin.open(temporary.path, O_WRONLY | O_CLOEXEC)
        guard prepared >= 0 else { throw Failure.storage }
        let synchronized = fsync(prepared) == 0
        Darwin.close(prepared)
        guard synchronized else { throw Failure.storage }
        // Includes caller cancellation/session validation after all expensive preparation.
        try validate()
        guard Darwin.rename(temporary.path, url.path) == 0 else { throw Failure.storage }
        baseline = merged
        return merged
    }
}

extension CursorClient {
    static let eventsEndpoint = URL(string: "https://cursor.com/api/dashboard/get-filtered-usage-events")!
    static let aggregateEndpoint = URL(string: "https://cursor.com/api/dashboard/get-aggregated-usage-events")!

    func dashboardHeaders(_ session: CursorSession) -> [String: String] {
        ["Cookie": "WorkosCursorSessionToken=\(session.cookieValue)", "Accept": "application/json",
         "Origin": "https://cursor.com", "Referer": "https://cursor.com/dashboard"]
    }

    /// Compatibility reader still validates the captured session at publication.
    func readActivity(since start: Date, now: Date = Date(), maximumPages: Int = 400) async throws -> ActivityLedger {
        let read = try await readActivityForPublication(now: now, maximumPages: maximumPages, since: { _ in start })
        try Task.checkCancellation(); try read.validatePublication()
        return read.ledger
    }

    /// The watermark callback runs only after capturing the opaque account subject.
    func readActivityForPublication(now: Date = Date(), maximumPages: Int = 400,
                                    recordingContext: ActivityDayContext = .current,
                                    since: (String) -> Date) async throws -> CursorActivityRead {
        try Task.checkCancellation()
        guard maximumPages > 0 else { throw CursorClientError.activityIncomplete }
        let session = try await loadSessionForRequest()
        if let expiry = session.expiresAt, expiry <= now { throw rejected(session) }
        let start = since(session.subject)
        guard start <= now, start.timeIntervalSince1970.isFinite, now.timeIntervalSince1970.isFinite,
              abs(start.timeIntervalSince1970) < 9_000_000_000_000,
              abs(now.timeIntervalSince1970) < 9_000_000_000_000 else { throw CursorClientError.activityIncomplete }
        let queryStart = ActivityLedger.replacementFetchStart(since: start)
        try CursorActivityTooLarge.checkWait(subject: session.subject, now: now)
        let validate = { try Self.validate(session, loadSession: { try self.loadSession(.publication) }, clock: self.publicationClock) }
        var dayContext = recordingContext
        #if METER_TESTS
        dayContext = activityDayContextForTests?() ?? dayContext
        #endif
        var ledger = ActivityLedger(), costs = ActivityLedger(), cloud = ActivityLedger(), cloudCosts = ActivityLedger()
        var tokenFieldsComplete = true, cloudTokenFieldsComplete = true
        var seen = 0, expected = 0
        var tokenTotal: Int64 = 0
        var chargeTotal = 0.0
        for page in 1...max(1, maximumPages) {
            try Task.checkCancellation()
            let body: [String: Any] = ["teamId": 0, "startDate": String(Int64(queryStart.timeIntervalSince1970 * 1000)),
                                       "endDate": String(Int64(now.timeIntervalSince1970 * 1000)), "page": page, "pageSize": 100]
            let (data, status) = try await activityTransport(Self.eventsEndpoint, body, dashboardHeaders(session))
            try Task.checkCancellation()
            guard status == 200 else {
                if status == 401 || status == 403 { throw rejected(session) }
                throw ProviderError.requestFailed("Cursor")
            }
            let (events, total) = try CursorUsage.events(from: data)
            if page == 1 {
                expected = total
                // Every page is 100 events, so a larger total could never be read to its end.
                if (total + 99) / 100 > maximumPages { throw CursorActivityTooLarge.starting(subject: session.subject, now: now) }
            }
            guard total == expected, events.count <= expected - seen else { throw CursorClientError.activityIncomplete }
            for event in events {
                guard event.date >= queryStart, event.date <= now else { throw CursorClientError.activityIncomplete }
                guard event.counts.total <= 9_000_000_000_000_000 - tokenTotal else { throw CursorClientError.activityIncomplete }
                tokenTotal += event.counts.total
                chargeTotal += event.counts.cents
                guard chargeTotal.isFinite else { throw CursorClientError.activityIncomplete }
                tokenFieldsComplete = tokenFieldsComplete && event.tokenFieldsComplete
                if event.isCloudAgent {
                    cloudTokenFieldsComplete = cloudTokenFieldsComplete && event.tokenFieldsComplete
                    cloud.add(event.date, model: event.model, event.counts, now: now, context: dayContext)
                    cloudCosts.add(event.date, model: event.chargedCents == nil ? "missing" : "reported",
                        TokenCounts(requests: 1, cents: event.chargedCents ?? 0), now: now, context: dayContext)
                }
                ledger.add(event.date, model: event.model, event.counts, now: now, context: dayContext)
                costs.add(event.date, model: event.chargedCents == nil ? "missing" : "reported",
                          TokenCounts(requests: 1, cents: event.chargedCents ?? 0), now: now, context: dayContext)
            }
            seen += events.count
            if seen == total {
                try Task.checkCancellation(); try validate()
                return CursorActivityRead(subject: session.subject, ledger: ledger, reportedCost: costs,
                                          since: start, through: now, validatePublication: validate,
                                          cloudLedger: cloud, cloudReportedCost: cloudCosts, tokenFieldsComplete: tokenFieldsComplete,
                                          cloudTokenFieldsComplete: cloudTokenFieldsComplete)
            }
            guard !events.isEmpty else { throw CursorClientError.activityIncomplete }
        }
        throw CursorClientError.activityIncomplete
    }

    /// Structure of the dashboard responses with strings redacted, for `--probe cursor`.
    func probe() async throws -> String {
        let session = try await loadSessionForRequest()
        let now = Date()
        let start = now.addingTimeInterval(-7 * 86_400)
        var lines: [String] = []
        let (summary, summaryStatus) = try await ProviderHTTP.get(Self.summaryEndpoint, headers: dashboardHeaders(session), service: "Cursor")
        lines.append("usage-summary \(summaryStatus): \(redactedShape(summary))")
        let body: [String: Any] = ["teamId": 0, "startDate": String(Int64(start.timeIntervalSince1970 * 1000)),
                                   "endDate": String(Int64(now.timeIntervalSince1970 * 1000)), "page": 1, "pageSize": 2]
        let (events, eventsStatus) = try await ProviderHTTP.post(Self.eventsEndpoint, json: body, headers: dashboardHeaders(session), service: "Cursor")
        lines.append("filtered-usage-events \(eventsStatus): \(redactedShape(events))")
        let aggregate: [String: Any] = ["teamId": -1, "startDate": Int64(start.timeIntervalSince1970 * 1000),
                                        "endDate": Int64(now.timeIntervalSince1970 * 1000)]
        let (aggregated, aggregatedStatus) = try await ProviderHTTP.post(Self.aggregateEndpoint, json: aggregate, headers: dashboardHeaders(session), service: "Cursor")
        lines.append("aggregated-usage-events \(aggregatedStatus): \(redactedShape(aggregated))")
        return lines.joined(separator: "\n")
    }
}

/// An account with more events than the page limit. Its total falls slowly, as days leave the
/// 90-day window, so it is asked for once a day in this run instead of every 15 minutes.
struct CursorActivityTooLarge: LocalizedError {
    static let wait: TimeInterval = 86_400
    let retryAt: Date
    var errorDescription: String? {
        "Cursor has more activity than this app can read, so its event history is unavailable. Previous totals were kept; checked again once a day."
    }

    private static let lock = NSLock()
    private static var waiting: [String: Date] = [:]

    static func checkWait(subject: String, now: Date) throws {
        lock.lock(); defer { lock.unlock() }
        guard let retryAt = waiting[subject], now < retryAt, retryAt.timeIntervalSince(now) <= wait else { return }
        throw CursorActivityTooLarge(retryAt: retryAt)
    }

    static func starting(subject: String, now: Date) -> CursorActivityTooLarge {
        lock.lock(); defer { lock.unlock() }
        let failure = CursorActivityTooLarge(retryAt: now.addingTimeInterval(wait))
        waiting[subject] = failure.retryAt
        return failure
    }
}

/// JSON structure for diagnostics. No response string value is printed, including model names,
/// dates, short IDs, and strings inside arrays.
func redactedShape(_ data: Data) -> String {
    func shape(_ value: Any) -> Any {
        if let object = value as? [String: Any] { return object.mapValues(shape) }
        if let array = value as? [Any] { return array.prefix(3).map(shape) }
        if value is String { return "<redacted>" }
        return value
    }
    guard let object = try? JSONSerialization.jsonObject(with: data),
          let output = try? JSONSerialization.data(withJSONObject: shape(object), options: [.sortedKeys]) else {
        return "<\(data.count) bytes, not JSON>"
    }
    return String(decoding: output.prefix(3_000), as: UTF8.self)
}

/// A failed authenticated attempt carries only its noncredential account identity to the
/// publication boundary, allowing retained health to fail closed even on a cold start.
struct CursorReadFailure: LocalizedError {
    let identity: ProviderAccountIdentity
    let cause: Error
    var errorDescription: String? {
        (cause as? LocalizedError)?.errorDescription ?? "Could not read Cursor usage. Try again shortly."
    }
    var invalidatesLiveReading: Bool { (cause as? CursorClientError)?.invalidatesLiveReading ?? false }
}

enum CursorClientError: LocalizedError, Equatable {
    case notSignedIn
    case encryptedStorage
    case keychainDenied
    case loginExpired
    case activityIncomplete
    case sessionChanged(ProviderAccountIdentity)

    var invalidatesLiveReading: Bool {
        switch self { case .notSignedIn, .encryptedStorage, .keychainDenied, .loginExpired, .sessionChanged: return true; case .activityIncomplete: return false }
    }
    var invalidatedIdentity: ProviderAccountIdentity? {
        if case .sessionChanged(let identity) = self { return identity }
        return nil
    }

    var errorDescription: String? {
        switch self {
        case .notSignedIn: return "Sign in to the Cursor app to read plan usage."
        case .encryptedStorage: return "Cursor encrypts its sign-in with a key kept in macOS Keychain. To read Cursor usage, open Settings > Providers and turn on \"Read Cursor sign-in from Keychain\", or choose Try Again there if it is already on. macOS then asks whether AI Meter may use \"Cursor Safe Storage\"."
        case .keychainDenied: return "Keychain access to Cursor's sign-in was denied, so Cursor usage is not read. To ask again, choose Try Again in Settings > Providers."
        case .loginExpired: return "Cursor sign-in expired. Open Cursor to renew it, then refresh."
        case .sessionChanged: return "Cursor sign-in changed or could not be verified. Refresh to read the current account."
        case .activityIncomplete: return "Cursor returned incomplete activity. Previous totals were kept; try refreshing again."
        }
    }
}

struct CursorSession {
    enum ReadMode { case request, publication }
    let accessToken: String
    let userId: String
    let subject: String
    let expiresAt: Date?

    static var databaseURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Cursor/User/globalStorage/state.vscdb")
    }

    /// The dashboard cookie is `<user id>::<access token>`; the user id is the JWT subject's last part.
    var cookieValue: String { "\(userId)%3A%3A\(accessToken)" }

    init?(accessToken: String) {
        let parts = accessToken.split(separator: ".")
        guard parts.count == 3 else { return nil }
        var payload = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: payload),
              let claims = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let subject = claims["sub"] as? String,
              ProviderAccountIdentity(cursorSubject: subject) != nil,
              let user = subject.split(separator: "|", omittingEmptySubsequences: false).last.map(String.init),
              !user.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              claims["exp"] == nil || parseTimestamp(claims["exp"]) != nil else { return nil }
        self.accessToken = accessToken
        self.subject = subject
        userId = user
        expiresAt = parseTimestamp(claims["exp"]).map { Date(timeIntervalSince1970: $0) }
    }

    /// A Keychain fallback token is used only while the database still holds the exact encrypted
    /// value it was read beside. An absent or busy row always fails closed.
    static func load(from database: URL = databaseURL, mode: ReadMode = .request,
                     decryptor: ((String) -> String?)? = nil,
                     cache: CursorSafeStorage.KeyCache = .shared) throws -> CursorSession {
        guard let rawToken = readValue("cursorAuth/accessToken", from: database, mode: mode) else {
            throw CursorClientError.notSignedIn
        }
        guard CursorSafeStorage.isEncryptedToken(rawToken) else {
            guard let session = CursorSession(accessToken: rawToken) else { throw CursorClientError.notSignedIn }
            return session
        }
        if let decryptor {
            guard let session = decryptor(rawToken).flatMap(CursorSession.init(accessToken:)) else {
                throw CursorClientError.encryptedStorage
            }
            return session
        }
        if let session = CursorSafeStorage.session(decrypting: rawToken, cache: cache) { return session }
        if let token = cache.fallbackToken(boundTo: rawToken), let session = CursorSession(accessToken: token) {
            return session
        }
        throw cache.denied ? CursorClientError.keychainDenied : CursorClientError.encryptedStorage
    }

    /// Reads one key from the Cursor app's settings database without modifying it.
    static func readValue(_ key: String, from database: URL, mode: ReadMode = .request) -> String? {
        var connection: OpaquePointer?
        guard sqlite3_open_v2(database.path, &connection, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(connection)
            return nil
        }
        defer { sqlite3_close(connection) }
        // Publication runs on the UI actor and must refuse a busy database immediately.
        sqlite3_busy_timeout(connection, mode == .publication ? 0 : 2_000)
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(connection, "SELECT value FROM ItemTable WHERE key = ?1", -1, &statement, nil) == SQLITE_OK else {
            return nil
        }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        guard sqlite3_bind_text(statement, 1, key, -1, transient) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW,
              let text = sqlite3_column_text(statement, 0) else { return nil }
        let value = String(cString: text).trimmingCharacters(in: CharacterSet(charactersIn: "\"").union(.whitespacesAndNewlines))
        return value.isEmpty ? nil : value
    }
}

/// Decrypts Electron `safeStorage` (`cursor-safe-storage:v1:` / `v10` AES-128-CBC) tokens on macOS
/// with the `"Cursor Safe Storage"` Keychain item (or a `"cursor-access-token"` fallback item).
/// Opt-in only: a Keychain lookup starts solely from an explicit user action in Settings, never from
/// a background refresh. The read is in-process, so any macOS grant binds to AI Meter itself.
/// Derived keys and tokens stay in memory and are never written to disk or logged.
enum CursorSafeStorage {
    static let enabledKey = "cursorKeychainEnabled"
    static let deniedKey = "cursorKeychainDenied"
    static let safeStorageService = "Cursor Safe Storage"
    static let accessTokenService = "cursor-access-token"
    /// A fallback token is a bearer read outside Cursor's own refresh; keep it briefly.
    static let fallbackLifetime: TimeInterval = 600
    /// How long a caller waits for an unanswered prompt. The lookup itself keeps running.
    static let promptTimeout: TimeInterval = 120
    private static let envelopePrefix = "cursor-safe-storage:v1:"
    private static let salt = Array("saltysalt".utf8)
    private static let iv = [UInt8](repeating: 0x20, count: kCCBlockSizeAES128)
    private static let rounds: UInt32 = 1_003

    /// `nil` means no answer; otherwise the Keychain status and any returned data.
    typealias SecretReader = @Sendable (String) async -> (status: OSStatus, data: Data?)?

    /// `promptOpen`: the caller stopped waiting while the Keychain dialog is still unanswered.
    enum AccessOutcome: Equatable {
        case ready, denied, notFound, notSignedIn, undecryptable, unavailable, disabled, promptOpen
    }

    /// In-memory key and fallback token, the persisted opt-in and denial, and the one in-flight lookup
    /// shared by every `CursorClient` (usage, activity and plan calibration each build their own).
    final class KeyCache: @unchecked Sendable {
        static let shared = KeyCache()
        let preferences: UserDefaults
        let clock: @Sendable () -> Date
        private let lock = NSLock()
        private var derivedKey: Data?
        private var fallback: (token: String, expiresAt: Date, boundTo: String)?
        private var inFlight: (id: UInt64, task: Task<AccessOutcome, Never>, startedAt: Date)?
        private var nextID: UInt64 = 0
        /// Callers still waiting on the shared lookup; opting out resumes them with `.disabled`.
        private var waiters: [UInt64: @Sendable (AccessOutcome) -> Void] = [:]

        init(preferences: UserDefaults = .standard, clock: @escaping @Sendable () -> Date = { Date() }) {
            self.preferences = preferences
            self.clock = clock
        }

        var enabled: Bool { preferences.bool(forKey: CursorSafeStorage.enabledKey) }
        var denied: Bool { preferences.bool(forKey: CursorSafeStorage.deniedKey) }

        /// Opting out clears the denial, key and fallback under the same lock as `markDenied()` and
        /// `store`, then releases every caller still waiting on the lookup.
        func setEnabled(_ on: Bool) {
            let released: [@Sendable (AccessOutcome) -> Void] = lock.withLock {
                preferences.set(on, forKey: CursorSafeStorage.enabledKey)
                guard !on else { return [] }
                preferences.set(false, forKey: CursorSafeStorage.deniedKey)
                derivedKey = nil
                fallback = nil
                defer { waiters = [:] }
                return Array(waiters.values)
            }
            released.forEach { $0(.disabled) }
        }
        /// Records a denial only while the setting is on. Checked and written under the lock that
        /// `setEnabled` holds, so a denial is never visible with the setting off, not even briefly.
        @discardableResult
        func markDenied() -> Bool {
            lock.withLock {
                guard enabled else { return false }
                preferences.set(true, forKey: CursorSafeStorage.deniedKey)
                return true
            }
        }
        func clearDenied() { preferences.set(false, forKey: CursorSafeStorage.deniedKey) }

        func key() -> Data? { lock.withLock { derivedKey } }
        /// Stores only while the setting is on. `setEnabled(false)` writes the preference before it
        /// clears under the lock, so a prompt answered after opting out never leaves a key behind.
        @discardableResult
        func store(key: Data) -> Bool {
            lock.withLock {
                guard enabled else { return false }
                derivedKey = key
                return true
            }
        }
        /// Clears the key only if it is still the one that failed, never a newer replacement.
        func invalidate(key: Data) { lock.withLock { if derivedKey == key { derivedKey = nil } } }

        @discardableResult
        func store(fallback token: String, expiresAt: Date, boundTo raw: String) -> Bool {
            lock.withLock {
                guard enabled else { return false }
                fallback = (token, expiresAt, raw)
                return true
            }
        }
        func fallbackToken(boundTo raw: String) -> String? {
            let now = clock()
            return lock.withLock {
                guard let current = fallback else { return nil }
                guard now < current.expiresAt else { fallback = nil; return nil }
                return current.boundTo == raw ? current.token : nil
            }
        }
        func dropFallback(matching token: String) {
            lock.withLock { if fallback?.token == token { fallback = nil } }
        }

        func current() -> (task: Task<AccessOutcome, Never>, startedAt: Date)? {
            lock.withLock { inFlight.map { ($0.task, $0.startedAt) } }
        }
        /// Registers a waiter, or returns nil when the setting is already off.
        func addWaiter(_ resume: @escaping @Sendable (AccessOutcome) -> Void) -> UInt64? {
            lock.withLock {
                guard enabled else { return nil }
                nextID += 1
                waiters[nextID] = resume
                return nextID
            }
        }
        var waiterCount: Int { lock.withLock { waiters.count } }
        /// Hands a waiter to exactly one of completion, timeout and opt-out; the claimer resumes it
        /// after unlocking. With `ifPending`, the claim fails once that lookup has finished, so its
        /// answer wins over a late timeout.
        func claimWaiter(_ id: UInt64, ifPending task: Task<AccessOutcome, Never>? = nil)
            -> (@Sendable (AccessOutcome) -> Void)? {
            lock.withLock {
                if let task, inFlight?.task != task { return nil }
                return waiters.removeValue(forKey: id)
            }
        }

        /// Returns the running lookup, or starts one; the task is registered before it can finish and
        /// stays registered until the Keychain call itself returns, even after callers stop waiting.
        /// Returns nil while the setting is off, checked under the lock that `setEnabled` holds, so a
        /// disabled request never leaves work behind that a later opt-in would let through.
        func startOrJoin(_ work: @escaping @Sendable () async -> AccessOutcome) -> Task<AccessOutcome, Never>? {
            lock.withLock {
                guard enabled else { return nil }
                if let running = inFlight { return running.task }
                nextID += 1
                let id = nextID
                let task = Task { [self] in
                    let outcome = await work()
                    lock.withLock { if inFlight?.id == id { inFlight = nil } }
                    return outcome
                }
                inFlight = (id, task, clock())
                return task
            }
        }
    }

    static func isEncryptedToken(_ raw: String) -> Bool {
        raw.hasPrefix("cursor-safe-storage:")
    }

    static func deriveKey(password: String) -> Data? {
        let passwordBytes = Array(password.utf8)
        guard !passwordBytes.isEmpty else { return nil }
        var derived = [UInt8](repeating: 0, count: kCCKeySizeAES128)
        let status = derived.withUnsafeMutableBytes { outBuf in
            passwordBytes.withUnsafeBytes { passBuf in
                salt.withUnsafeBytes { saltBuf in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        passBuf.baseAddress?.assumingMemoryBound(to: Int8.self),
                        passwordBytes.count,
                        saltBuf.baseAddress?.assumingMemoryBound(to: UInt8.self),
                        salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1),
                        rounds,
                        outBuf.baseAddress?.assumingMemoryBound(to: UInt8.self),
                        kCCKeySizeAES128
                    )
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        return Data(derived)
    }

    static func decrypt(_ encoded: String, password: String) -> String? {
        guard let key = deriveKey(password: password) else { return nil }
        return decrypt(encoded, key: key)
    }

    static func decrypt(_ encoded: String, key: Data) -> String? {
        guard key.count == kCCKeySizeAES128,
              encoded.hasPrefix(envelopePrefix) else { return nil }
        let base64 = String(encoded.dropFirst(envelopePrefix.count))
        guard let raw = Data(base64Encoded: base64),
              raw.count > 3,
              raw.prefix(3) == Data("v10".utf8) else { return nil }
        let ciphertext = Data(raw.dropFirst(3))
        guard !ciphertext.isEmpty, ciphertext.count % kCCBlockSizeAES128 == 0 else { return nil }

        var output = [UInt8](repeating: 0, count: ciphertext.count + kCCBlockSizeAES128)
        var decryptedLength = 0
        let status = key.withUnsafeBytes { keyBuf in
            ciphertext.withUnsafeBytes { cipherBuf in
                output.withUnsafeMutableBytes { outBuf in
                    CCCrypt(
                        CCOperation(kCCDecrypt),
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionPKCS7Padding),
                        keyBuf.baseAddress, kCCKeySizeAES128,
                        iv,
                        cipherBuf.baseAddress, ciphertext.count,
                        outBuf.baseAddress, outBuf.count,
                        &decryptedLength
                    )
                }
            }
        }
        guard status == kCCSuccess, decryptedLength > 0, decryptedLength <= output.count else { return nil }
        let trimmed = String(decoding: output.prefix(decryptedLength), as: UTF8.self)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"").union(.whitespacesAndNewlines))
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Decrypts with the cached key; a key that no longer decrypts (Cursor regenerated its item) is dropped.
    static func session(decrypting raw: String, cache: KeyCache) -> CursorSession? {
        guard let key = cache.key() else { return nil }
        if let session = decrypt(raw, key: key).flatMap(CursorSession.init(accessToken:)) { return session }
        cache.invalidate(key: key)
        return nil
    }

    static func setEnabled(_ on: Bool, cache: KeyCache = .shared) { cache.setEnabled(on) }

    /// Background callers wait for a lookup the user already started and never start one. Opting out
    /// releases every waiting caller at once (see `wait`), and no caller waits past `promptTimeout`
    /// from the lookup's start, so a dialog left open does not hold every later refresh for the full timeout.
    static func joinInFlightAccess(cache: KeyCache = .shared, timeout: TimeInterval = promptTimeout) async -> Bool {
        guard cache.enabled, let lookup = cache.current() else { return false }
        let remaining = promptTimeout - cache.clock().timeIntervalSince(lookup.startedAt)
        guard remaining > 0 else { return false }
        return await wait(for: lookup.task, cache: cache, timeout: min(timeout, remaining)) == .ready
    }

    /// The only entry point that may raise a Keychain prompt. Call it solely from an explicit user
    /// action (turning the setting on, or Try Again). Concurrent calls share one lookup.
    /// An unanswered prompt returns `.promptOpen` after `timeout` (never a denial) while the lookup
    /// stays registered, so Try Again joins the open prompt instead of stacking a second one.
    /// `onLateAnswer` then receives that lookup's outcome once the dialog is answered; it runs once
    /// for every call that timed out, so repeated Try Agains on one dialog each get the answer.
    @discardableResult
    static func requestAccess(cache: KeyCache = .shared, reader: @escaping SecretReader = defaultReader,
                              timeout: TimeInterval = promptTimeout,
                              rawToken: @escaping @Sendable () -> String? = {
                                  CursorSession.readValue("cursorAuth/accessToken", from: CursorSession.databaseURL)
                              },
                              onLateAnswer: (@MainActor @Sendable (AccessOutcome) -> Void)? = nil) async -> AccessOutcome {
        guard let task = cache.startOrJoin({ await performAccess(cache: cache, reader: reader, rawToken: rawToken) })
        else { return .disabled }
        let outcome = await wait(for: task, cache: cache, timeout: timeout)
        if outcome == .promptOpen, let onLateAnswer {
            Task { let late = await task.value; await onLateAnswer(late) }
        }
        return outcome
    }

    /// Waits for the shared lookup without cancelling it; the lookup outlives a timed-out waiter.
    /// A timeout while the lookup is still registered means the dialog is still open. Once it has
    /// unregistered the lookup has finished, so its answer resumes the caller instead of the timeout.
    /// Opting out resumes the caller with `.disabled` at once. Each path must claim the waiter first,
    /// so only one of them ever resumes the caller.
    static func wait(for task: Task<AccessOutcome, Never>, cache: KeyCache,
                     timeout: TimeInterval) async -> AccessOutcome {
        await withCheckedContinuation { continuation in
            guard let waiter = cache.addWaiter({ continuation.resume(returning: $0) }) else {
                return continuation.resume(returning: .disabled)
            }
            Task {
                let outcome = await task.value
                cache.claimWaiter(waiter)?(outcome)
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                cache.claimWaiter(waiter, ifPending: task)?(.promptOpen)
            }
        }
    }

    private static func isDenial(_ status: OSStatus) -> Bool {
        status == errSecAuthFailed || status == errSecUserCanceled
    }

    private static func performAccess(cache: KeyCache, reader: SecretReader,
                                      rawToken: () -> String?) async -> AccessOutcome {
        guard cache.enabled else { return .disabled }
        cache.clearDenied()
        // Without a database row there is nothing to decrypt and a fallback is never used.
        guard let raw = rawToken() else { return .notSignedIn }
        guard isEncryptedToken(raw) else { return CursorSession(accessToken: raw) == nil ? .notSignedIn : .ready }
        // An unknown envelope version cannot be helped by any Keychain answer; do not prompt for it.
        guard raw.hasPrefix(envelopePrefix) else { return .undecryptable }

        guard let primary = await reader(safeStorageService) else { return .unavailable }
        // Switched off while the prompt was open: discard the answer, whatever it was.
        guard cache.enabled else { return .disabled }
        if isDenial(primary.status) { return cache.markDenied() ? .denied : .disabled }
        var keyMismatch = false
        if primary.status == errSecSuccess {
            let secret = String(decoding: primary.data ?? Data(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if let key = deriveKey(password: secret), decrypt(raw, key: key).flatMap(CursorSession.init(accessToken:)) != nil {
                return cache.store(key: key) ? .ready : .disabled
            }
            keyMismatch = true
        } else if primary.status != errSecItemNotFound {
            return .unavailable // Interaction not allowed or another failure is not an answer.
        }

        guard let secondary = await reader(accessTokenService) else { return .unavailable }
        guard cache.enabled else { return .disabled }
        if isDenial(secondary.status) { return cache.markDenied() ? .denied : .disabled }
        if secondary.status == errSecItemNotFound { return keyMismatch ? .undecryptable : .notFound }
        guard secondary.status == errSecSuccess else { return .unavailable }
        let token = String(decoding: secondary.data ?? Data(), as: UTF8.self)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"").union(.whitespacesAndNewlines))
        let now = cache.clock()
        guard let session = CursorSession(accessToken: token), session.expiresAt.map({ $0 > now }) ?? true else {
            return .undecryptable
        }
        let expiry = min(now.addingTimeInterval(fallbackLifetime), session.expiresAt ?? .distantFuture)
        return cache.store(fallback: token, expiresAt: expiry, boundTo: raw) ? .ready : .disabled
    }

    /// In-process read, so a macOS grant attaches to AI Meter's code identity, never to a shared tool.
    /// Test builds compile the reader but never call the real Keychain.
    static let defaultReader: SecretReader = { service in
        #if METER_TESTS
        return nil
        #else
        return await readKeychainItem(service)
        #endif
    }

    /// SecItemCopyMatching blocks while macOS shows its prompt. It is awaited to completion so the
    /// single-flight lookup stays registered while the dialog is open; waiters apply the timeout.
    private static func readKeychainItem(_ service: String) async -> (status: OSStatus, data: Data?)? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let query: [String: Any] = [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: service,
                    kSecMatchLimit as String: kSecMatchLimitOne,
                    kSecReturnData as String: true
                ]
                var result: CFTypeRef?
                let status = SecItemCopyMatching(query as CFDictionary, &result)
                continuation.resume(returning: (status, result as? Data))
            }
        }
    }
}

enum CursorUsage {
    /// Maps the dashboard's usage summary: included plan usage for the billing cycle, its Auto/API
    /// split when present, and on-demand spending when enabled with a limit.
    static func report(from data: Data) throws -> UsageReport {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw ProviderError.invalidResponse("Cursor")
        }
        let start = parseTimestamp(root["billingCycleStart"])
        let end = parseTimestamp(root["billingCycleEnd"])
        let minutes = start.flatMap { start in end.map { Int(($0 - start) / 60) } }.flatMap { $0 > 0 ? $0 : nil }
        func window(_ used: Double?) -> RateLimitWindow {
            RateLimitWindow(usedPercent: used, windowDurationMins: minutes, resetsAt: end, periodName: "Billing cycle")
        }
        let individual = root["individualUsage"] as? [String: Any]
        var entries: [UsageEntry] = []
        if let plan = individual?["plan"] as? [String: Any], plan["enabled"] as? Bool != false {
            let total = jsonNumber(plan["totalPercentUsed"]) ?? ratio(plan["used"], plan["limit"])
            if total != nil || plan["limit"] != nil {
                entries.append(UsageEntry(id: "cursor/plan", bucketId: "cursor", bucketName: "Included", window: window(total)))
            }
            if let auto = jsonNumber(plan["autoPercentUsed"]) {
                entries.append(UsageEntry(id: "auto/plan", bucketId: "auto", bucketName: "Auto", window: window(auto)))
            }
            if let api = jsonNumber(plan["apiPercentUsed"]) {
                entries.append(UsageEntry(id: "api/plan", bucketId: "api", bucketName: "API", window: window(api)))
            }
        }
        if let onDemand = individual?["onDemand"] as? [String: Any], onDemand["enabled"] as? Bool == true,
           let used = ratio(onDemand["used"], onDemand["limit"]) {
            entries.append(UsageEntry(id: "on_demand/plan", bucketId: "on_demand", bucketName: "On-demand", window: window(used)))
        }
        guard !entries.isEmpty else { throw ProviderError.invalidResponse("Cursor") }
        // Other devices accept only known Cursor limit IDs, so the missing limit keeps its usual one.
        if !entries.contains(where: { $0.bucketId == "cursor" }) {
            entries.insert(UsageEntry(id: "cursor/plan", bucketId: "cursor", bucketName: "Included", window: window(nil)), at: 0)
        }
        // Past 100%, Cursor keeps serving requests as bonus usage; show how much beyond the plan.
        var details: [UsageDetail] = []
        let plan = individual?["plan"] as? [String: Any]
        let breakdown = plan?["breakdown"] as? [String: Any]
        if let bonus = jsonNumber(breakdown?["bonus"]), bonus > 0 {
            let included = jsonNumber(breakdown?["included"]) ?? jsonNumber(plan?["limit"])
            let multiple = included.flatMap { $0 > 0 ? (bonus + $0) / $0 : nil }
            details.append(UsageDetail(label: "Bonus beyond plan", value: CursorUsage.dollars(bonus)
                + (multiple.map { " · " + String(format: "%.1f×", $0) + " included" } ?? ""), highlight: true,
                help: "Usage Cursor served after included usage ran out, at no extra charge. Included: \(included.map(CursorUsage.dollars) ?? "—"); total value: \(CursorUsage.dollars(bonus + (included ?? 0))). The multiple compares total usage value with the included usage allowance, not the subscription price."))
        }
        if let onDemand = individual?["onDemand"] as? [String: Any], let used = jsonNumber(onDemand["used"]), used > 0 {
            let limit = jsonNumber(onDemand["limit"])
            details.append(UsageDetail(label: "On-demand spend", value: CursorUsage.dollars(used) + (limit.map { " of " + CursorUsage.dollars($0) } ?? ""),
                                       help: "Usage billed beyond the plan this cycle."))
        }
        var promotions: [Promotion] = []
        if let bonus = jsonNumber(breakdown?["bonus"]), bonus > 0 {
            promotions.append(Promotion(id: "cursor/bonus", provider: .cursor, kind: .bonus, title: "Bonus usage",
                                        value: CursorUsage.dollars(bonus) + " beyond plan",
                                        expires: parseTimestamp(root["billingCycleEnd"]).map { Date(timeIntervalSince1970: $0) },
                                        url: URL(string: "https://cursor.com/dashboard?tab=usage"), actionable: false))
        }
        return UsageReport(entries: entries, plan: planLabel(root["membershipType"] as? String), details: details,
                           promotions: promotions)
    }

    /// Request-based plans: `{"gpt-4": {"numRequests": n, "maxRequestUsage": m}, "startOfMonth": ...}`.
    static func legacyReport(from data: Data, now: Date) throws -> UsageReport {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let requests = root["gpt-4"] as? [String: Any],
              let used = ratio(requests["numRequests"], requests["maxRequestUsage"]) else {
            throw ProviderError.invalidResponse("Cursor")
        }
        let start = parseTimestamp(root["startOfMonth"]).map { Date(timeIntervalSince1970: $0) }
        let end = start.flatMap { Calendar(identifier: .gregorian).date(byAdding: .month, value: 1, to: $0) }
        let minutes = start.flatMap { start in end.map { Int($0.timeIntervalSince(start) / 60) } }
        let window = RateLimitWindow(usedPercent: used, windowDurationMins: minutes,
                                     resetsAt: end?.timeIntervalSince1970, periodName: "Billing cycle")
        return UsageReport(entries: [UsageEntry(id: "cursor/requests", bucketId: "cursor", bucketName: "Requests", window: window)])
    }

    static func dollars(_ cents: Double) -> String {
        let value = cents / 100
        return value >= 1_000 ? String(format: "$%.0f", value) : String(format: "$%.2f", value)
    }

    struct Event {
        let date: Date
        let model: String
        let counts: TokenCounts
        let chargedCents: Double?
        var isCloudAgent = false
        var tokenFieldsComplete = false
    }

    /// `usageEventsDisplay` rows: millisecond timestamp, model and `tokenUsage` counts.
    static func events(from data: Data) throws -> (events: [Event], total: Int) {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let rows = root["usageEventsDisplay"] as? [[String: Any]],
              let count = eventCount(root["totalUsageEventsCount"]), let total = Int(exactly: count),
              total >= rows.count else {
            throw ProviderError.invalidResponse("Cursor")
        }
        let events = try rows.map(event)
        return (events, total)
    }

    private static func event(_ row: [String: Any]) throws -> Event {
        guard let time = parseTimestamp(row["timestamp"]),
              row["tokenUsage"] == nil || row["tokenUsage"] is [String: Any],
              row["model"] == nil || row["model"] is String else { throw ProviderError.invalidResponse("Cursor") }
        let usage = row["tokenUsage"] as? [String: Any] ?? [:]
        func tokens(_ key: String) throws -> Int64 {
            guard let value = usage[key] else { return 0 }
            guard let count = eventCount(value) else { throw ProviderError.invalidResponse("Cursor") }
            return count
        }
        let centsValue = row["chargedCents"] is NSNull ? nil : row["chargedCents"]
        let charged = centsValue == nil ? nil : jsonNumber(centsValue)
        guard centsValue == nil || (charged.map { $0.isFinite && $0 >= 0 } ?? false) else { throw ProviderError.invalidResponse("Cursor") }
        let cents = charged ?? 0
        let counts = try TokenCounts(input: tokens("inputTokens"), output: tokens("outputTokens"),
                                     cacheRead: tokens("cacheReadTokens"), cacheWrite: tokens("cacheWriteTokens"),
                                     requests: 1, cents: cents)
        guard [counts.input, counts.output, counts.cacheRead, counts.cacheWrite].allSatisfy({ $0 <= 9_000_000_000_000_000 }),
              counts.total <= 9_000_000_000_000_000 else { throw ProviderError.invalidResponse("Cursor") }
        let model = (row["model"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "unknown"
        let marker = row["cloudAgentId"]
        guard marker == nil || marker is NSNull || marker is String else { throw ProviderError.invalidResponse("Cursor") }
        let cloud = (marker as? String).map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
        let complete = ["inputTokens", "outputTokens", "cacheReadTokens", "cacheWriteTokens"].allSatisfy { usage[$0] != nil }
        return Event(date: Date(timeIntervalSince1970: time), model: model, counts: counts, chargedCents: charged,
                     isCloudAgent: cloud, tokenFieldsComplete: complete)
    }

    /// Dashboard counts can be JSON integers or decimal integer strings; never truncate or clamp.
    private static func eventCount(_ value: Any?) -> Int64? {
        if let text = value as? String, let count = Int64(text), count >= 0 { return count }
        guard let number = jsonNumber(value), number >= 0, number.rounded(.towardZero) == number,
              number < Double(Int64.max) else { return nil }
        return Int64(number)
    }

    private static func ratio(_ used: Any?, _ limit: Any?) -> Double? {
        guard let used = jsonNumber(used), let limit = jsonNumber(limit), limit > 0 else { return nil }
        return used / limit * 100
    }
}
