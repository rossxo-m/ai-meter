import Foundation
import CryptoKit

/// Prospective included-plan metadata only. No history fetch, credentials, event rows or text
/// survive a request. The accepted counter advances only at the publication boundary.
@MainActor final class CursorPlanCalibrationReader {
    private struct Baseline {
        let identity: ProviderAccountIdentity
        let plan: String
        let reset: Double
        let cutoff: Date
        let total: Double
        let generation: String
    }
    private let client: CursorClient
    private let clock: () -> Date
    private var baseline: Baseline?
    private var revision = UUID()
    private static let basis = "input_output_tokens"
    private static let maximumGap: TimeInterval = 600
    private static let unavailable = "Included-plan token coverage could not be verified. Learning restarts at the next complete reading."

    init(client: CursorClient = CursorClient(), clock: @escaping () -> Date = { Date() }) {
        self.client = client
        self.clock = clock
    }

    func invalidate() { baseline = nil; revision = UUID() }

    func read() async throws -> ProviderRead {
        do { return try await prepare() }
        catch { invalidate(); throw error }
    }

    private func prepare() async throws -> ProviderRead {
        try Task.checkCancellation()
        let now = Date(timeIntervalSince1970: floor(clock().timeIntervalSince1970 * 1_000) / 1_000)
        let session = try client.loadSession(.request)
        let before = try await client.readForPublication(session: session, now: now)
        var report = Self.scoped(before.report)
        guard let candidate = Self.start(report, at: now) else {
            return receipt(before, report: report, next: nil)
        }
        guard let previous = baseline, Self.matches(previous, candidate), now > previous.cutoff,
              now.timeIntervalSince(previous.cutoff) <= Self.maximumGap else {
            // An initial or changed binding starts here; paused time is never fetched retroactively.
            report.planYieldReading?.counters["cursor/plan"] = Self.counter(candidate)
            report.planYieldReading?.unavailable.removeValue(forKey: "cursor/plan")
            return receipt(before, report: report, next: candidate)
        }
        let amount: Double?
        do { amount = try await tokens(session: session, since: previous.cutoff, until: now) }
        catch is CancellationError { throw CancellationError() }
        catch { amount = nil }
        try Task.checkCancellation()
        let after: ProviderRead
        do { after = try await client.readForPublication(session: session, now: now) }
        catch is CancellationError { throw CancellationError() }
        catch {
            if (error as? CursorReadFailure)?.invalidatesLiveReading == true { throw error }
            // The quota read before the failed metadata bracket remains valid under its own
            // publication validator. An unverifiable bracket cannot train a token estimate.
            report.planYieldReading?.unavailable["cursor/plan"] = Self.unavailable
            return receipt(before, report: report, next: nil)
        }
        report = Self.scoped(after.report)
        guard before.report.accountIdentity == after.report.accountIdentity,
              before.report.providerPlan == after.report.providerPlan,
              before.report.entries == after.report.entries, let amount,
              (previous.total + amount).isFinite else {
            report.planYieldReading?.unavailable["cursor/plan"] = Self.unavailable
            return receipt(after, report: report, next: nil)
        }
        let next = Baseline(identity: candidate.identity, plan: candidate.plan, reset: candidate.reset,
                            cutoff: now, total: previous.total + amount, generation: previous.generation)
        report.planYieldReading?.counters["cursor/plan"] = Self.counter(next)
        report.planYieldReading?.unavailable.removeValue(forKey: "cursor/plan")
        return receipt(after, report: report, next: next)
    }

    private func receipt(_ source: ProviderRead, report: UsageReport, next: Baseline?) -> ProviderRead {
        let expected = revision
        var committed = false
        return ProviderRead(report: report) { [weak self] in
            do {
                try source.validatePublication()
                guard let self else { throw CursorClientError.activityIncomplete }
                if committed { return }
                guard self.revision == expected else { throw CursorClientError.activityIncomplete }
                self.baseline = next
                self.revision = UUID()
                committed = true
            } catch { self?.invalidate(); throw error }
        }
    }

    private static func start(_ report: UsageReport, at now: Date) -> Baseline? {
        guard let identity = report.accountIdentity, identity.provider == .cursor,
              let plan = report.providerPlan, !plan.isEmpty,
              let entry = report.entries.first(where: { $0.id == "cursor/plan" }),
              let used = entry.window.usedPercent, used.isFinite,
              let reset = entry.window.resetsAt, reset.isFinite, reset > now.timeIntervalSince1970 else { return nil }
        return Baseline(identity: identity, plan: plan, reset: reset, cutoff: now, total: 0,
                        generation: UUID().uuidString)
    }

    private static func matches(_ lhs: Baseline, _ rhs: Baseline) -> Bool {
        lhs.identity == rhs.identity && lhs.plan == rhs.plan && lhs.reset == rhs.reset
    }

    private static func counter(_ value: Baseline) -> PlanYieldCounter {
        PlanYieldCounter(total: value.total, observedAt: value.cutoff, generation: value.generation,
                         unit: .tokens, basis: basis)
    }

    private static func scoped(_ source: UsageReport) -> UsageReport {
        var report = source
        var reading = PlanYieldReading()
        for entry in source.entries {
            if entry.id == "cursor/plan" {
                report.planYieldScopes[entry.id] = .all
                reading.unavailable[entry.id] = "A verified included-plan metadata baseline is not available."
            } else {
                let reason = "Cursor does not provide verified token membership for this \(entry.bucketName) allowance."
                report.planYieldScopes[entry.id] = .unsupported(reason)
                reading.unavailable[entry.id] = reason
            }
        }
        report.planYieldReading = reading
        return report
    }

    private func tokens(session: CursorSession, since start: Date, until end: Date) async throws -> Double {
        var expected: Int?
        var seen = 0
        var fingerprints = Set<String>()
        var total = 0.0
        var bytes = 0
        for page in 1...10 {
            try Task.checkCancellation()
            let body: [String: Any] = ["teamId": 0, "startDate": String(Int64(start.timeIntervalSince1970 * 1000)),
                "endDate": String(Int64(end.timeIntervalSince1970 * 1000)), "page": page, "pageSize": 100]
            let (data, status) = try await client.postTransport(CursorClient.eventsEndpoint, body,
                                                              client.dashboardHeaders(session))
            bytes += data.count
            guard status == 200, bytes <= 4_194_304 else { throw CursorClientError.activityIncomplete }
            let batch = try CursorPlanEventBatch(data: data)
            if expected == nil { expected = batch.total }
            guard batch.total == expected, batch.rows.count <= batch.total - seen else {
                throw CursorClientError.activityIncomplete
            }
            for row in batch.rows {
                // No stable provider event-ID field is documented by the verified native fixture.
                // Identical allowlisted metadata may represent two real requests; fail closed.
                guard fingerprints.insert(row.fingerprint).inserted, row.at <= end else {
                    throw CursorClientError.activityIncomplete
                }
                if row.at > start { total += row.tokens }
            }
            seen += batch.rows.count
            guard total.isFinite else { throw CursorClientError.activityIncomplete }
            if seen == batch.total { return total }
            guard batch.rows.count == 100 else { throw CursorClientError.activityIncomplete }
        }
        throw CursorClientError.activityIncomplete
    }
}

private struct CursorPlanEventBatch {
    struct Row { let at: Date; let tokens: Double; let fingerprint: String }
    let rows: [Row]
    let total: Int

    init(data: Data) throws {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = root["usageEventsDisplay"] as? [[String: Any]], raw.count <= 100,
              let count = Self.integer(root["totalUsageEventsCount"]), count <= 1_000,
              count >= Double(raw.count) else { throw CursorClientError.activityIncomplete }
        total = Int(count)
        rows = try raw.map(Self.row)
    }

    private static func row(_ raw: [String: Any]) throws -> Row {
        guard let at = parseTimestamp(raw["timestamp"]),
              raw["kind"] as? String == "USAGE_EVENT_KIND_INCLUDED_IN_PRO",
              let model = raw["model"] as? String, model.utf8.count <= 256,
              let usage = raw["tokenUsage"] as? [String: Any],
              let input = integer(usage["inputTokens"]), let output = integer(usage["outputTokens"]),
              input + output <= 9_007_199_254_740_991 else { throw CursorClientError.activityIncomplete }
        let canonical: [String: Any] = ["timestamp": at, "model": model,
            "kind": "USAGE_EVENT_KIND_INCLUDED_IN_PRO", "inputTokens": input, "outputTokens": output]
        let data = try JSONSerialization.data(withJSONObject: canonical, options: [.sortedKeys])
        let fingerprint = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return Row(at: Date(timeIntervalSince1970: at), tokens: input + output, fingerprint: fingerprint)
    }

    private static func integer(_ raw: Any?) -> Double? {
        let value = (raw as? String).flatMap(Int64.init).map(Double.init) ?? jsonNumber(raw)
        guard let value, value.isFinite, value >= 0, value.rounded(.towardZero) == value,
              value <= 9_007_199_254_740_991 else { return nil }
        return value
    }
}
