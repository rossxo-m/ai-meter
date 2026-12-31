import Foundation

/// Token counts for one model on one day. Output includes reasoning tokens.
struct TokenCounts: Codable, Equatable {
    var input: Int64 = 0
    var output: Int64 = 0
    var cacheRead: Int64 = 0
    var cacheWrite: Int64 = 0
    var requests: Int = 0
    /// Charged value in cents, when the provider reports it (Cursor).
    var cents: Double = 0

    var total: Int64 { input + output + cacheRead + cacheWrite }

    mutating func add(_ other: TokenCounts) {
        input += other.input
        output += other.output
        cacheRead += other.cacheRead
        cacheWrite += other.cacheWrite
        requests += other.requests
        cents += other.cents
    }
}

/// A raw day label. Owned timestamp-derived buckets use Gregorian civil labels;
/// legacy and provider labels retain their original text with unresolved boundaries.
typealias DayKey = String

/// Remainders are chart identities, not model/project names. Keep the provider and
/// the reason through ranking, with a separate label for display.
struct ActivityRemainder: Equatable {
    enum Reason: String, CaseIterable {
        case accountTotalOnly = "account-total-only"
        case projectUnavailable = "project-unavailable"
        case projectNotRecorded = "project-not-recorded"
        case modelNotRecorded = "model-not-recorded"
    }

    let provider: Provider
    let reason: Reason

    init(provider: Provider, reason: Reason) {
        self.provider = provider
        self.reason = reason
    }

    init?(key: String) {
        let parts = key.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "remainder",
              let provider = Provider(rawValue: String(parts[1])),
              let reason = Reason(rawValue: String(parts[2])) else { return nil }
        self.init(provider: provider, reason: reason)
    }

    var key: String { "remainder/\(provider.rawValue)/\(reason.rawValue)" }

    var displayName: String {
        let label: String
        switch reason {
        case .accountTotalOnly: label = "account total only"
        case .projectUnavailable: label = "project unavailable"
        case .projectNotRecorded: label = "project not recorded"
        case .modelNotRecorded: label = "model not recorded"
        }
        return "\(provider.name) · \(label)"
    }

    var explanation: String {
        switch reason {
        case .accountTotalOnly:
            return "Account-reported tokens without matching retained detail in the displayed day. Account and local day boundaries, token basis and source scope have not been verified to match; this remainder is not a confirmed count of missing events. Local detail is not verified for a selected account."
        case .projectUnavailable:
            return "\(provider.name)'s activity source does not provide project attribution. Its model detail and token totals remain available."
        case .projectNotRecorded:
            return "Recorded \(provider.name) tokens without a retained project name. No project is inferred from account totals."
        case .modelNotRecorded:
            return "Recorded \(provider.name) tokens without retained model detail. No model is inferred from aggregate totals."
        }
    }
}

/// UTC hour (without the wire-format Z), e.g. "2026-09-26T14".
typealias HourKey = String

func utcCalendar() -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    return calendar
}

private struct UTCCivilTime {
    let year: Int
    let month: Int
    let day: Int
    let hour: Int
    let minute: Int
}

/// Exact proleptic Gregorian UTC decomposition for 4-digit years (0001-01-01 through 9999-12-31).
private func utcCivilTime(_ date: Date) -> UTCCivilTime? {
    let raw = date.timeIntervalSince1970
    guard raw.isFinite, raw >= -62_135_596_800, raw < 253_402_300_800 else { return nil }
    let totalSeconds = Int64(floor(raw))
    var days = totalSeconds / 86_400
    var secondOfDay = totalSeconds % 86_400
    if secondOfDay < 0 {
        days -= 1
        secondOfDay += 86_400
    }
    let z = days + 719_468
    let era = (z >= 0 ? z : z - 146_096) / 146_097
    let doe = z - era * 146_097
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365
    var year = Int(yoe) + Int(era) * 400
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
    let mp = (5 * doy + 2) / 153
    let day = Int(doy - (153 * mp + 2) / 5 + 1)
    let month = Int(mp + (mp < 10 ? 3 : -9))
    if month <= 2 { year += 1 }
    let hour = Int(secondOfDay / 3_600)
    let minute = Int((secondOfDay % 3_600) / 60)
    return UTCCivilTime(year: year, month: month, day: day, hour: hour, minute: minute)
}

private func utcDaysInMonth(year: Int, month: Int) -> Int {
    switch month {
    case 1, 3, 5, 7, 8, 10, 12: return 31
    case 4, 6, 9, 11: return 30
    case 2: return (year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)) ? 29 : 28
    default: return 0
    }
}

private func utcDaysFromCivil(year: Int, month: Int, day: Int) -> Int64 {
    let y = month <= 2 ? year - 1 : year
    let era = (y >= 0 ? y : y - 399) / 400
    let yoe = y - era * 400
    let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
    return Int64(era * 146_097 + doe - 719_468)
}

func hourKey(_ date: Date) -> HourKey {
    guard let utc = utcCivilTime(date) else { return hourKey(date, calendar: utcCalendar()) }
    let bytes: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) = (
        UInt8(48 + (utc.year / 1_000) % 10), UInt8(48 + (utc.year / 100) % 10),
        UInt8(48 + (utc.year / 10) % 10), UInt8(48 + utc.year % 10),
        45,
        UInt8(48 + (utc.month / 10) % 10), UInt8(48 + utc.month % 10),
        45,
        UInt8(48 + (utc.day / 10) % 10), UInt8(48 + utc.day % 10),
        84,
        UInt8(48 + (utc.hour / 10) % 10), UInt8(48 + utc.hour % 10)
    )
    return withUnsafeBytes(of: bytes) { String(decoding: $0.bindMemory(to: UInt8.self), as: UTF8.self) }
}

func hourKey(_ date: Date, calendar: Calendar) -> HourKey {
    let parts = calendar.dateComponents([.year, .month, .day, .hour], from: date)
    return String(format: "%04d-%02d-%02dT%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0, parts.hour ?? 0)
}

/// A working-folder label, folding repository-local worktrees to their parent and
/// home-level Codex worktrees to the repository after the opaque worktree ID.
func projectName(cwd: String?) -> String? {
    guard var path = cwd?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty else { return nil }
    path = path.replacingOccurrences(of: "\\", with: "/")
    if let range = path.range(of: "/.codex/worktrees/"), isHomeFolder(String(path[..<range.lowerBound])) {
        let managed = path[range.upperBound...].split(separator: "/")
        guard managed.count >= 2, ![".", ".."].contains(managed[1]) else { return "Unknown project" }
        return String(managed[1])
    }
    if path.hasSuffix("/.codex/worktrees"), isHomeFolder(String(path.dropLast("/.codex/worktrees".count))) {
        return "Unknown project"
    }
    for marker in ["/.claude/worktrees/", "/.codex/worktrees/", "/worktrees/agent-"] {
        if let range = path.range(of: marker) { path = String(path[..<range.lowerBound]) }
    }
    let parts = path.split(separator: "/").map(String.init).filter { !$0.isEmpty }
    guard let last = parts.last else { return nil }
    // A home directory itself ("/Users/name", "C:/Users/Name") is not a project.
    if isHomeFolder(path) { return "Home folder" }
    if last.hasPrefix("scratch-") { return "Scratch sessions" }
    return last
}

private func isHomeFolder(_ path: String) -> Bool {
    let parts = path.split(separator: "/")
    return path == "~" || path == "/root"
        || (parts.count <= 3 && parts.dropLast().last.map { ["users", "home"].contains($0.lowercased()) } == true)
}

/// UTC 5-minute bucket (without the wire-format Z).
typealias FineKey = String

func fineKey(_ date: Date) -> FineKey {
    guard let utc = utcCivilTime(date) else { return fineKey(date, calendar: utcCalendar()) }
    let bucketMinute = utc.minute / 5 * 5
    let bytes: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) = (
        UInt8(48 + (utc.year / 1_000) % 10), UInt8(48 + (utc.year / 100) % 10),
        UInt8(48 + (utc.year / 10) % 10), UInt8(48 + utc.year % 10),
        45,
        UInt8(48 + (utc.month / 10) % 10), UInt8(48 + utc.month % 10),
        45,
        UInt8(48 + (utc.day / 10) % 10), UInt8(48 + utc.day % 10),
        84,
        UInt8(48 + (utc.hour / 10) % 10), UInt8(48 + utc.hour % 10),
        58,
        UInt8(48 + (bucketMinute / 10) % 10), UInt8(48 + bucketMinute % 10)
    )
    return withUnsafeBytes(of: bytes) { String(decoding: $0.bindMemory(to: UInt8.self), as: UTF8.self) }
}

func fineKey(_ date: Date, calendar: Calendar) -> FineKey {
    let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
    return String(format: "%04d-%02d-%02dT%02d:%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0,
                  parts.hour ?? 0, (parts.minute ?? 0) / 5 * 5)
}

func fineDate(_ key: FineKey) -> Date? {
    var text = key
    if let fast = text.withUTF8({ bytes -> Date? in
        guard bytes.count == 16, bytes[4] == 45, bytes[7] == 45, bytes[10] == 84, bytes[13] == 58 else { return nil }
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
              let hour = number(11, 2), let minute = number(14, 2),
              (1...9999).contains(year), (1...12).contains(month),
              (1...utcDaysInMonth(year: year, month: month)).contains(day),
              hour < 24, minute < 60 else { return nil }
        let days = utcDaysFromCivil(year: year, month: month, day: day)
        return Date(timeIntervalSince1970: Double(days * 86_400 + Int64(hour * 3_600 + minute * 60)))
    }) {
        return fast
    }
    return fineDate(key, calendar: utcCalendar())
}

func fineDate(_ key: FineKey, calendar: Calendar) -> Date? {
    let parts = key.split { $0 == "-" || $0 == "T" || $0 == ":" }.compactMap { Int($0) }
    guard parts.count == 5 else { return nil }
    return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: parts[3], minute: parts[4]))
}

/// The calendar day `days` before `date` (safe across daylight-saving changes).
func daysAgo(_ days: Int, from date: Date, calendar: Calendar = ActivityDayContext.current.calendar) -> Date {
    calendar.date(byAdding: .day, value: -days, to: date) ?? date.addingTimeInterval(-Double(days) * 86_400)
}

/// Hour keys exchanged between devices are UTC ("2026-09-26T14Z") so time zones line up.
func utcHourKey(_ date: Date) -> String {
    hourKey(date) + "Z"
}

func dayKey(_ date: Date, calendar: Calendar = ActivityDayContext.current.calendar) -> DayKey {
    let parts = calendar.dateComponents([.year, .month, .day], from: date)
    let year = parts.year ?? 0, month = parts.month ?? 0, day = parts.day ?? 0
    if (1...9999).contains(year), (1...12).contains(month), (1...31).contains(day) {
        let bytes: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) = (
            UInt8(48 + (year / 1_000) % 10), UInt8(48 + (year / 100) % 10),
            UInt8(48 + (year / 10) % 10), UInt8(48 + year % 10),
            45,
            UInt8(48 + (month / 10) % 10), UInt8(48 + month % 10),
            45,
            UInt8(48 + (day / 10) % 10), UInt8(48 + day % 10)
        )
        return withUnsafeBytes(of: bytes) { String(decoding: $0.bindMemory(to: UInt8.self), as: UTF8.self) }
    }
    return String(format: "%04d-%02d-%02d", year, month, day)
}

/// A transaction captures this value once. Calendar preferences never reinterpret it.
struct ActivityDayContext: Codable, Equatable, Hashable {
    let timeZone: String
    var reconstruction = false
    init(timeZone: TimeZone = .current, reconstruction: Bool = false) {
        self.timeZone = timeZone.identifier
        self.reconstruction = reconstruction
    }
    var calendar: Calendar {
        validCalendar ?? Self.fallbackUTCCalendar()
    }
    fileprivate var validCalendar: Calendar? {
        Self.cachedCalendar(timeZone: timeZone)
    }
    var id: String { "gregorian/\(timeZone)/\(reconstruction ? "reconstructed" : "recorded")" }
    static var current: ActivityDayContext { ActivityDayContext() }

    private final class CalendarBox {
        var entries: [String: Calendar] = [:]
        var fallbackUTC: Calendar?
    }

    private static let calendarCacheKey = NSString(string: "ai-meter.day-calendars")

    private static func threadBox() -> CalendarBox {
        let dictionary = Thread.current.threadDictionary
        if let existing = dictionary.object(forKey: calendarCacheKey) as? CalendarBox {
            return existing
        }
        let created = CalendarBox()
        dictionary.setObject(created, forKey: calendarCacheKey)
        return created
    }

    private static func cachedCalendar(timeZone identifier: String) -> Calendar? {
        let box = threadBox()
        if let cached = box.entries[identifier] { return cached }
        guard let zone = TimeZone(identifier: identifier) else { return nil }
        var value = Calendar(identifier: .gregorian)
        value.timeZone = zone
        if box.entries.count >= 16 { box.entries.removeAll(keepingCapacity: true) }
        box.entries[identifier] = value
        return value
    }

    private static func fallbackUTCCalendar() -> Calendar {
        let box = threadBox()
        if let cached = box.fallbackUTC { return cached }
        let utc = utcCalendar()
        box.fallbackUTC = utc
        return utc
    }
}

/// One owned civil bucket. Its half-open absolute bounds are evidence, not a
/// request to spread these coarse counts into a receiver's timezone.
struct ActivityDayBucket: Codable, Equatable {
    let context: ActivityDayContext
    let label: String
    let start: Date
    let end: Date
    var models: [String: TokenCounts] = [:]
    var projects: [String: Int64] = [:]
    var id: String { "\(context.id)/\(label)/\(start.timeIntervalSince1970)" }
    var total: Int64 { models.values.reduce(0) { $0 + $1.total } }
    var valid: Bool {
        guard start < end, let cal = context.validCalendar,
              let interval = cal.dateInterval(of: .day, for: start) else { return false }
        let parts = cal.dateComponents([.era, .year], from: start)
        return parts.era == 1 && (1...9999).contains(parts.year ?? 0) && interval.start == start && interval.end == end && dayKey(start, calendar: cal) == label
    }
}

/// Tokens by day and model for one provider (or several, once merged).
/// The app writes binary plists. Older XML caches remain supported after the C
/// plist parser bounds their structure; Foundation's Codable XML parser otherwise
/// recurses before the model's own depth guard can run.
enum ActivityCacheDecoder {
    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        if !data.starts(with: Data("bplist00".utf8)) {
            _ = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        }
        return try PropertyListDecoder().decode(type, from: data)
    }
}

struct ActivityLedger: Codable, Equatable {
    static let hourRetention: TimeInterval = 90 * 86_400
    static let fineRetention: TimeInterval = 48 * 3_600
    var days: [DayKey: [String: TokenCounts]] = [:]
    /// Raw maps retain all observations. These owned portions certify only their
    /// own civil context; the remaining raw contribution has unresolved dates.
    var dayBuckets: [String: ActivityDayBucket] = [:]
    var daySchema = 1
    /// Output-only metadata. Scanner caches retain their frozen inclusive-write basis.
    var tokenAccountingBasis: String?
    var accountingDetailUnavailable: Bool?
    /// Original observations, separately inspectable and never summed into the projection.
    var accountingRawEvidence: [ActivityLedger]?
    var legacyDayLabels: Set<String> = []
    /// Separate older-writer evidence may overlap this ledger. Never sum it.
    /// Receiver-only legacy observations survive publisher upgrades independently
    /// of the producer's authoritative retained set and its later retractions.
    var priorPublisherDays: [DayKey: [String: TokenCounts]] = [:]
    var priorPublisherProjects: [DayKey: [String: Int64]] = [:]
    var priorPublisherTotals: [DayKey: Int64] = [:]
    var overlappingDayBuckets: [String: ActivityDayBucket] = [:]
    var overlappingLegacyDays: [DayKey: [String: TokenCounts]] = [:]
    var overlappingLegacyProjects: [DayKey: [String: Int64]] = [:]
    var overlappingLegacyTotals: [DayKey: Int64] = [:]
    /// Days whose totals come from a source without a model breakdown (Codex's account history).
    var dailyTotalsOnly: [DayKey: Int64] = [:]
    /// Total tokens per UTC hour, for the burn chart; retained for 90 days.
    var hours: [HourKey: Int64] = [:]
    /// Named hourly dimensions; older totals remain visible with missing-detail remainders.
    var hourModels: [HourKey: [String: Int64]] = [:]
    var hourProjects: [HourKey: [String: Int64]] = [:]
    /// Tokens per model in 5-minute buckets, for the fine burn chart; trimmed to 48 hours.
    var fine: [FineKey: [String: Int64]] = [:]
    var fineProjects: [FineKey: [String: Int64]] = [:]
    /// Tokens per project (working-directory name) per day.
    var projects: [DayKey: [String: Int64]] = [:]

    init() {}

    private enum CodingKeys: String, CodingKey { case tokenAccountingBasis, accountingDetailUnavailable, accountingRawEvidence, days, dailyTotalsOnly, hours, fine, projects, hourModels, hourProjects, fineProjects, dayBuckets, daySchema, legacyDayLabels, priorPublisherDays, priorPublisherProjects, priorPublisherTotals, overlappingDayBuckets, overlappingLegacyDays, overlappingLegacyProjects, overlappingLegacyTotals }

    // Fields added later decode as empty, so older caches stay readable.
    init(from decoder: Decoder) throws {
        // Check before recursively decoding a saved original. Post-decode validation
        // cannot protect PropertyListDecoder from deeply nested local/peer caches.
        guard decoder.codingPath.filter({ $0.stringValue == CodingKeys.accountingRawEvidence.stringValue }).count <= 1 else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Nested accounting originals are unsupported"))
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        tokenAccountingBasis = try container.decodeIfPresent(String.self, forKey: .tokenAccountingBasis)
        accountingDetailUnavailable = try container.decodeIfPresent(Bool.self, forKey: .accountingDetailUnavailable)
        if container.contains(.accountingRawEvidence), try !container.decodeNil(forKey: .accountingRawEvidence) {
            var originals = try container.nestedUnkeyedContainer(forKey: .accountingRawEvidence)
            guard originals.count.map({ $0 <= 1 }) ?? true else {
                throw DecodingError.dataCorruptedError(forKey: .accountingRawEvidence, in: container, debugDescription: "Only one accounting original is supported")
            }
            accountingRawEvidence = originals.isAtEnd ? [] : [try originals.decode(ActivityLedger.self)]
            guard originals.isAtEnd else {
                throw DecodingError.dataCorruptedError(forKey: .accountingRawEvidence, in: container, debugDescription: "Only one accounting original is supported")
            }
        }
        guard tokenAccountingBasis == nil || ["codex-input-disjoint-v1", "codex-accounting-unknown"].contains(tokenAccountingBasis!),
              tokenAccountingBasis != "codex-accounting-unknown" || accountingDetailUnavailable == true,
              accountingRawEvidence?.count ?? 0 <= 1, accountingRawEvidence?.allSatisfy({ $0.accountingRawEvidence == nil }) ?? true else {
            throw DecodingError.dataCorruptedError(forKey: .tokenAccountingBasis, in: container, debugDescription: "Unsupported token accounting basis")
        }
        priorPublisherDays = try container.decodeIfPresent([DayKey: [String: TokenCounts]].self, forKey: .priorPublisherDays) ?? [:]
        priorPublisherProjects = try container.decodeIfPresent([DayKey: [String: Int64]].self, forKey: .priorPublisherProjects) ?? [:]
        priorPublisherTotals = try container.decodeIfPresent([DayKey: Int64].self, forKey: .priorPublisherTotals) ?? [:]
        overlappingDayBuckets = try container.decodeIfPresent([String: ActivityDayBucket].self, forKey: .overlappingDayBuckets) ?? [:]
        overlappingLegacyDays = try container.decodeIfPresent([DayKey: [String: TokenCounts]].self, forKey: .overlappingLegacyDays) ?? [:]
        overlappingLegacyProjects = try container.decodeIfPresent([DayKey: [String: Int64]].self, forKey: .overlappingLegacyProjects) ?? [:]
        overlappingLegacyTotals = try container.decodeIfPresent([DayKey: Int64].self, forKey: .overlappingLegacyTotals) ?? [:]
        daySchema = try container.decodeIfPresent(Int.self, forKey: .daySchema) ?? 0
        dayBuckets = try container.decodeIfPresent([String: ActivityDayBucket].self, forKey: .dayBuckets) ?? [:]
        guard (0...1).contains(daySchema), overlappingDayBuckets.allSatisfy({ $0.key == $0.value.id && $0.value.valid }), dayBuckets.allSatisfy({ $0.key == $0.value.id && $0.value.valid }) else {
            throw DecodingError.dataCorruptedError(forKey: .dayBuckets, in: container, debugDescription: "Unsupported or invalid day provenance")
        }
        days = try container.decodeIfPresent([DayKey: [String: TokenCounts]].self, forKey: .days) ?? [:]
        dailyTotalsOnly = try container.decodeIfPresent([DayKey: Int64].self, forKey: .dailyTotalsOnly) ?? [:]
        hours = try container.decodeIfPresent([HourKey: Int64].self, forKey: .hours) ?? [:]
        fine = try container.decodeIfPresent([FineKey: [String: Int64]].self, forKey: .fine) ?? [:]
        projects = try container.decodeIfPresent([DayKey: [String: Int64]].self, forKey: .projects) ?? [:]
        hourModels = try container.decodeIfPresent([HourKey: [String: Int64]].self, forKey: .hourModels) ?? [:]
        hourProjects = try container.decodeIfPresent([HourKey: [String: Int64]].self, forKey: .hourProjects) ?? [:]
        fineProjects = try container.decodeIfPresent([FineKey: [String: Int64]].self, forKey: .fineProjects) ?? [:]
        legacyDayLabels = try container.decodeIfPresent(Set<String>.self, forKey: .legacyDayLabels)
            ?? (daySchema == 0 ? Set(days.keys).union(projects.keys).union(dailyTotalsOnly.keys) : [])
        if tokenAccountingBasis == "codex-accounting-unknown",
           !days.isEmpty || !dayBuckets.isEmpty || !projects.isEmpty || !dailyTotalsOnly.isEmpty || !hours.isEmpty || !fine.isEmpty {
            throw DecodingError.dataCorruptedError(forKey: .tokenAccountingBasis, in: container, debugDescription: "Unknown accounting cannot supply primary counts")
        }
        guard hasValidDayEvidence else {
            throw DecodingError.dataCorruptedError(forKey: .days, in: container, debugDescription: "Inconsistent or excessive day evidence; original storage must be preserved")
        }
    }

    /// Only the owning scanner can establish this raw cache basis. Never infer it for peers.
    /// Missing write allocation makes derived dimensions unknown, not proportionally corrected.
    func codexAccountingProjection() -> ActivityLedger {
        if tokenAccountingBasis != nil { return self }
        var result = self
        var writes = false
        func normalized(_ rows: [String: [String: TokenCounts]]) -> [String: [String: TokenCounts]]? {
            var output = rows
            for (key, models) in rows {
                for (model, counts) in models {
                    guard counts.input >= counts.cacheWrite else { return nil }
                    writes = writes || counts.cacheWrite > 0
                    output[key]?[model]?.input -= counts.cacheWrite
                }
            }
            return output
        }
        guard let days = normalized(days), let prior = normalized(priorPublisherDays),
              let overlap = normalized(overlappingLegacyDays) else { return unknownCodexAccounting() }
        result.days = days; result.priorPublisherDays = prior; result.overlappingLegacyDays = overlap
        for id in dayBuckets.keys {
            guard let models = normalized([id: dayBuckets[id]!.models])?[id] else { return unknownCodexAccounting() }
            result.dayBuckets[id]?.models = models
        }
        for id in overlappingDayBuckets.keys {
            guard let models = normalized([id: overlappingDayBuckets[id]!.models])?[id] else { return unknownCodexAccounting() }
            result.overlappingDayBuckets[id]?.models = models
        }
        result.tokenAccountingBasis = "codex-input-disjoint-v1"
        if writes {
            result.accountingRawEvidence = [self]
            result.accountingDetailUnavailable = true
            result.projects = [:]; result.priorPublisherProjects = [:]; result.overlappingLegacyProjects = [:]
            result.hours = [:]; result.hourModels = [:]; result.hourProjects = [:]
            result.fine = [:]; result.fineProjects = [:]
            result.dailyTotalsOnly = [:]; result.priorPublisherTotals = [:]; result.overlappingLegacyTotals = [:]
            for id in result.dayBuckets.keys { result.dayBuckets[id]?.projects = [:] }
            for id in result.overlappingDayBuckets.keys { result.overlappingDayBuckets[id]?.projects = [:] }
        }
        guard result.hasValidDayEvidence else { return unknownCodexAccounting() }
        return result
    }

    var hasCacheWrites: Bool {
        [days, priorPublisherDays, overlappingLegacyDays].contains { $0.values.contains { $0.values.contains { $0.cacheWrite > 0 } } }
        || dayBuckets.values.contains { $0.models.values.contains { $0.cacheWrite > 0 } }
        || overlappingDayBuckets.values.contains { $0.models.values.contains { $0.cacheWrite > 0 } }
    }

    func unknownCodexAccounting() -> ActivityLedger {
        if tokenAccountingBasis == "codex-accounting-unknown", accountingRawEvidence != nil { return self }
        var result = ActivityLedger()
        result.tokenAccountingBasis = "codex-accounting-unknown"
        result.accountingDetailUnavailable = true
        var original = self; original.accountingRawEvidence = nil
        result.accountingRawEvidence = [original]
        return result
    }

    var isEmpty: Bool { days.isEmpty && dailyTotalsOnly.isEmpty }

    mutating func add(day: DayKey, model: String, _ counts: TokenCounts) {
        days[day, default: [:]][model, default: TokenCounts()].add(counts)
    }

    /// Adds to the day and, for recent activity, to its hour.
    mutating func add(_ date: Date, model: String, _ counts: TokenCounts, now: Date = Date(), project: String? = nil,
                      context: ActivityDayContext = .current) {
        let cal = context.calendar
        guard let interval = cal.dateInterval(of: .day, for: date) else { return }
        let day = dayKey(date, calendar: cal)
        var bucket = ActivityDayBucket(context: context, label: day, start: interval.start, end: interval.end)
        bucket = dayBuckets[bucket.id] ?? bucket
        bucket.models[model, default: TokenCounts()].add(counts)
        if let project { bucket.projects[project, default: 0] += counts.total }
        dayBuckets[bucket.id] = bucket
        add(day: day, model: model, counts)
        if let project { projects[day, default: [:]][project, default: 0] += counts.total }
        let age = now.timeIntervalSince(date)
        if age >= 0 && age < Self.hourRetention {
            let hour = hourKey(date)
            hours[hour, default: 0] += counts.total
            hourModels[hour, default: [:]][model, default: 0] += counts.total
            if let project { hourProjects[hour, default: [:]][project, default: 0] += counts.total }
        }
        if age >= 0 && age < Self.fineRetention {
            let bucket = fineKey(date)
            fine[bucket, default: [:]][model, default: 0] += counts.total
            if let project { fineProjects[bucket, default: [:]][project, default: 0] += counts.total }
        }
    }

    /// Drops hourly buckets before `cutoff` and 5-minute buckets older than 48 hours.
    mutating func trimHours(before cutoff: HourKey, now: Date = Date()) {
        hours = hours.filter { $0.key >= cutoff }
        hourModels = hourModels.filter { $0.key >= cutoff }
        hourProjects = hourProjects.filter { $0.key >= cutoff }
        let fineCutoff = fineKey(now.addingTimeInterval(-Self.fineRetention))
        fine = fine.filter { $0.key >= fineCutoff }
        fineProjects = fineProjects.filter { $0.key >= fineCutoff }
    }

    mutating func merge(_ other: ActivityLedger) {
        legacyDayLabels.formUnion(other.legacyDayLabels)
        priorPublisherDays.merge(other.priorPublisherDays) { _, new in new }
        priorPublisherProjects.merge(other.priorPublisherProjects) { _, new in new }
        priorPublisherTotals.merge(other.priorPublisherTotals) { _, new in new }
        overlappingDayBuckets.merge(other.overlappingDayBuckets) { _, new in new }
        overlappingLegacyDays.merge(other.overlappingLegacyDays) { _, new in new }
        overlappingLegacyProjects.merge(other.overlappingLegacyProjects) { _, new in new }
        overlappingLegacyTotals.merge(other.overlappingLegacyTotals) { _, new in new }
        for (id, incoming) in other.dayBuckets {
            var bucket = dayBuckets[id] ?? ActivityDayBucket(context: incoming.context, label: incoming.label,
                                                            start: incoming.start, end: incoming.end)
            for (model, counts) in incoming.models { bucket.models[model, default: TokenCounts()].add(counts) }
            for (project, tokens) in incoming.projects { bucket.projects[project, default: 0] += tokens }
            dayBuckets[id] = bucket
        }
        for (day, models) in other.days {
            for (model, counts) in models { add(day: day, model: model, counts) }
        }
        for (day, tokens) in other.dailyTotalsOnly { dailyTotalsOnly[day, default: 0] += tokens }
        for (hour, tokens) in other.hours { hours[hour, default: 0] += tokens }
        for (bucket, models) in other.fine {
            for (model, tokens) in models { fine[bucket, default: [:]][model, default: 0] += tokens }
        }
        func mergeNamed(_ incoming: [String: [String: Int64]], into target: inout [String: [String: Int64]]) {
            for (bucket, names) in incoming {
                for (name, tokens) in names { target[bucket, default: [:]][name, default: 0] += tokens }
            }
        }
        mergeNamed(other.hourModels, into: &hourModels)
        mergeNamed(other.hourProjects, into: &hourProjects)
        mergeNamed(other.fineProjects, into: &fineProjects)
        for (day, names) in other.projects {
            for (name, tokens) in names { projects[day, default: [:]][name, default: 0] += tokens }
        }
    }

    /// Validate before any projection or accumulation. A bounded total also
    /// prevents individually valid peer fields overflowing later aggregate sums.
    var hasValidDayEvidence: Bool {
        let limit: Int64 = 9_000_000_000_000_000
        func validMaps(_ map: [String: [String: TokenCounts]]) -> Bool {
            var total: Int64 = 0
            var requests = 0
            var cents = 0.0
            for models in map.values {
                for counts in models.values {
                    for count in [counts.input, counts.output, counts.cacheRead, counts.cacheWrite] {
                        guard count >= 0, count <= limit - total else { return false }
                        total += count
                    }
                    guard counts.requests >= 0, counts.requests <= Int(limit) - requests,
                          counts.cents.isFinite, counts.cents >= 0 else { return false }
                    requests += counts.requests; cents += counts.cents
                    guard cents.isFinite else { return false }
                }
            }
            return true
        }
        func validTotals(_ map: [String: Int64]) -> Bool {
            var sum: Int64 = 0
            for count in map.values { guard count >= 0, count <= limit - sum else { return false }; sum += count }
            return true
        }
        func validProjects(_ map: [String: [String: Int64]]) -> Bool {
            var sum: Int64 = 0
            for names in map.values { for count in names.values { guard count >= 0, count <= limit - sum else { return false }; sum += count } }
            return true
        }
        guard validMaps(priorPublisherDays), validProjects(priorPublisherProjects), validTotals(priorPublisherTotals), validMaps(days), validMaps(overlappingLegacyDays), validTotals(dailyTotalsOnly), validTotals(overlappingLegacyTotals),
              validProjects(projects), validProjects(overlappingLegacyProjects),
              dayBuckets.allSatisfy({ $0.key == $0.value.id && $0.value.valid }),
              overlappingDayBuckets.allSatisfy({ $0.key == $0.value.id && $0.value.valid }),
              validMaps(dayBuckets.mapValues(\.models)), validMaps(overlappingDayBuckets.mapValues(\.models)),
              validProjects(dayBuckets.mapValues(\.projects)), validProjects(overlappingDayBuckets.mapValues(\.projects)) else { return false }
        var owned: [String: [String: TokenCounts]] = [:]
        var ownedProjects: [String: [String: Int64]] = [:]
        for bucket in dayBuckets.values {
            for (name, counts) in bucket.models { owned[bucket.label, default: [:]][name, default: TokenCounts()].add(counts) }
            for (name, count) in bucket.projects { ownedProjects[bucket.label, default: [:]][name, default: 0] += count }
        }
        for (label, models) in owned {
            for (name, counts) in models {
                guard let raw = days[label]?[name], raw.input >= counts.input, raw.output >= counts.output,
                      raw.cacheRead >= counts.cacheRead, raw.cacheWrite >= counts.cacheWrite,
                      raw.requests >= counts.requests, raw.cents + 1e-8 >= counts.cents else { return false }
            }
        }
        for (label, names) in ownedProjects { for (name, count) in names { guard let raw = projects[label]?[name], raw >= count else { return false } } }
        return true
    }

    /// Versioned full retained set for one provider/device. Daily maps are never
    /// exported through the old unqualified wire field.
    var dayHistoryWire: Any {
        guard hasValidDayEvidence else { return NSNull() }
        var copy = self
        copy.hours = [:]; copy.fine = [:]; copy.hourModels = [:]; copy.hourProjects = [:]; copy.fineProjects = [:]
        copy.daySchema = 1
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .secondsSince1970
        guard let data = try? encoder.encode(copy), var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let unresolvedBytes = try? encoder.encode(unresolved),
              let unknown = (try? JSONSerialization.jsonObject(with: unresolvedBytes)) as? [String: Any] else { return NSNull() }
        object["unresolvedDays"] = unknown["days"]
        object["unresolvedProjects"] = unknown["projects"]
        object["unresolvedTotals"] = unknown["dailyTotalsOnly"]
        return object
    }

    static func decodeDayHistory(_ object: Any) -> ActivityLedger? {
        // The wire is an authoritative full set. Cache decoding deliberately
        // remains backward compatible, but an omitted wire map is not a retraction.
        guard let fields = object as? [String: Any], fields["daySchema"] as? Int == 1,
              ["days", "projects", "dailyTotalsOnly", "dayBuckets"].allSatisfy({ fields[$0] is [String: Any] }),
              let data = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        if let raw = fields["accountingRawEvidence"], !(raw is NSNull) {
            guard let rows = raw as? [[String: Any]], rows.count <= 1,
                  rows.allSatisfy({ $0["accountingRawEvidence"] == nil || $0["accountingRawEvidence"] is NSNull }) else { return nil }
        }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .secondsSince1970
        guard let ledger = try? decoder.decode(ActivityLedger.self, from: data), ledger.daySchema == 1 else { return nil }
        return ledger
    }

    /// Dated charts use only the receiver's matching Gregorian civil context.
    /// Other contexts stay visible in retained evidence. Fine/hourly observations
    /// remain independently usable as absolute intervals.
    func dated(context: ActivityDayContext = .current) -> ActivityLedger {
        var result = self
        result.days = [:]
        result.projects = [:]
        result.dailyTotalsOnly = [:]
        result.daySchema = 1; result.legacyDayLabels = []
        result.priorPublisherDays = [:]; result.priorPublisherProjects = [:]; result.priorPublisherTotals = [:]
        result.dayBuckets = dayBuckets.filter { $0.value.context.timeZone == context.timeZone }
        result.overlappingDayBuckets = [:]; result.overlappingLegacyDays = [:]
        result.overlappingLegacyProjects = [:]; result.overlappingLegacyTotals = [:]
        for bucket in result.dayBuckets.values {
            for (model, counts) in bucket.models { result.add(day: bucket.label, model: model, counts) }
            for (project, tokens) in bucket.projects { result.projects[bucket.label, default: [:]][project, default: 0] += tokens }
        }
        return result
    }

    /// Subtract only the exact owned pieces. No parsing or range filtering of
    /// legacy labels occurs here, including malformed and explicit zero labels.
    var unresolved: ActivityLedger {
        var result = self
        result.dayBuckets = [:]
        result.hours = [:]; result.fine = [:]
        result.hourModels = [:]; result.hourProjects = [:]; result.fineProjects = [:]
        for bucket in dayBuckets.values {
            for (model, counts) in bucket.models {
                guard var saved = result.days[bucket.label]?[model] else { continue }
                saved.input -= counts.input; saved.output -= counts.output
                saved.cacheRead -= counts.cacheRead; saved.cacheWrite -= counts.cacheWrite
                saved.requests -= counts.requests; saved.cents -= counts.cents
                if abs(saved.cents) < 1e-8 { saved.cents = 0 }
                result.days[bucket.label]?[model] = saved
            }
            for (project, tokens) in bucket.projects { result.projects[bucket.label]?[project, default: 0] -= tokens }
        }
        // Only remove certified labels with exactly exhausted detail. Raw zeros
        // from a legacy label must remain evidence even when a new bucket shares it.
        do {
            for label in Set(dayBuckets.values.map(\.label)) where !legacyDayLabels.contains(label) {
                if result.days[label]?.values.allSatisfy({ $0 == TokenCounts() }) == true { result.days[label] = nil }
                if result.projects[label]?.values.allSatisfy({ $0 == 0 }) == true { result.projects[label] = nil }
            }
        }
        return result
    }

    var hasUnresolvedDays: Bool { let remainder = unresolved; return !remainder.isEmpty || !remainder.projects.isEmpty }
    var hasPotentialOverlap: Bool { !priorPublisherDays.isEmpty || !priorPublisherProjects.isEmpty || !priorPublisherTotals.isEmpty || !overlappingDayBuckets.isEmpty || !overlappingLegacyDays.isEmpty || !overlappingLegacyProjects.isEmpty || !overlappingLegacyTotals.isEmpty }
    var observedTotal: Int64 { dailyTotals.values.reduce(0, +) }

    /// Projects by tokens since `start`, largest first.
    func projectTotals(since start: DayKey) -> [(name: String, tokens: Int64)] {
        var totals: [String: Int64] = [:]
        for (day, names) in projects where day >= start {
            for (name, tokens) in names { totals[name, default: 0] += tokens }
        }
        return totals.map { ($0.key, $0.value) }.sorted { $0.tokens > $1.tokens }
    }

    /// Preserve the existing per-day maximum of model detail and account history.
    /// Their day boundaries, token basis and scope are not verified to match, so
    /// this is a display envelope, not a reconciled count of unique account usage.
    var dailyTotals: [DayKey: Int64] {
        var totals = days.mapValues { $0.values.reduce(0) { $0 + $1.total } }
        for (day, tokens) in dailyTotalsOnly { totals[day] = max(totals[day] ?? 0, tokens) }
        return totals
    }

    /// Keep unsupported dimensions separate from account/local reconciliation.
    /// For example, a missing project in retained Codex model detail is not an
    /// account-only token. No detail or cross-day adjustment is manufactured.
    /// `group` turns each project name into its display label, such as its overview category.
    func breakdown(day: DayKey, provider: Provider, projects byProject: Bool,
                   group: (String) -> String = { $0 }) -> [String: Int64] {
        let models = days[day] ?? [:]
        let modelTotal = models.values.reduce(0) { $0 + $1.total }
        var split: [String: Int64] = [:]
        if byProject {
            for (name, tokens) in projects[day] ?? [:] { split[group(name), default: 0] += tokens }
        } else {
            for (model, detail) in models { split[modelDisplayName(model), default: 0] += detail.total }
        }
        let splitTotal = split.values.reduce(0, +)
        let total = max(modelTotal, dailyTotalsOnly[day] ?? 0)
        var remainder = max(0, total - splitTotal)
        if provider == .codex, dailyTotalsOnly[day] != nil {
            let accountOnly = max(0, total - max(modelTotal, splitTotal))
            if accountOnly > 0 {
                split[ActivityRemainder(provider: provider, reason: .accountTotalOnly).key] = accountOnly
                remainder -= accountOnly
            }
        }
        if remainder > 0 {
            let reason: ActivityRemainder.Reason = byProject
                ? (provider == .cursor ? .projectUnavailable : .projectNotRecorded) : .modelNotRecorded
            split[ActivityRemainder(provider: provider, reason: reason).key, default: 0] += remainder
        }
        return split
    }

    /// The fetch must include the whole UTC hour containing the local-day cutoff.
    /// In half-hour/quarter-hour zones that hour also contains the previous day's events.
    static func replacementFetchStart(since start: Date) -> Date {
        Date(timeIntervalSince1970: floor(start.timeIntervalSince1970 / 3_600) * 3_600)
    }

    /// Replaces complete local days and UTC time buckets from the same absolute cutoff.
    /// Fetch overlap rebuilds a straddling hour without replacing the prior day's full total.
    mutating func replaceDays(since start: Date, with fetched: ActivityLedger, calendar: Calendar = ActivityDayContext.current.calendar) {
        let fetchStart = Self.replacementFetchStart(since: start)
        let hour = hourKey(fetchStart), bucket = fineKey(fetchStart)
        // A fetch is authoritative over absolute time. Replace only buckets wholly
        // contained in it; retain straddling contexts as unresolved overlap.
        let unplaced = unresolved
        overlappingLegacyDays.merge(unplaced.days) { _, incoming in incoming }
        overlappingLegacyProjects.merge(unplaced.projects) { _, incoming in incoming }
        overlappingLegacyTotals.merge(unplaced.dailyTotalsOnly) { _, incoming in incoming }
        for saved in dayBuckets.values where saved.start < start && saved.end > start {
            overlappingDayBuckets[saved.id] = saved
        }
        dayBuckets = dayBuckets.filter { $0.value.end <= start }
        legacyDayLabels = []
        days = [:]; projects = [:]; dailyTotalsOnly = [:]
        for saved in dayBuckets.values {
            for (model, counts) in saved.models { add(day: saved.label, model: model, counts) }
            for (name, tokens) in saved.projects { projects[saved.label, default: [:]][name, default: 0] += tokens }
        }
        daySchema = 1
        hours = hours.filter { $0.key < hour }
        hourModels = hourModels.filter { $0.key < hour }
        hourProjects = hourProjects.filter { $0.key < hour }
        fine = fine.filter { $0.key < bucket }
        fineProjects = fineProjects.filter { $0.key < bucket }
        var replacement = fetched
        replacement.dayBuckets = fetched.dayBuckets.filter { $0.value.start >= start }
        replacement.days = [:]; replacement.projects = [:]; replacement.dailyTotalsOnly = [:]
        for saved in replacement.dayBuckets.values {
            for (model, counts) in saved.models { replacement.add(day: saved.label, model: model, counts) }
            for (name, tokens) in saved.projects { replacement.projects[saved.label, default: [:]][name, default: 0] += tokens }
        }
        replacement.hours = fetched.hours.filter { $0.key >= hour }
        replacement.hourModels = fetched.hourModels.filter { $0.key >= hour }
        replacement.hourProjects = fetched.hourProjects.filter { $0.key >= hour }
        replacement.fine = fetched.fine.filter { $0.key >= bucket }
        replacement.fineProjects = fetched.fineProjects.filter { $0.key >= bucket }
        merge(replacement)
    }

    /// Model detail summed over days since `start`.
    func counts(since start: DayKey) -> TokenCounts {
        var sum = TokenCounts()
        for (day, models) in days where day >= start { models.values.forEach { sum.add($0) } }
        return sum
    }

    func total(since start: DayKey) -> Int64 {
        dailyTotals.filter { $0.key >= start }.values.reduce(0, +)
    }

    /// Models by total tokens since `start`, largest first.
    func models(since start: DayKey) -> [(model: String, counts: TokenCounts)] {
        var totals: [String: TokenCounts] = [:]
        for (day, models) in days where day >= start {
            for (model, counts) in models { totals[model, default: TokenCounts()].add(counts) }
        }
        return totals.map { ($0.key, $0.value) }.sorted { $0.counts.total > $1.counts.total }
    }

    /// Consecutive active days ending today (or yesterday, if today is still empty).
    func currentStreak(today: Date, calendar: Calendar = ActivityDayContext.current.calendar) -> Int {
        let totals = dailyTotals
        var day = today
        if (totals[dayKey(day, calendar: calendar)] ?? 0) == 0 {
            day = calendar.date(byAdding: .day, value: -1, to: day)!
        }
        var streak = 0
        while (totals[dayKey(day, calendar: calendar)] ?? 0) > 0 {
            streak += 1
            day = calendar.date(byAdding: .day, value: -1, to: day)!
        }
        return streak
    }
}

/// One calendar day's breakdown for the hover card.
struct DayDetail {
    let day: DayKey
    var total: Int64 = 0
    var providers: [(Provider, Int64)] = []
    var models: [(String, Int64)] = []
    var devices: [String: Int64] = [:]
    var requests = 0
    var cents: Double = 0
}

/// "claude-opus-5-5" → "Opus 5.5", "claude-sonnet-4-5-20250929" → "Sonnet 4.5"; others unchanged.
func modelDisplayName(_ model: String) -> String {
    let lower = model.lowercased()
    guard lower.hasPrefix("claude-") else { return model }
    var parts = lower.dropFirst("claude-".count).split(separator: "-").map(String.init)
    if let last = parts.last, last.count == 8, Int(last) != nil { parts.removeLast() }
    guard let family = parts.first else { return model }
    let version = parts.dropFirst().filter { Int($0) != nil }.joined(separator: ".")
    let name = family.prefix(1).uppercased() + family.dropFirst()
    return version.isEmpty ? name : "\(name) \(version)"
}

/// Compact token amounts: 950, 12.3K, 4.5M, 1.2B.
func tokenAmount(_ value: Int64) -> String {
    let number = Double(value)
    func format(_ scaled: Double, _ suffix: String) -> String {
        let text = scaled >= 100 ? String(Int(scaled.rounded())) : String(format: "%.1f", scaled)
        return (text.hasSuffix(".0") ? String(text.dropLast(2)) : text) + suffix
    }
    if number >= 1e9 { return format(number / 1e9, "B") }
    if number >= 1e6 { return format(number / 1e6, "M") }
    if number >= 1e3 { return format(number / 1e3, "K") }
    return String(value)
}

/// How long ago a cached value was read, e.g. "3 h ago".
func ageText(_ date: Date, now: Date) -> String {
    let minutes = Int(max(0, now.timeIntervalSince(date)) / 60)
    if minutes < 1 { return "just now" }
    if minutes < 60 { return "\(minutes) min ago" }
    if minutes < 1440 { return "\(minutes / 60) h ago" }
    return "\(minutes / 1440) d ago"
}

/// Migration-only immutable source generations. Ordinary cache writes never read
/// these backups. The name is only an index: exact bytes, not the digest, verify it.
enum ActivityMigrationBackup {
    static let maximumBytes = 64 * 1_024 * 1_024
    static let maximumGenerations = 16
    static let maximumRetainedBytes = 128 * 1_024 * 1_024

    static func read(_ url: URL) throws -> Data {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize
        guard let size, size <= maximumBytes else { throw CocoaError(.fileReadTooLarge) }
        let data = try Data(contentsOf: url)
        guard data.count <= maximumBytes else { throw CocoaError(.fileReadTooLarge) }
        return data
    }

    static func generationURL(_ source: URL, bytes: Data) -> URL {
        let hash = bytes.reduce(UInt64(0xcbf2_9ce4_8422_2325)) { ($0 ^ UInt64($1)) &* 0x0000_0100_0000_01b3 }
        return source.appendingPathExtension("original-day-migration-" + String(hash, radix: 16))
    }

    static func preserve(_ source: URL, bytes: Data) throws {
        guard bytes.count <= maximumBytes else { throw CocoaError(.fileReadTooLarge) }
        let original = source.appendingPathExtension("original-day-migration")
        let manager = FileManager.default
        let target: URL
        if manager.fileExists(atPath: original.path), try read(original) != bytes {
            target = generationURL(source, bytes: bytes)
        } else { target = original }
        if !manager.fileExists(atPath: target.path) {
            let existing = try sources(source)
            var total = bytes.count
            for url in existing {
                guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                      size <= maximumBytes else { throw CocoaError(.fileReadTooLarge) }
                total += size
                guard total <= maximumRetainedBytes else { throw CocoaError(.fileWriteOutOfSpace) }
            }
            guard existing.count < maximumGenerations else { throw CocoaError(.fileWriteOutOfSpace) }
            try bytes.write(to: target, options: .withoutOverwriting)
        }
        guard try read(target) == bytes else { throw CocoaError(.fileReadCorruptFile) }
        try manager.setAttributes([.posixPermissions: 0o400], ofItemAtPath: target.path)
    }

    private static func sources(_ source: URL) throws -> [URL] {
        let prefix = source.lastPathComponent + ".original-day-migration"
        let entries = try FileManager.default.contentsOfDirectory(at: source.deletingLastPathComponent(),
                                                                 includingPropertiesForKeys: nil)
        let backups = entries.filter { $0.lastPathComponent == prefix || $0.lastPathComponent.hasPrefix(prefix + "-") }
        guard backups.count <= maximumGenerations else { throw CocoaError(.fileReadTooLarge) }
        return backups.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    static func priorSources(_ source: URL, excluding current: Data) throws -> [Data] {
        var total = 0, result: [Data] = []
        for url in try sources(source) {
            let bytes = try read(url)
            total += bytes.count
            guard total <= maximumRetainedBytes else { throw CocoaError(.fileReadTooLarge) }
            // The enumerated directory is fixed; file URL aliases are not identity.
            if url.pathExtension != "original-day-migration",
               url.lastPathComponent != generationURL(source, bytes: bytes).lastPathComponent {
                throw CocoaError(.fileReadCorruptFile)
            }
            if bytes != current { result.append(bytes) }
        }
        return result
    }
}
