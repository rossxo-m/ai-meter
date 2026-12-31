import Foundation
import Combine
import CryptoKit

/// Receives prospective native CLI usage metadata. It never reads transcripts or credentials.
@MainActor final class PlanTelemetryStore: ObservableObject {
    enum Signal { case metrics, logs }
    enum IngestError: Error { case tooLarge, invalidPayload }
    static let maximumBytes = 1_048_576
    static let preferenceKey = "planTelemetry.metadata.v1"
    nonisolated private static let retention: TimeInterval = 7 * 86_400
    nonisolated private static let maximumCount = 9_007_199_254_740_991.0
    @Published private(set) var receivedCount = 0
    @Published private(set) var lastReceivedAt: Date?
    @Published private(set) var status = "Waiting for local CLI telemetry"

    private struct Counter: Codable {
        let provider: String
        let account: String
        let organization: String
        let email: String?
        let model: String
        var total: Double
        var observedAt: Date
    }
    private struct Series: Codable {
        var start: String
        var time: String
        var value: Double
        var observedAt: Date
    }
    private struct State: Codable {
        var generation = UUID().uuidString
        var saturated = false
        var counters: [String: Counter] = [:]
        var series: [String: Series] = [:]
        var events: [String: Date] = [:]
    }
    private let preferences: UserDefaults
    private var state: State

    init(preferences: UserDefaults = .standard) {
        self.preferences = preferences
        if let data = preferences.data(forKey: Self.preferenceKey), data.count <= 2_097_152,
           let saved = try? JSONDecoder().decode(State.self, from: data), Self.valid(saved) {
            state = saved
        } else { state = State() }
    }

    func reset() {
        state = State()
        receivedCount = 0
        lastReceivedAt = nil
        status = "Waiting for local CLI telemetry"
        preferences.removeObject(forKey: Self.preferenceKey)
    }

    func ingest(_ data: Data, signal: Signal, at now: Date = Date()) throws {
        guard data.count <= Self.maximumBytes else { throw IngestError.tooLarge }
        let points: [Point]
        do {
            switch signal {
            case .metrics: points = try JSONDecoder().decode(Metrics.self, from: data).points(at: now)
            case .logs: points = try JSONDecoder().decode(Logs.self, from: data).points(at: now)
            }
        } catch { throw IngestError.invalidPayload }
        guard points.count <= 4096 else { throw IngestError.invalidPayload }
        let pruned = prune(at: now)
        let priorSaturated = state.saturated
        let priorGeneration = state.generation
        var accepted = 0
        for point in points where accept(point) { accepted += 1 }
        if accepted > 0 {
            receivedCount += accepted
            lastReceivedAt = now
            status = "Receiving local CLI usage metadata"
        }
        if state.saturated { status = "Local telemetry capacity reached; learning paused" }
        let dirty = pruned || accepted > 0 || state.saturated != priorSaturated || state.generation != priorGeneration
        // The encoded DTO contains hashes, models, counts and timestamps only.
        if dirty, let encoded = try? JSONEncoder().encode(state), encoded.count <= 2_097_152 {
            preferences.set(encoded, forKey: Self.preferenceKey)
        }
    }

    func reading(provider: Provider, report: UsageReport, at now: Date = Date()) -> PlanYieldReading {
        prune(at: now)
        var result = PlanYieldReading(counters: [:], unavailable: [:])
        let identity = identity(provider: provider, report: report)
        for entry in report.entries {
            guard !state.saturated else {
                result.unavailable[entry.id] = "Local telemetry capacity reached; learning paused"
                continue
            }
            guard report.sourceDevice == nil, !report.sourceUnavailable, let identity else {
                result.unavailable[entry.id] = "Native account and organization identity unavailable"
                continue
            }
            guard let scope = report.planYieldScopes[entry.id] else {
                result.unavailable[entry.id] = "Native model scope unavailable"
                continue
            }
            if case .unsupported(let reason) = scope {
                result.unavailable[entry.id] = reason
                continue
            }
            let counters = state.counters.values.filter {
                $0.provider == provider.rawValue && $0.account == identity.account
                    && $0.organization == identity.organization
                    && ($0.email == nil || $0.email == identity.email)
                    && Self.matches(scope, model: $0.model, provider: provider)
            }
            guard let latest = counters.map(\.observedAt).max(), latest <= now,
                  now.timeIntervalSince(latest) <= 90 else {
                result.unavailable[entry.id] = "Fresh account-bound native token telemetry unavailable"
                continue
            }
            let total = counters.reduce(0) { $0 + $1.total }
            guard total.isFinite, total <= Self.maximumCount else {
                result.unavailable[entry.id] = "Native token counter exceeds supported range"
                continue
            }
            result.counters[entry.id] = PlanYieldCounter(total: total, observedAt: latest,
                generation: state.generation, unit: .tokens, basis: "input_output_tokens")
        }
        return result
    }

    private func identity(provider: Provider, report: UsageReport) -> (account: String, organization: String, email: String?)? {
        let account: String
        let organization: String
        switch provider {
        case .claude:
            guard let id = Self.text(report.accountUuid), let org = Self.text(report.calibrationOrganizationID) else { return nil }
            account = id; organization = org
        case .codex:
            guard let id = Self.text(report.calibrationAccountID) else { return nil }
            account = id; organization = ""
        default: return nil
        }
        return (Self.hash([account]), Self.hash([organization]), Self.emailHash(report.account))
    }

    nonisolated private static func matches(_ scope: PlanYieldScope, model: String, provider: Provider) -> Bool {
        switch scope {
        case .all: return true
        case .model(let exact): return exact == model
        case .family(let family):
            guard provider == .claude, ["opus", "sonnet", "haiku"].contains(family) else { return false }
            return claudeFamily(model) == family
        case .unsupported: return false
        }
    }

    nonisolated private static let claudeFamilyRegexes: [(family: String, patterns: [NSRegularExpression])] = {
        ["opus", "sonnet", "haiku"].map { family in
            let patterns = [
                try! NSRegularExpression(pattern: "^claude-\(family)-[0-9]+(?:-[0-9]+)*$"),
                try! NSRegularExpression(pattern: "^claude-[0-9]+(?:-[0-9]+)*-\(family)(?:-[0-9]{8})?$")
            ]
            return (family, patterns)
        }
    }()

    nonisolated private static func claudeFamily(_ model: String) -> String? {
        guard model.hasPrefix("claude-") else { return nil }
        let range = NSRange(model.startIndex..<model.endIndex, in: model)
        for (family, patterns) in claudeFamilyRegexes {
            if patterns.contains(where: { $0.firstMatch(in: model, range: range) != nil }) { return family }
        }
        return nil
    }

    private func accept(_ point: Point) -> Bool {
        let key = Self.hash([point.provider, point.account, point.organization, point.email ?? "", point.model])
        guard state.counters[key] != nil || state.counters.count < 64 else { state.saturated = true; return false }
        let delta: Double
        if let start = point.start, let seriesID = point.series {
            guard state.series[seriesID] != nil || state.series.count + state.events.count < 4096 else { state.saturated = true; return false }
            if let previous = state.series[seriesID] {
                guard let currentTime = UInt64(point.time), let previousTime = UInt64(previous.time), currentTime > previousTime else { return false }
                // A changed start time or reduced cumulative value starts a new baseline.
                if previous.start == start && point.value >= previous.value {
                    delta = point.value - previous.value
                } else {
                    delta = 0
                    state.generation = UUID().uuidString
                }
            } else {
                delta = 0
                // The first export omits an unknown initial request total. Invalidate any
                // pending quota interval that another already-active CLI kept fresh.
                state.generation = UUID().uuidString
            }
            state.series[seriesID] = Series(start: start, time: point.time, value: point.value, observedAt: point.observedAt)
        } else {
            guard let event = point.event, state.events[event] == nil else { return false }
            guard state.series.count + state.events.count < 4096 else { state.saturated = true; return false }
            if let existing = state.counters[key], point.observedAt < existing.observedAt {
                // Concurrent CLI exporters can arrive out of order. Preserve the complete
                // total, but never train a current quota drop with a prior interval's tokens.
                state.generation = UUID().uuidString
            }
            state.events[event] = point.observedAt
            delta = point.value
        }
        var counter = state.counters[key] ?? Counter(provider: point.provider, account: point.account,
            organization: point.organization, email: point.email, model: point.model, total: 0, observedAt: point.observedAt)
        guard counter.total + delta <= Self.maximumCount else { state.saturated = true; return false }
        counter.total += delta
        counter.observedAt = max(counter.observedAt, point.observedAt)
        state.counters[key] = counter
        return true
    }

    @discardableResult
    private func prune(at now: Date) -> Bool {
        let cutoff = now.addingTimeInterval(-Self.retention)
        let before = state.counters.count
        let beforeSeries = state.series.count
        let beforeEvents = state.events.count
        let beforePoints = beforeSeries + beforeEvents
        state.counters = state.counters.filter { $0.value.observedAt >= cutoff && $0.value.observedAt <= now }
        state.series = state.series.filter { $0.value.observedAt >= cutoff && $0.value.observedAt <= now }
        state.events = state.events.filter { $0.value >= cutoff && $0.value <= now }
        let changedCounts = before != state.counters.count || beforeSeries != state.series.count || beforeEvents != state.events.count
        let recovered = state.saturated && state.counters.count < 64 && state.series.count + state.events.count < 4096
            && beforePoints != state.series.count + state.events.count
        if before != state.counters.count || recovered {
            state.generation = UUID().uuidString
            state.saturated = false
            return true
        }
        return changedCounts
    }

    nonisolated private static func valid(_ saved: State) -> Bool {
        saved.counters.count <= 64 && saved.series.count + saved.events.count <= 4096
            && UUID(uuidString: saved.generation) != nil
            && saved.counters.allSatisfy { hashLike($0.key) && hashLike($0.value.account)
                && hashLike($0.value.organization) && ($0.value.email == nil || hashLike($0.value.email!))
                && ["claude", "codex"].contains($0.value.provider) && text($0.value.model) != nil
                && validCount($0.value.total) && $0.value.observedAt.timeIntervalSince1970.isFinite }
            && saved.series.allSatisfy { hashLike($0.key) && UInt64($0.value.time) != nil
                && UInt64($0.value.start) != nil && validCount($0.value.value) }
            && saved.events.allSatisfy { hashLike($0.key) && $0.value.timeIntervalSince1970.isFinite }
    }

    nonisolated private static func hashLike(_ value: String) -> Bool {
        value.count == 64 && value.allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }
    nonisolated private static func hash(_ pieces: [String]) -> String {
        let canonical = pieces.map { "\($0.utf8.count):\($0)" }.joined(separator: "|")
        return SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    nonisolated private static func emailHash(_ email: String?) -> String? { text(email).map { hash([$0.lowercased()]) } }
    nonisolated private static func text(_ value: String?) -> String? {
        guard let value, !value.isEmpty, value.utf8.count <= 256,
              value == value.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return value
    }
    nonisolated private static func isASCIIDigits(_ text: String, maxLength: Int? = nil) -> Bool {
        let utf8 = text.utf8
        guard !utf8.isEmpty else { return false }
        if let maxLength, utf8.count > maxLength { return false }
        return utf8.allSatisfy { $0 >= 48 && $0 <= 57 }
    }
    nonisolated private static func validCount(_ value: Double) -> Bool {
        value.isFinite && value >= 0 && value <= maximumCount && value.rounded(.towardZero) == value
    }
    nonisolated private static func date(_ nanos: String?, at now: Date) -> Date? {
        guard let nanos, isASCIIDigits(nanos, maxLength: 20),
              let value = UInt64(nanos), value > 0 else { return nil }
        let date = Date(timeIntervalSince1970: Double(value) / 1_000_000_000)
        guard date <= now, now.timeIntervalSince(date) <= retention else { return nil }
        return date
    }

    private struct Point {
        let provider: String
        let account: String
        let organization: String
        let email: String?
        let model: String
        let value: Double
        let observedAt: Date
        let time: String
        var start: String? = nil
        var series: String? = nil
        var event: String? = nil
    }

    /// Unknown attributes, including prompts, tool arguments and response bodies, are skipped.
    private struct Attribute: Decodable {
        let key: String
        let value: Scalar?
        private enum CodingKeys: String, CodingKey { case key, value }
        private static let allowed: Set<String> = ["user.account_uuid", "organization.id", "user.email", "session.id", "model", "type",
            "user.customer_type", "user.account_id", "auth_mode", "conversation.id", "event.timestamp", "event.name", "event.kind",
            "input_token_count", "output_token_count", "cached_token_count", "cache_write_token_count", "reasoning_token_count"]
        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            key = try fields.decode(String.self, forKey: .key)
            value = Self.allowed.contains(key) ? try fields.decodeIfPresent(Scalar.self, forKey: .value) : nil
        }
    }
    private struct Scalar: Decodable {
        let string: String?
        let count: Double?
        private enum CodingKeys: String, CodingKey { case stringValue, intValue, doubleValue }
        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            string = try fields.decodeIfPresent(String.self, forKey: .stringValue)
            if let number = try fields.decodeIfPresent(Number.self, forKey: .intValue) { count = number.value }
            else if let number = try fields.decodeIfPresent(Number.self, forKey: .doubleValue) { count = number.value }
            else { count = nil }
        }
    }
    private struct Number: Decodable {
        let value: Double
        init(from decoder: Decoder) throws {
            let field = try decoder.singleValueContainer()
            if let string = try? field.decode(String.self) {
                guard isASCIIDigits(string), let count = Double(string) else {
                    throw IngestError.invalidPayload
                }
                value = count
            } else { value = try field.decode(Double.self) }
            guard validCount(value) else { throw IngestError.invalidPayload }
        }
    }
    private struct Attributes {
        let values: [String: Scalar]
        let invalidEmail: Bool
        init(_ attributes: [Attribute]?) {
            var result: [String: Scalar] = [:]
            var duplicates = Set<String>()
            for attribute in attributes ?? [] {
                if result[attribute.key] != nil { duplicates.insert(attribute.key) }
                if let value = attribute.value { result[attribute.key] = value }
            }
            for duplicate in duplicates { result.removeValue(forKey: duplicate) }
            values = result
            let emails = (attributes ?? []).filter { $0.key == "user.email" }
            invalidEmail = emails.count > 1 || emails.contains { text($0.value?.string) == nil }
        }
        func string(_ key: String) -> String? { text(values[key]?.string) }
        func count(_ key: String) -> Double? {
            if let value = values[key]?.count { return value }
            // Rust tracing's `%usage.input_tokens` is exported as a stringValue.
            guard let string = values[key]?.string, isASCIIDigits(string),
                  let value = Double(string), validCount(value) else { return nil }
            return value
        }
    }

    private struct Resource: Decodable { let attributes: [Attribute]? }
    private struct Metrics: Decodable {
        let resourceMetrics: [ResourceMetrics]
        func points(at now: Date) -> [Point] {
            resourceMetrics.flatMap { resource in
                guard Attributes(resource.resource?.attributes).string("user.customer_type") == "claude_ai" else { return [Point]() }
                return (resource.scopeMetrics ?? []).flatMap { scope in
                    (scope.metrics ?? []).flatMap { metric -> [Point] in
                        guard let sum = metric.sum, sum.aggregationTemporality == 2, sum.isMonotonic == true else { return [] }
                        return (sum.dataPoints ?? []).compactMap { $0.point(at: now) }
                    }
                }
            }
        }
    }
    private struct ResourceMetrics: Decodable { let resource: Resource?; let scopeMetrics: [ScopeMetrics]? }
    private struct ScopeMetrics: Decodable { let metrics: [Metric]? }
    private struct Metric: Decodable {
        let sum: Sum?
        private enum CodingKeys: String, CodingKey { case name, sum }
        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            let name = try fields.decode(String.self, forKey: .name)
            sum = name == "claude_code.token.usage" ? try fields.decodeIfPresent(Sum.self, forKey: .sum) : nil
        }
    }
    private struct Sum: Decodable { let aggregationTemporality: Int?; let isMonotonic: Bool?; let dataPoints: [DataPoint]? }
    private struct DataPoint: Decodable {
        let attributes: [Attribute]?
        let timeUnixNano: String?
        let startTimeUnixNano: String?
        let asInt: Number?
        let asDouble: Number?
        func point(at now: Date) -> Point? {
            let attrs = Attributes(attributes)
            guard !attrs.invalidEmail, let account = attrs.string("user.account_uuid"), let org = attrs.string("organization.id"),
                  let session = attrs.string("session.id"), let model = attrs.string("model"), claudeFamily(model) != nil,
                  let type = attrs.string("type"), ["input", "output"].contains(type),
                  (asInt == nil) != (asDouble == nil),
                  let value = asInt?.value ?? asDouble?.value,
                  let at = date(timeUnixNano, at: now), let time = timeUnixNano, let start = startTimeUnixNano,
                  isASCIIDigits(start, maxLength: 20),
                  let startNanos = UInt64(start), startNanos > 0, let timeNanos = UInt64(time), startNanos <= timeNanos else { return nil }
            let email = emailHash(attrs.string("user.email"))
            return Point(provider: "claude", account: hash([account]), organization: hash([org]), email: email,
                model: model, value: value, observedAt: at, time: time, start: start,
                series: hash(["claude", account, org, email ?? "", session, model, type]))
        }
    }

    private struct Logs: Decodable {
        let resourceLogs: [ResourceLogs]
        func points(at now: Date) -> [Point] {
            resourceLogs.flatMap { resource in (resource.scopeLogs ?? []).flatMap { scope in
                (scope.logRecords ?? []).compactMap { $0.point(at: now) }
            } }
        }
    }
    private struct ResourceLogs: Decodable { let scopeLogs: [ScopeLogs]? }
    private struct ScopeLogs: Decodable { let logRecords: [LogRecord]? }
    private struct LogRecord: Decodable {
        let attributes: [Attribute]?
        let timeUnixNano: String?
        func point(at now: Date) -> Point? {
            let attrs = Attributes(attributes)
            guard !attrs.invalidEmail, attrs.string("event.name") == "codex.sse_event", attrs.string("event.kind") == "response.completed",
                  attrs.string("auth_mode")?.lowercased() == "chatgpt",
                  let account = attrs.string("user.account_id"), let conversation = attrs.string("conversation.id"),
                  let model = attrs.string("model"), let timestamp = attrs.string("event.timestamp"),
                  let at = date(timeUnixNano, at: now), let time = timeUnixNano,
                  let eventAt = eventDate(timestamp), eventAt <= now, now.timeIntervalSince(eventAt) <= retention,
                  abs(eventAt.timeIntervalSince(at)) <= 5,
                  let input = attrs.count("input_token_count"), let output = attrs.count("output_token_count"),
                  let cached = attrs.count("cached_token_count"), cached <= input,
                  input + output <= maximumCount else { return nil }
            let email = emailHash(attrs.string("user.email"))
            let counts = ["input_token_count", "output_token_count", "cached_token_count", "cache_write_token_count", "reasoning_token_count"]
                .map { String(attrs.count($0) ?? 0) }
            return Point(provider: "codex", account: hash([account]), organization: hash([""]), email: email,
                model: model, value: input + output - cached, observedAt: at, time: time,
                event: hash(["codex", account, email ?? "", conversation, model, timestamp] + counts))
        }
    }

    nonisolated private static func eventDate(_ timestamp: String) -> Date? {
        var text = timestamp
        return text.withUTF8 { bytes in
            guard bytes.count == 24, bytes[4] == 45, bytes[7] == 45, bytes[10] == 84,
                  bytes[13] == 58, bytes[16] == 58, bytes[19] == 46, bytes[23] == 90 else { return nil }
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
                  let millis = number(20, 3),
                  (1...9999).contains(year), (1...12).contains(month),
                  hour < 24, minute < 60, second < 60 else { return nil }
            let maxDay: Int
            switch month {
            case 1, 3, 5, 7, 8, 10, 12: maxDay = 31
            case 4, 6, 9, 11: maxDay = 30
            case 2: maxDay = (year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)) ? 29 : 28
            default: return nil
            }
            guard (1...maxDay).contains(day) else { return nil }
            let y = month <= 2 ? year - 1 : year
            let era = (y >= 0 ? y : y - 399) / 400
            let yoe = y - era * 400
            let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
            let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
            let days = Int64(era * 146_097 + doe - 719_468)
            let wholeSeconds = days * 86_400 + Int64(hour * 3_600 + minute * 60 + second)
            return Date(timeIntervalSince1970: Double(wholeSeconds) + Double(millis) / 1_000.0)
        }
    }
}
