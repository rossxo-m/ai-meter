import Foundation
import Combine
import Darwin
import CoreFoundation

/// Metadata-only, independent source observations. No lane arithmetic is defined here.
struct UsageSourceAccount: Codable, Equatable {
    var email: String?
    var subject: String?
    var plan: String?
    var plan_class: String?
    var key: String { [email ?? "", subject ?? "", plan_class ?? ""].map { "\($0.utf8.count):\($0)" }.joined() }
    var label: String { (email ?? subject ?? "Account unassigned") + (plan_class.map { " · " + $0 } ?? "") }
}
struct UsageSourcePeriod: Codable, Equatable {
    var start: Double?
    var end: Double?
    var label: String?
    var key: String {
        let parts = start != nil && end != nil ? [String(start!), String(end!)] : [label ?? ""]
        return parts.map { "\($0.utf8.count):\($0)" }.joined()
    }
}
struct UsageSourceTokens: Codable, Equatable {
    var basis: String
    var input: Int64?
    var output: Int64?
    var cache_read: Int64?
    var cache_write: Int64?
    var total: Int64?
}
struct UsageSourceMoney: Codable, Equatable {
    var currency: String
    var micros: Int64
}
struct UsageSourceReport: Codable, Equatable, Identifiable {
    var report_id: String
    var provider: String
    var account: UsageSourceAccount
    var lane: String
    var source_label: String
    var model: String?
    var period: UsageSourcePeriod
    var observed_at: Double
    var tokens: UsageSourceTokens?
    var reported_cost: UsageSourceMoney?
    var estimated_cost: UsageSourceMoney?
    var credits_micros: Int64?
    var attribution: String
    var coverage: String
    /// Pricing needs every disjoint category; neither provider totals nor partial counts imply a blend.
    var priceCounts: TokenCounts? {
        guard model != nil, let tokens, tokens.basis == "disjoint-v1", let input = tokens.input, let output = tokens.output,
              let read = tokens.cache_read, let write = tokens.cache_write else { return nil }
        return TokenCounts(input: input, output: output, cacheRead: read, cacheWrite: write)
    }
    var id: String { [provider, account.key, lane, report_id, period.key].map { "\($0.utf8.count):\($0)" }.joined() }
}
struct UsageSourceRow: Identifiable {
    var report: UsageSourceReport
    var origin: String
    var account_key: String
    var account_label: String
    var note: String?
    var observed_at_known = true
    var id: String { origin + ":" + account_key + ":" + report.id }
}
struct UsageSourceStatus: Identifiable {
    var provider: String
    var lane: String
    var state: String
    var reason: String
    var id: String { provider + "/" + lane }
}

enum UsageSourceFailure: LocalizedError {
    case invalid, capacity, busy, conflict, storage
    var errorDescription: String? {
        switch self {
        case .invalid: return "Invalid usage report. Use schema ai-meter.usage-report/1, supported metadata fields and valid quantities. Existing reports are unchanged."
        case .capacity: return "Usage report storage limit reached (4 MiB per import, 1,000 reports per import, 64 MiB saved). Existing reports are unchanged."
        case .busy: return "Usage reports are busy in another process. Try importing again."
        case .conflict: return "This report conflicts with a saved version. Corrections need a newer observed_at value. Existing reports are unchanged."
        case .storage: return "Could not read or save usage reports. Check local file access and available space, then try again. Saved reports are preserved."
        }
    }
}

enum UsageSourceImport {
    static let schema = "ai-meter.usage-report/1"
    static let maximumInteger: Int64 = 9_007_199_254_740_991
    static let providers = ["codex", "claude", "cursor", "antigravity", "openai_api", "anthropic_api", "gemini_api"]
    static let lanes = ["local", "cloud", "account"]
    struct Document: Codable { var schema = UsageSourceImport.schema; var reports: [UsageSourceReport] }

    /// Whitelisting occurs before decoding, including every nested object. Raw JSON never persists.
    static func parse(_ data: Data, durable: Bool = false) throws -> [UsageSourceReport] {
        guard data.count <= (durable ? 64 : 4) * 1_024 * 1_024 else { throw UsageSourceFailure.capacity }
        guard let root = try? JSONSerialization.jsonObject(with: data),
              let object = root as? [String: Any] else { throw UsageSourceFailure.invalid }
        try keys(object, ["schema", "reports"])
        guard object["schema"] as? String == schema, let raw = object["reports"] as? [[String: Any]],
              durable || raw.count <= 1_000 else { throw UsageSourceFailure.invalid }
        let reports = try raw.map(parseReport)
        guard Set(reports.map(\.id)).count == reports.count else { throw UsageSourceFailure.invalid }
        return reports
    }
    private static func keys(_ object: [String: Any], _ allowed: Set<String>) throws {
        guard Set(object.keys).isSubset(of: allowed) else { throw UsageSourceFailure.invalid }
    }
    private static func value(_ object: [String: Any], _ key: String) -> Any? {
        guard let value = object[key], !(value is NSNull) else { return nil }; return value
    }
    private static func string(_ object: [String: Any], _ key: String, max: Int = 256, required: Bool = false) throws -> String? {
        guard let raw = value(object, key) else {
            if required { throw UsageSourceFailure.invalid }; return nil
        }
        guard let text = raw as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              text.utf8.count <= max,
              !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { throw UsageSourceFailure.invalid }
        return text
    }
    private static func number(_ object: [String: Any], _ key: String, required: Bool = false) throws -> Double? {
        guard let raw = value(object, key) else { if required { throw UsageSourceFailure.invalid }; return nil }
        guard let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              n.doubleValue.isFinite, n.doubleValue >= 0, n.doubleValue <= 1e11 else { throw UsageSourceFailure.invalid }
        return n.doubleValue
    }
    private static func integer(_ object: [String: Any], _ key: String, required: Bool = false) throws -> Int64? {
        guard let raw = value(object, key) else { if required { throw UsageSourceFailure.invalid }; return nil }
        guard let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              !["f", "d"].contains(String(cString: n.objCType)), n.doubleValue.isFinite,
              n.doubleValue >= 0, n.doubleValue <= Double(maximumInteger),
              n.doubleValue.rounded(.towardZero) == n.doubleValue else { throw UsageSourceFailure.invalid }
        return n.int64Value
    }
    private static func object(_ parent: [String: Any], _ key: String, required: Bool = false) throws -> [String: Any]? {
        guard let raw = value(parent, key) else { if required { throw UsageSourceFailure.invalid }; return nil }
        guard let object = raw as? [String: Any] else { throw UsageSourceFailure.invalid }; return object
    }
    private static func choice(_ parent: [String: Any], _ key: String, _ choices: [String]) throws -> String {
        guard let text = try string(parent, key, required: true), choices.contains(text) else { throw UsageSourceFailure.invalid }; return text
    }
    private static func money(_ parent: [String: Any], _ key: String) throws -> UsageSourceMoney? {
        guard let fields = try object(parent, key) else { return nil }
        try keys(fields, ["currency", "micros"])
        let currency = try string(fields, "currency", max: 3, required: true)!
        guard currency.utf8.count == 3, currency.utf8.allSatisfy({ (65...90).contains($0) }) else { throw UsageSourceFailure.invalid }
        return UsageSourceMoney(currency: currency, micros: try integer(fields, "micros", required: true)!)
    }
    private static func tokenCounts(_ parent: [String: Any]) throws -> UsageSourceTokens? {
        guard let fields = try object(parent, "tokens") else { return nil }
        try keys(fields, ["basis", "input", "output", "cache_read", "cache_write", "total"])
        let result = try UsageSourceTokens(basis: choice(fields, "basis", ["disjoint-v1", "provider-total", "unknown"]),
            input: integer(fields, "input"), output: integer(fields, "output"), cache_read: integer(fields, "cache_read"),
            cache_write: integer(fields, "cache_write"), total: integer(fields, "total"))
        let parts = [result.input, result.output, result.cache_read, result.cache_write].compactMap { $0 }
        guard result.basis != "provider-total" || (parts.isEmpty && result.total != nil) else { throw UsageSourceFailure.invalid }
        if result.basis == "disjoint-v1" {
            let sum = parts.reduce(Int64(0), +)
            guard sum <= maximumInteger, result.total.map({ parts.count == 4 ? $0 == sum : $0 >= sum }) ?? true else { throw UsageSourceFailure.invalid }
        }
        return result
    }
    private static func parseReport(_ raw: [String: Any]) throws -> UsageSourceReport {
        try keys(raw, ["report_id", "provider", "account", "lane", "source_label", "model", "period", "observed_at", "tokens", "reported_cost", "estimated_cost", "credits_micros", "attribution", "coverage"])
        let provider = try choice(raw, "provider", providers)
        let a = try object(raw, "account", required: true)!
        try keys(a, provider == "codex" ? ["email", "plan", "plan_class"] : ["email", "subject", "plan", "plan_class"])
        let account = try UsageSourceAccount(email: string(a, "email", max: 320, required: provider == "codex")?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), subject: string(a, "subject"), plan: string(a, "plan", max: 120), plan_class: string(a, "plan_class"))
        guard account.email.map({ !$0.isEmpty && $0.utf8.count <= 320 }) ?? true,
              account.email != nil || account.subject != nil,
              account.plan_class.map({ ["personal", "workspace"].contains($0) }) ?? true else { throw UsageSourceFailure.invalid }
        let p = try object(raw, "period", required: true)!
        try keys(p, ["start", "end", "label"])
        let period = try UsageSourcePeriod(start: number(p, "start"), end: number(p, "end"), label: string(p, "label"))
        if let start = period.start, let end = period.end { guard end > start else { throw UsageSourceFailure.invalid } }
        else { guard period.start == nil, period.end == nil, period.label != nil else { throw UsageSourceFailure.invalid } }
        let lane = try choice(raw, "lane", lanes), attribution = try choice(raw, "attribution", ["explicit", "cloud_agent", "unallocated"])
        guard lane != "cloud" || attribution != "unallocated" else { throw UsageSourceFailure.invalid }
        return try UsageSourceReport(report_id: string(raw, "report_id", required: true)!, provider: provider, account: account,
            lane: lane, source_label: string(raw, "source_label", max: 120, required: true)!, model: string(raw, "model"), period: period,
            observed_at: number(raw, "observed_at", required: true)!, tokens: tokenCounts(raw), reported_cost: money(raw, "reported_cost"),
            estimated_cost: money(raw, "estimated_cost"), credits_micros: integer(raw, "credits_micros"), attribution: attribution,
            coverage: choice(raw, "coverage", ["observed", "partial", "complete"]))
    }
    static func merge(_ incoming: [UsageSourceReport], into saved: [UsageSourceReport]) throws -> [UsageSourceReport] {
        var result = Dictionary(uniqueKeysWithValues: saved.map { ($0.id, $0) })
        for report in incoming {
            if let old = result[report.id], old != report {
                guard report.observed_at > old.observed_at else { throw UsageSourceFailure.conflict }
            }
            result[report.id] = report
        }
        return result.values.sorted { $0.id < $1.id }
    }
    static func overlaps(_ a: UsageSourceReport, _ b: UsageSourceReport) -> Bool {
        guard a.id != b.id, a.provider == b.provider, a.account.key == b.account.key, a.lane == b.lane else { return false }
        guard let a0 = a.period.start, let a1 = a.period.end, let b0 = b.period.start, let b1 = b.period.end else { return true }
        return a0 < b1 && b0 < a1
    }
}

/// Every import locks, rereads and validates the newest file before atomically replacing it.
struct UsageSourcePersistence {
    let url: URL
    var maximumSavedBytes = 64 * 1_024 * 1_024
    static func readBounded(_ url: URL, maximum: Int) throws -> Data {
        do {
            let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
            let data = try handle.read(upToCount: maximum + 1) ?? Data()
            guard data.count <= maximum else { throw UsageSourceFailure.capacity }; return data
        } catch let error as UsageSourceFailure { throw error } catch { throw UsageSourceFailure.storage }
    }
    func load() throws -> [UsageSourceReport] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try UsageSourceImport.parse(Self.readBounded(url, maximum: maximumSavedBytes), durable: true)
    }
    func commit(_ reports: [UsageSourceReport]) throws -> [UsageSourceReport] {
        do {
            let directory = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let fd = Darwin.open(url.appendingPathExtension("lock").path, O_RDWR | O_CREAT | O_CLOEXEC, mode_t(0o600))
            guard fd >= 0 else { throw UsageSourceFailure.storage }
            defer { flock(fd, LOCK_UN); Darwin.close(fd) }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw UsageSourceFailure.busy }
            let merged = try UsageSourceImport.merge(reports, into: load())
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(UsageSourceImport.Document(reports: merged))
            guard data.count <= maximumSavedBytes else { throw UsageSourceFailure.capacity }
            let temporary = directory.appendingPathComponent(".usage-sources-\(UUID().uuidString).tmp")
            defer { try? FileManager.default.removeItem(at: temporary) }
            try data.write(to: temporary, options: .withoutOverwriting)
            guard chmod(temporary.path, mode_t(0o600)) == 0 else { throw UsageSourceFailure.storage }
            let output = Darwin.open(temporary.path, O_WRONLY | O_CLOEXEC)
            guard output >= 0 else { throw UsageSourceFailure.storage }
            let synchronized = fsync(output) == 0; Darwin.close(output)
            guard synchronized, Darwin.rename(temporary.path, url.path) == 0 else { throw UsageSourceFailure.storage }
            return merged
        } catch let error as UsageSourceFailure { throw error } catch { throw UsageSourceFailure.storage }
    }
}

@MainActor final class UsageSourceImports: ObservableObject {
    @Published private(set) var reports: [UsageSourceReport] = []
    @Published private(set) var warning: String?
    @Published private(set) var busy = false
    private let persistence: UsageSourcePersistence?
    init(directory: URL?) {
        persistence = directory.map { UsageSourcePersistence(url: $0.appendingPathComponent("usage-sources-v1.json")) }
        Task { await reload() }
    }
    #if METER_TESTS
    func loadForTests(_ reports: [UsageSourceReport]) { self.reports = reports }
    #endif
    func reload() async {
        guard !busy, let persistence else { return }
        busy = true; defer { busy = false }
        do { reports = try await Task.detached(priority: .utility) { try persistence.load() }.value; warning = nil }
        catch { warning = (error as? UsageSourceFailure)?.errorDescription ?? UsageSourceFailure.storage.errorDescription }
    }
    func importFile(_ url: URL) async {
        guard !busy, let persistence else { warning = UsageSourceFailure.storage.errorDescription; return }
        busy = true; defer { busy = false }
        do {
            reports = try await Task.detached(priority: .utility) {
                let raw = try UsageSourcePersistence.readBounded(url, maximum: 4 * 1_024 * 1_024)
                return try persistence.commit(UsageSourceImport.parse(raw))
            }.value
            warning = nil
        } catch { warning = (error as? UsageSourceFailure)?.errorDescription ?? UsageSourceFailure.storage.errorDescription }
    }
}

extension UsageSourceRow {
    static func native(provider: String, lane: String, source: String, key: String, account: UsageSourceAccount = .init(),
                       period: UsageSourcePeriod, read: Date?, tokens: UsageSourceTokens?, model: String? = nil,
                       coverage: String = "observed", note: String? = nil, reported: UsageSourceMoney? = nil) -> Self {
        let report = UsageSourceReport(report_id: source, provider: provider, account: account, lane: lane, source_label: source,
            model: model, period: period, observed_at: read?.timeIntervalSince1970 ?? 0, tokens: tokens,
            reported_cost: reported, attribution: lane == "cloud" ? "cloud_agent" : lane == "local" ? "explicit" : "unallocated", coverage: coverage)
        return Self(report: report, origin: lane == "local" ? "device" : "provider", account_key: key,
                    account_label: account.label, note: note, observed_at_known: read != nil)
    }
    static func charges(_ costs: ActivityLedger, lane: String, key: String, account: UsageSourceAccount, read: Date?) -> [Self] {
        costs.dayBuckets.values.sorted { $0.id < $1.id }.map { bucket in
            let reported = bucket.models["reported"], missing = bucket.models["missing"]?.requests ?? 0
            let micros = reported.flatMap { counts -> Int64? in
                let amount = counts.cents * 10_000
                guard amount.isFinite, amount >= 0, amount <= Double(UsageSourceImport.maximumInteger) else { return nil }
                return Int64(amount.rounded())
            }
            return native(provider: "cursor", lane: lane, source: "Cursor reported charges", key: key, account: account,
                period: .init(start: bucket.start.timeIntervalSince1970, end: bucket.end.timeIntervalSince1970, label: bucket.label),
                read: read, tokens: nil, coverage: missing > 0 ? "partial" : "observed",
                note: "Reported event charges only; \(missing) events lack charges. Historical paying plan unknown. Separate from model estimates.",
                reported: micros.map { .init(currency: "USD", micros: $0) })
        }
    }

    static func ledger(_ ledger: ActivityLedger, provider: String, lane: String, source: String, key: String,
                       account: UsageSourceAccount = .init(), read: Date?, completeTokens: Bool = true,
                       note: String? = nil) -> [Self] {
        // Every owned context/day/model is independent. Unresolved/overlapping evidence stays
        // in the existing retained-evidence disclosure; no maximum or grand total is invented.
        ledger.dayBuckets.values.sorted { $0.id < $1.id }.flatMap { bucket in
            bucket.models.keys.sorted().compactMap { model in
                guard let counts = bucket.models[model] else { return nil }
                let tokens = completeTokens ? UsageSourceTokens(basis: "disjoint-v1", input: counts.input, output: counts.output,
                    cache_read: counts.cacheRead, cache_write: counts.cacheWrite, total: counts.total) : nil
                var row = native(provider: provider, lane: lane, source: source, key: key, account: account,
                    period: .init(start: bucket.start.timeIntervalSince1970, end: bucket.end.timeIntervalSince1970,
                                  label: bucket.label + " · " + bucket.context.id),
                    read: read, tokens: tokens, model: model == "unknown" ? nil : model, note: note)
                row.report.report_id += "/" + bucket.id + "/" + model
                return row
            }
        }
    }
}

@MainActor extension ActivityStore {
    func usageSourceRows() -> [UsageSourceRow] {
        var rows: [UsageSourceRow] = []
        for provider in [Provider.claude, .codex, .antigravity] {
            if let ledger = local[provider] {
                rows += UsageSourceRow.ledger(ledger, provider: provider.rawValue, lane: "local", source: "This Mac · device logs",
                    key: "device:local:" + provider.rawValue, read: lastSuccessfulRead[provider],
                    completeTokens: ledger.tokenAccountingBasis != "codex-accounting-unknown",
                    note: "Account unassigned. Recorded observations only; original and unresolved evidence remains in retained observations.")
            }
            for peer in availablePeers {
                if let ledger = peer.ledgers[provider] {
                    rows += UsageSourceRow.ledger(ledger, provider: provider.rawValue, lane: "local", source: peer.name + " · device logs",
                        key: "device:" + peer.id + ":" + provider.rawValue, read: peer.coverage[provider]?.daily?.through,
                        completeTokens: ledger.tokenAccountingBasis != "codex-accounting-unknown",
                        note: "Account unassigned. This device is an independent source; other devices may overlap.")
                }
            }
        }
        for account in accounts.accounts where account.device == nil {
            guard let usage = account.tokenUsage else { continue }
            let identity = UsageSourceAccount(email: account.email, plan: account.providerPlan, plan_class: account.accountType)
            let key = "native:codex:" + account.id
            for (day, total) in usage.daily.sorted(by: { $0.key < $1.key }) {
                rows.append(.native(provider: "codex", lane: "account", source: "Codex reported day", key: key, account: identity,
                    period: .init(label: day), read: usage.localDailyReadAt?[day],
                    tokens: .init(basis: "provider-total", total: total),
                    note: "Provider date label; absolute bounds and timezone unknown. May overlap device, cloud and lifetime records."))
            }
            if let total = usage.lifetimeTokens {
                rows.append(.native(provider: "codex", lane: "account", source: "Codex reported lifetime", key: key, account: identity,
                    period: .init(label: "Lifetime as reported"), read: usage.lastLocalReadAt,
                    tokens: .init(basis: "provider-total", total: total), note: "Overlapping reference: includes reported days; never add these rows."))
            }
        }
        for account in cursorActivityAccounts.accounts.values.sorted(by: { $0.subject < $1.subject }) {
            let identity = UsageSourceAccount(subject: account.subject), key = "native:cursor:" + account.subject
            rows += UsageSourceRow.ledger(account.ledger, provider: "cursor", lane: "account", source: "Cursor dashboard events",
                key: key, account: identity, read: account.fetchedThrough, completeTokens: account.tokenFieldsComplete == true,
                note: "Account events are an overlapping reference. Unmarked execution location is unknown. Historical plan unknown.")
            rows += UsageSourceRow.charges(account.reportedCost, lane: "account", key: key, account: identity, read: account.fetchedThrough)
            guard let subset = account.cloudLedger, let since = account.attributionSince else {
                rows.append(.native(provider: "cursor", lane: "cloud", source: "Cursor cloud-agent subset", key: key, account: identity,
                    period: .init(label: "Saved history; attribution backfill pending"), read: account.fetchedThrough, tokens: nil,
                    coverage: "partial", note: "Legacy cache has unknown execution attribution. Refresh this account to backfill."))
                continue
            }
            if let lower = account.coveredSince, lower < since {
                rows.append(.native(provider: "cursor", lane: "cloud", source: "Cursor earlier attribution unknown", key: key, account: identity,
                    period: .init(start: lower.timeIntervalSince1970, end: since.timeIntervalSince1970, label: "Earlier saved dashboard history"),
                    read: account.fetchedThrough, tokens: nil, coverage: "partial",
                    note: "Saved account history predates the classified interval. Cloud usage in this earlier period is unknown."))
            }
            let note = "Explicit cloudAgentId marks cloud-agent product activity. Physical hosting may be unknown or self-hosted. Subset of this account's dashboard events."
            rows += UsageSourceRow.ledger(subset, provider: "cursor", lane: "cloud", source: "Cursor cloud-agent subset", key: key,
                account: identity, read: account.fetchedThrough, completeTokens: account.cloudTokenFieldsComplete == true, note: note)
            if account.cloudHasExcludedEvidence || (subset.dayBuckets.isEmpty && !account.cloudZeroIsVerified) {
                rows.append(.native(provider: "cursor", lane: "cloud", source: "Cursor excluded cloud evidence", key: key, account: identity,
                    period: .init(label: "Retained unresolved or overlapping source contexts"), read: account.fetchedThrough,
                    tokens: nil, coverage: "partial",
                    note: "Excluded cloud observations remain saved separately. Their overlap or absolute placement is unknown; they are not summed with qualified rows and cannot certify zero."))
            }
            if account.cloudZeroIsVerified, let through = account.fetchedThrough, through > since {
                rows.append(.native(provider: "cursor", lane: "cloud", source: "Cursor cloud-agent subset", key: key, account: identity,
                    period: .init(start: since.timeIntervalSince1970, end: through.timeIntervalSince1970, label: "Classified dashboard interval"),
                    read: through, tokens: .init(basis: "provider-total", total: 0), coverage: "complete",
                    note: "No explicitly marked cloud-agent events in this fetched interval. Unmarked activity remains unallocated."))
            }
            if let costs = account.cloudReportedCost {
                rows += UsageSourceRow.charges(costs, lane: "cloud", key: key, account: identity, read: account.fetchedThrough)
            }
        }
        return rows
    }

    func usageSourceStatuses() -> [UsageSourceStatus] {
        var result: [UsageSourceStatus] = []
        for provider in [Provider.claude, .codex, .antigravity] {
            let coverage = localCoverageEvidence[provider]
            let failed = errors[provider] != nil || coverage?.status == "unavailable"
            result.append(.init(provider: provider.rawValue, lane: "local",
                state: failed ? "unavailable" : local[provider] == nil ? "unconfigured" : coverage?.status == "complete" ? "observed" : "partial",
                reason: failed ? "Device source could not be fully read; retained observations remain visible." :
                    local[provider] == nil ? "No device ledger read yet." : "Device-only recorded observations; missing and unresolved intervals remain unknown."))
        }
        result.append(.init(provider: "codex", lane: "account", state: codexHistoryError != nil ? "unavailable" : accounts.accounts.contains { $0.tokenUsage != nil } ? "observed" : "unconfigured",
            reason: codexHistoryError ?? "Independent provider-reported account histories; reported days and lifetime overlap."))
        for lane in ["cloud", "account"] {
            result.append(.init(provider: "cursor", lane: lane, state: errors[.cursor] != nil || cursorPersistenceWarning != nil ? "unavailable" : cursorActivityAccounts.accounts.isEmpty ? "unconfigured" : "observed",
                reason: cursorPersistenceWarning ?? (errors[.cursor] != nil ? "Cursor read failed; saved account observations remain visible with their original read time." : "Owned dashboard events. Cloud-agent markers establish product activity; physical hosting may be unknown/self-hosted.")))
        }
        for provider in UsageSourceImport.providers {
            for lane in UsageSourceImport.lanes where !result.contains(where: { $0.provider == provider && $0.lane == lane }) {
                result.append(.init(provider: provider, lane: lane, state: "unsupported", reason: "Automatic token history is unsupported for this source. Import explicit metadata from your own export; quota percentages are not tokens."))
            }
        }
        return result
    }
}

func usageSourceMicros(_ micros: Int64) -> String {
    let fraction = String(micros % 1_000_000)
    return String(micros / 1_000_000) + "." + String(repeating: "0", count: 6 - fraction.count) + fraction
}
