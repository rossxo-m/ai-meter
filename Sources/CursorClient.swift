import Foundation
import Darwin
import SQLite3

/// Reads Cursor plan usage with the Cursor app's own sign-in, the same session its dashboard uses.
/// The token stays in memory for a single request; it is never refreshed, stored or logged.
struct CursorClient {
    static let summaryEndpoint = URL(string: "https://cursor.com/api/usage-summary")!

    typealias SessionLoader = (CursorSession.ReadMode) throws -> CursorSession
    typealias Transport = (URL, [String: String]) async throws -> (Data, Int)
    typealias PostTransport = (URL, [String: Any], [String: String]) async throws -> (Data, Int)
    var loadSession: SessionLoader = { try CursorSession.load(mode: $0) }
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

    func readForPublication(now: Date = Date()) async throws -> ProviderRead {
        try Task.checkCancellation()
        let session = try loadSession(.request)
        return try await readForPublication(session: session, now: now)
    }

    /// Allows a bounded metadata read to bracket its requests with the same exact sign-in.
    func readForPublication(session: CursorSession, now: Date) async throws -> ProviderRead {
        try Task.checkCancellation()
        if let expiry = session.expiresAt, expiry <= now {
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
        case 401, 403: throw CursorClientError.loginExpired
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
        case 401, 403: throw CursorClientError.loginExpired
        default: throw ProviderError.requestFailed("Cursor")
        }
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
        let session = try loadSession(.request)
        if let expiry = session.expiresAt, expiry <= now { throw CursorClientError.loginExpired }
        let start = since(session.subject)
        guard start <= now, start.timeIntervalSince1970.isFinite, now.timeIntervalSince1970.isFinite,
              abs(start.timeIntervalSince1970) < 9_000_000_000_000,
              abs(now.timeIntervalSince1970) < 9_000_000_000_000 else { throw CursorClientError.activityIncomplete }
        let queryStart = ActivityLedger.replacementFetchStart(since: start)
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
                if status == 401 || status == 403 { throw CursorClientError.loginExpired }
                throw ProviderError.requestFailed("Cursor")
            }
            let (events, total) = try CursorUsage.events(from: data)
            if page == 1 { expected = total }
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
        let session = try CursorSession.load()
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
    case loginExpired
    case activityIncomplete
    case sessionChanged(ProviderAccountIdentity)

    var invalidatesLiveReading: Bool {
        switch self { case .notSignedIn, .loginExpired, .sessionChanged: return true; case .activityIncomplete: return false }
    }
    var invalidatedIdentity: ProviderAccountIdentity? {
        if case .sessionChanged(let identity) = self { return identity }
        return nil
    }

    var errorDescription: String? {
        switch self {
        case .notSignedIn: return "Sign in to the Cursor app to read plan usage."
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

    static func load(from database: URL = databaseURL, mode: ReadMode = .request) throws -> CursorSession {
        guard let token = readValue("cursorAuth/accessToken", from: database, mode: mode),
              let session = CursorSession(accessToken: token) else { throw CursorClientError.notSignedIn }
        return session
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
