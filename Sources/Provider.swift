import Foundation
import Darwin

/// A service whose plan limits the meter can display side by side.
enum Provider: String, CaseIterable, Identifiable, Codable {
    case codex, claude, cursor, antigravity

    var id: String { rawValue }

    var name: String {
        switch self {
        case .codex: return "Codex"
        case .claude: return "Claude"
        case .cursor: return "Cursor"
        case .antigravity: return "Antigravity"
        }
    }

    /// Minimum seconds between automatic reads. Claude's usage endpoint rejects frequent polling.
    var refreshInterval: TimeInterval { self == .codex ? 180 : 300 }

    /// Whether this Mac appears to use the provider. Only file existence is checked; it sets the
    /// initial provider selection and never reads account data.
    var detected: Bool {
        switch self {
        case .codex: return true
        case .claude: return FileManager.default.fileExists(atPath: ClaudeCredentials.configDirectory.path)
        case .cursor: return FileManager.default.fileExists(atPath: CursorSession.databaseURL.path)
        case .antigravity: return FileManager.default.fileExists(atPath: "/Applications/Antigravity.app")
            || FileManager.default.fileExists(atPath: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Antigravity.app").path)
        }
    }

    func read() async throws -> UsageReport {
        switch self {
        case .codex: return try UsageSnapshot(data: await CodexClient().readLimits()).report
        case .claude: return try await ClaudeClient().readUsage()
        case .cursor: return try await CursorClient().readUsage()
        case .antigravity: return try await AntigravityClient().readUsage()
        }
    }
}

/// An opaque provider identity is distinct from an email. Preserve the full, case-sensitive
/// Cursor JWT subject namespace; the dashboard's shorter user ID is not an account key.
struct ProviderAccountIdentity: Codable, Equatable {
    enum Kind: String, Codable { case cursorJWTSubject = "cursor_jwt_subject" }
    let provider: Provider
    let kind: Kind
    let value: String

    init?(cursorSubject: String) {
        guard !cursorSubject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        provider = .cursor
        kind = .cursorJWTSubject
        value = cursorSubject
    }

    private enum CodingKeys: String, CodingKey { case provider, kind, value }
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let provider = try fields.decode(Provider.self, forKey: .provider)
        let kind = try fields.decode(Kind.self, forKey: .kind)
        let value = try fields.decode(String.self, forKey: .value)
        guard provider == .cursor, kind == .cursorJWTSubject,
              let identity = Self(cursorSubject: value) else {
            throw DecodingError.dataCorruptedError(forKey: .value, in: fields, debugDescription: "Unsupported account identity")
        }
        self = identity
    }

    var key: String { "cursor-subject-v1/\(value.utf8.count):\(value)" }
    var label: String {
        let abbreviated = value.count > 24 ? String(value.prefix(8)) + "…" + String(value.suffix(8)) : value
        return "Cursor account · " + abbreviated
    }
    /// Expand colliding display abbreviations without changing opaque identity keys.
    /// Resolve once against all captured accounts so scope changes retain their labels.
    static func displayLabels(for identities: [Self]) -> [String: String] {
        let unique = Dictionary(identities.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        var prefixCounts = unique.mapValues { _ in 8 }
        func label(_ identity: Self) -> String {
            let prefix = prefixCounts[identity.key] ?? 8
            let value = identity.value
            let text = value.count > prefix + 8 ? String(value.prefix(prefix)) + "…" + String(value.suffix(8)) : value
            return "Cursor account · " + text
        }
        var labels = unique.mapValues(label)
        while true {
            let collisions = Dictionary(grouping: labels, by: { $0.value }).values.filter { $0.count > 1 }
            guard !collisions.isEmpty else { return labels }
            var changed = false
            for key in collisions.flatMap({ $0.map(\.key) }) {
                guard let identity = unique[key], let count = prefixCounts[key], count < identity.value.count else { continue }
                prefixCounts[key] = min(identity.value.count, count + 4)
                changed = true
            }
            guard changed else { return labels }
            labels = unique.mapValues(label)
        }
    }
    var snapshot: [String: Any] { ["provider": provider.rawValue, "kind": kind.rawValue, "value": value] }
}

/// Shared identity policy for local planning, labels, and history. Existing email/workspace
/// identities remain byte-identical for legacy readings. Verified Claude readings use the account and
/// organization pair. Peer Cursor identity support is deliberately not implied.
func verifiedAccountIdentity(_ provider: Provider, report: UsageReport) -> String? {
    if provider == .cursor {
        guard report.sourceDevice == nil, let identity = report.accountIdentity,
              identity.provider == .cursor else { return nil }
        return identity.key
    }
    guard report.account?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else { return nil }
    return provider == .claude ? CachedAccount.quotaIdentity(report) : CachedAccount.identity(report)
}

/// Credentials exist only in this ephemeral receipt, never in a report/cache/snapshot.
/// The validator must run synchronously immediately before publication and callbacks.
struct ProviderRead {
    let report: UsageReport
    private let validate: () throws -> Void
    init(report: UsageReport, validate: @escaping () throws -> Void = {}) {
        self.report = report
        self.validate = validate
    }
    func validatePublication() throws { try validate() }
}

/// Provider-neutral quota windows for one account. The first entry's bucket is the main limit.
struct UsageReport {
    var entries: [UsageEntry]
    /// Numeric, account-bound evidence for local plan-yield estimates; never activity text.
    var planYieldReading: PlanYieldReading? = nil
    var planYieldScopes: [String: PlanYieldScope] = [:]
    /// Native organization/workspace identifiers used only to match usage metadata.
    var calibrationOrganizationID: String? = nil
    var calibrationAccountID: String? = nil
    /// Hash of the exact local Antigravity enum-to-quota mapping; never raw model/account data.
    var antigravityMappingFingerprint: String? = nil
    var plan: String? = nil
    /// Claude Code's saved organization metadata, when it belongs to the identified login. For Codex,
    /// `accountType` is the plan class from `codexAccountKind` and `workspace` stays nil.
    var accountType: String? = nil
    var workspace: String? = nil
    var availableResetCount: Int? = nil
    /// The signed-in account's email, when the provider reports one.
    var account: String? = nil
    /// Verified opaque identity from an authenticated local read; never an email or credential.
    var accountIdentity: ProviderAccountIdentity? = nil
    /// Extra facts shown under the windows, such as Cursor's bonus usage.
    var details: [UsageDetail] = []
    /// Credits, banked resets and bonuses the account can use or is receiving.
    var promotions: [Promotion] = []
    var codexCredits: CodexCredits? = nil
    /// Claude's account UUID, when the reading came from an identified sign-in. It lets another
    /// device match the account Claude Desktop is signed in with.
    var accountUuid: String? = nil
    /// The actual quota observation time, including retained Desktop and peer readings.
    /// Receiving a report later never advances this clock.
    var observedAt: Date? = nil
    /// A non-API quota source keeps its actual observation clock and never trains API yields.
    var quotaSource: String? = nil
    /// An announcement newer than this observation invalidates capacity without changing raw windows.
    var announcedResetAt: Date? = nil
    var quotaUnconfirmed = false
    var quotaUnconfirmedAt: Date? = nil
    var awaitsAnnouncedReset: Bool {
        announcedResetAt.map { reset in observedAt.map { $0 < reset } ?? true } ?? false
    }
    var permitsQuotaSampling: Bool { quotaSource == nil && !quotaUnconfirmed && !awaitsAnnouncedReset && sourceDevice == nil && !sourceUnavailable }
    var sourceDevice: String? = nil
    /// Retained windows whose source or current sign-in could not be confirmed.
    var sourceUnavailable = false
    /// Set when `plan` is the user's correction from overrides.json; `reportedPlan` is then the plan the
    /// provider itself reported (nil when it reported none), so caches can keep it and drop a removed correction.
    var planCorrected = false
    var reportedPlan: String? = nil

    var claudeOwnerKey: String? {
        ClaudeQuotaOwner.ownerKey(account: accountUuid, organization: calibrationOrganizationID)
    }

    var preferredEntry: UsageEntry? {
        // Antigravity reports separate model allowances, rather than shared account windows.
        entries.first?.bucketId == Provider.antigravity.rawValue
            ? mostAvailableModelEntry(entries) : mainLimitEntry(entries)
    }

    /// The plan the provider itself reported, whether or not a correction is shown.
    var providerPlan: String? { planCorrected ? reportedPlan : plan }

    /// Shows `correct(providerPlan, account)` while keeping the provider's plan, so a correction removed later
    /// does not outlive itself in a cache.
    mutating func applyPlanCorrection(_ correct: (_ plan: String?, _ email: String?) -> String?) {
        let original = providerPlan
        let shown = correct(original, account)
        planCorrected = shown != original
        reportedPlan = planCorrected ? original : nil
        plan = shown
    }
}

/// Something extra an account can use: a credit, a banked reset, bonus usage or an announced reset.
struct Promotion: Identifiable, Equatable, Codable {
    enum Kind: String, Codable { case credit, reset, bonus, announcement }
    let id: String
    let provider: Provider
    let kind: Kind
    let title: String
    let value: String
    var expires: Date? = nil
    var date: Date? = nil
    var url: URL? = nil
    /// Whether it can still be claimed or applied (credits, banked resets), as opposed to news.
    var actionable = true
}

struct UsageDetail: Equatable {
    let label: String
    let value: String
    var highlight = false
    var help: String? = nil
}

extension UsageSnapshot {
    var report: UsageReport {
        let email = account?.email?.trimmingCharacters(in: .whitespacesAndNewlines)
        var promotions: [Promotion] = []
        if let count = availableResetCount, count > 0 {
            promotions.append(Promotion(id: "codex/banked-resets", provider: .codex, kind: .reset,
                                        title: "Banked resets", value: "\(count) available",
                                        url: URL(string: "https://chatgpt.com/codex/settings/usage")))
        }
        if let credits = codexCredits, credits.actionable {
            promotions.append(Promotion(id: "codex/usage-credits", provider: .codex, kind: .credit,
                                        title: "Codex credits", value: credits.label,
                                        url: URL(string: "https://chatgpt.com/codex/settings/usage")))
        }
        let details = [UsageDetail(label: "Codex credits", value: CodexCredits.text(codexCredits, stale: false),
                                  help: "Provider-reported usage credits, separate from banked usage-limit resets. Credit units are not a currency or a token quota.")]
        let rawPlan = account?.planType ?? buckets.first?.planType
        var report = UsageReport(entries: windows,
                           plan: planLabel(rawPlan),
                           accountType: codexAccountKind(rawPlan),
                           availableResetCount: availableResetCount,
                           account: email?.isEmpty == false ? email : nil,
                           details: details, promotions: promotions, codexCredits: codexCredits)
        report.calibrationAccountID = accountID
        report.planYieldScopes = Dictionary(uniqueKeysWithValues: windows.map { entry in
            (entry.id, entry.bucketId == "codex" ? .all : .unsupported("Token membership for this quota alias is unavailable"))
        })
        return report
    }
}

/// Human-readable plan names such as `prolite` → "Pro Lite" or `pro_plus` → "Pro+".
func planLabel(_ raw: String?) -> String? {
    guard let raw = raw?.lowercased(), !raw.isEmpty, raw != "unknown" else { return nil }
    switch raw {
    case "pro_plus", "proplus", "pro+": return "Pro+"
    case "prolite": return "Pro Lite"
    case "free_trial": return "Trial"
    case "edu_plus": return "Edu Plus"
    case "edu_pro": return "Edu Pro"
    default:
        if raw.hasPrefix("enterprise") || raw == "ent26" { return "Enterprise" }
        if raw.hasPrefix("self_serve_business") { return "Business" }
        return raw.split(separator: "_").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }
}

/// Codex reports no workspace name or ID, so a personal ChatGPT login and a Team, Business, Enterprise or Edu
/// workspace login on the same email are told apart by plan class: "personal" or "workspace". Two workspaces of
/// one class on the same email still share an identity. Accepts raw plan types and `planLabel` output; an
/// unrecognized plan stays unclassified (nil), which keeps the email-only identity.
func codexAccountKind(_ plan: String?) -> String? {
    guard let plan else { return nil }
    let key = plan.lowercased().filter { $0.isLetter || $0.isNumber }
    switch key {
    case "free", "go", "plus", "pro", "prolite", "promax", "proplus": return "personal"
    case "team", "business", "ent26", "edu", "eduplus", "edupro": return "workspace"
    default:
        return key.hasPrefix("enterprise") || key.hasPrefix("selfservebusiness") ? "workspace" : nil
    }
}

enum ProviderError: LocalizedError {
    case network(String)
    case invalidResponse(String)
    case requestFailed(String)

    var errorDescription: String? {
        switch self {
        case .network(let name): return "Could not reach \(name). Check your connection."
        case .invalidResponse(let name): return "\(name) returned an unrecognized usage response."
        case .requestFailed(let name): return "Could not read \(name) usage. Try again shortly."
        }
    }
}

/// Parses ISO 8601 text (with or without fractional seconds) or epoch seconds/milliseconds.
func parseTimestamp(_ value: Any?) -> Double? {
    if let number = numericValue(value) { return epochSeconds(number) }
    guard let text = value as? String, !text.isEmpty else { return nil }
    // Anything shaped like an ISO date is decided by the strict parser; the formatter fallback
    // below is lenient (it accepts month 13 or trailing text).
    let utf8 = Array(text.utf8.prefix(11))
    if utf8.count == 11, utf8[4] == 45, utf8[7] == 45, utf8[10] == 84 {
        if let fast = fastISO8601(text) { return fast }
        guard text.count <= 10 + 1 + 8 else { return nil }
    }
    if let number = Double(text) { return epochSeconds(number) }
    // Second precision is enough; formatters disagree about fractional digit counts.
    let trimmed = text.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
    return ISO8601DateFormatter().date(from: trimmed)?.timeIntervalSince1970
}

/// `YYYY-MM-DDTHH:MM:SS[.fff…](Z|±HH:MM)` without formatters or regexes: the log scanner calls
/// this once per transcript line.
private func fastISO8601(_ text: String) -> Double? {
    let bytes = Array(text.utf8)
    guard bytes.count >= 20, bytes[4] == 45, bytes[7] == 45, bytes[10] == 84 || bytes[10] == 32,
          bytes[13] == 58, bytes[16] == 58 else { return nil }
    func number(_ start: Int, _ length: Int) -> Int? {
        var value = 0
        for index in start..<(start + length) {
            let digit = Int(bytes[index]) - 48
            guard digit >= 0, digit <= 9 else { return nil }
            value = value * 10 + digit
        }
        return value
    }
    guard let year = number(0, 4), let month = number(5, 2), let day = number(8, 2),
          let hour = number(11, 2), let minute = number(14, 2), let second = number(17, 2),
          (1...12).contains(month), (1...31).contains(day), hour < 24, minute < 60, second < 61 else { return nil }
    var index = 19
    // Fractional seconds are skipped: second precision is all the app uses.
    if index < bytes.count, bytes[index] == 46 {
        index += 1
        while index < bytes.count, bytes[index] >= 48, bytes[index] <= 57 { index += 1 }
    }
    var offset = 0
    if index < bytes.count {
        if bytes[index] == 90 { index += 1 }
        else if bytes[index] == 43 || bytes[index] == 45, index + 6 <= bytes.count, bytes[index + 3] == 58,
                let hours = number(index + 1, 2), let minutes = number(index + 4, 2) {
            offset = (hours * 3_600 + minutes * 60) * (bytes[index] == 43 ? 1 : -1)
            index += 6
        } else { return nil }
    }
    guard index == bytes.count else { return nil }
    // Days from civil (Howard Hinnant), exact for the proleptic Gregorian calendar.
    let y = month <= 2 ? year - 1 : year
    let era = (y >= 0 ? y : y - 399) / 400
    let yoe = y - era * 400
    let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
    let days = era * 146_097 + doe - 719_468
    return Double(days * 86_400 + hour * 3_600 + minute * 60 + second - offset)
}

private func epochSeconds(_ value: Double) -> Double? {
    guard value.isFinite, value > 0 else { return nil }
    return value > 100_000_000_000 ? value / 1_000 : value
}

func jsonNumber(_ value: Any?) -> Double? {
    guard let double = numericValue(value), double.isFinite else { return nil }
    return double
}

/// JSON numbers only. `is Bool` is not enough: bridging lets any NSNumber 0 or 1 pass as Bool.
private func numericValue(_ value: Any?) -> Double? {
    guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
    return number.doubleValue
}

enum ProviderHTTP {
    /// Only response metadata needed for retry policy; no account data or credentials.
    struct Response {
        let data: Data
        let status: Int
        var retryAfter: String? = nil
        var serverDate: String? = nil
    }
    /// A single GET without cookies, caches or redirects, so credentials never reach another host.
    static func get(_ url: URL, headers: [String: String], service: String, maximumBytes: Int = 1_048_576) async throws -> (Data, Int) {
        let response = try await send(URLRequest(url: url), headers: headers, service: service, maximumBytes: maximumBytes)
        return (response.data, response.status)
    }

    static func getResponse(_ url: URL, headers: [String: String], service: String,
                            maximumBytes: Int = 1_048_576) async throws -> Response {
        try await send(URLRequest(url: url), headers: headers, service: service, maximumBytes: maximumBytes,
                       preserveRateLimitMetadata: true)
    }

    static func post(_ url: URL, json: [String: Any], headers: [String: String], service: String) async throws -> (Data, Int) {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = try? JSONSerialization.data(withJSONObject: json)
        var headers = headers
        headers["Content-Type"] = "application/json"
        let response = try await send(request, headers: headers, service: service)
        return (response.data, response.status)
    }

    private static func send(_ original: URLRequest, headers: [String: String], service: String,
                             maximumBytes: Int = 1_048_576, preserveRateLimitMetadata: Bool = false) async throws -> Response {
        var request = original
        request.timeoutInterval = 20
        request.httpShouldHandleCookies = false
        for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 25
        let session = URLSession(configuration: configuration, delegate: RefuseRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let data: Data
        let response: URLResponse
        do { (data, response) = try await session.data(for: request) }
        catch is CancellationError { throw CancellationError() }
        catch { throw ProviderError.network(service) }
        return try normalize(data: data, response: response, service: service, maximumBytes: maximumBytes,
                             preserveRateLimitMetadata: preserveRateLimitMetadata)
    }

    /// Normalize the actual URLSession result before exposing it to provider clients.
    static func normalize(data: Data, response: URLResponse, service: String, maximumBytes: Int,
                          preserveRateLimitMetadata: Bool = false) throws -> Response {
        guard let http = response as? HTTPURLResponse else { throw ProviderError.invalidResponse(service) }
        // Claude's cooldown needs status and retry headers even if a 429 body exceeds the limit.
        // Discard that body completely; legacy tuple callers still reject every oversized response.
        let body: Data
        if data.count <= maximumBytes { body = data }
        else if preserveRateLimitMetadata && http.statusCode == 429 { body = Data() }
        else { throw ProviderError.invalidResponse(service) }
        return Response(data: body, status: http.statusCode,
                        retryAfter: http.value(forHTTPHeaderField: "Retry-After"),
                        serverDate: http.value(forHTTPHeaderField: "Date"))
    }

    private final class RefuseRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}

enum ProcessRunner {
    enum Failure: LocalizedError {
        case timedOut
        case outputTooLarge

        var errorDescription: String? {
            switch self {
            case .timedOut: return "The helper timed out. Try again shortly."
            case .outputTooLarge: return "The helper returned too much output."
            }
        }
    }

    /// Runs a short-lived helper with bounded output, cancellation and a hard termination deadline.
    static func run(_ executable: URL, _ arguments: [String], timeout: TimeInterval,
                    currentDirectory: URL? = nil, environment: [String: String]? = nil,
                    maximumOutputBytes: Int = 4_194_304) async throws -> (status: Int32, output: Data) {
        let invocation = Invocation(executable, arguments, timeout: timeout, currentDirectory: currentDirectory,
                                    environment: environment, maximumOutputBytes: maximumOutputBytes)
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { invocation.start($0) }
        }, onCancel: { invocation.cancel() })
    }

    /// All process/pipe state is serialized here. No worker blocks waiting for exit or pipe EOF:
    /// descendants may inherit stdout, and a helper may ignore TERM. KILL follows after 200 ms.
    private final class Invocation: @unchecked Sendable {
        typealias Output = (status: Int32, output: Data)
        private let queue = DispatchQueue(label: "ai-meter.helper", qos: .utility)
        private let process = Process()
        private let pipe = Pipe()
        private let timeout: TimeInterval
        private let maximumOutputBytes: Int
        private var continuation: CheckedContinuation<Output, Error>?
        private var reader: DispatchSourceRead?
        private var output = Data()
        private var exitStatus: Int32?
        private var eof = false
        private var cancelled = false
        private var stopping = false
        private var completed = false

        init(_ executable: URL, _ arguments: [String], timeout: TimeInterval, currentDirectory: URL?,
             environment: [String: String]?, maximumOutputBytes: Int) {
            self.timeout = timeout.isFinite ? max(0, timeout) : 0
            self.maximumOutputBytes = max(0, maximumOutputBytes)
            process.executableURL = executable
            process.arguments = arguments
            process.currentDirectoryURL = currentDirectory
            process.environment = environment
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
        }

        func start(_ continuation: CheckedContinuation<Output, Error>) {
            queue.async {
                self.continuation = continuation
                if self.cancelled { self.finish(.failure(CancellationError())); return }
                self.launch()
            }
        }

        func cancel() {
            queue.async {
                self.cancelled = true
                if self.continuation != nil { self.stop(CancellationError()) }
            }
        }

        private func launch() {
            let handle = pipe.fileHandleForReading
            let descriptor = handle.fileDescriptor
            let flags = fcntl(descriptor, F_GETFL)
            guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0 else {
                finish(.failure(POSIXError(.EIO))); return
            }
            process.terminationHandler = { [weak self] child in
                guard let self else { return }
                self.queue.async {
                    self.exitStatus = child.terminationStatus
                    self.completeIfReady()
                }
            }
            do { try process.run() }
            catch { finish(.failure(error)); return }
            try? pipe.fileHandleForWriting.close()
            let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
            source.setEventHandler { [weak self] in self?.drain() }
            source.setCancelHandler { try? handle.close() }
            reader = source
            source.resume()
            queue.asyncAfter(deadline: .now() + timeout) { [weak self] in self?.stop(Failure.timedOut) }
        }

        private func drain() {
            guard !completed && !stopping && !eof else { return }
            var buffer = [UInt8](repeating: 0, count: 16_384)
            // Yield between bounded batches so a continuously writing helper cannot starve its timer.
            for _ in 0..<16 {
                let count = Darwin.read(pipe.fileHandleForReading.fileDescriptor, &buffer, buffer.count)
                if count == 0 { eof = true; reader?.cancel(); completeIfReady(); return }
                if count < 0 {
                    if errno == EINTR { continue }
                    if errno != EAGAIN && errno != EWOULDBLOCK { stop(POSIXError(.EIO)) }
                    return
                }
                guard count <= maximumOutputBytes - output.count else { stop(Failure.outputTooLarge); return }
                output.append(contentsOf: buffer.prefix(count))
            }
        }

        private func completeIfReady() {
            guard !stopping, eof, let exitStatus else { return }
            finish(.success((exitStatus, output)))
        }

        private func stop(_ error: Error) {
            guard !completed && !stopping else { return }
            stopping = true
            if process.isRunning { process.terminate() }
            reader?.cancel()
            queue.asyncAfter(deadline: .now() + 0.2) {
                if self.process.isRunning { Darwin.kill(self.process.processIdentifier, SIGKILL) }
                self.finish(.failure(error))
            }
        }

        private func finish(_ result: Result<Output, Error>) {
            guard !completed else { return }
            completed = true
            process.terminationHandler = nil
            if let reader { reader.cancel() }
            else { try? pipe.fileHandleForReading.close() }
            reader = nil
            try? pipe.fileHandleForWriting.close()
            let pending = continuation
            continuation = nil
            pending?.resume(with: result)
        }
    }
}
