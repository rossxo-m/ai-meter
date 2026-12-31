import Foundation

struct MeterSnapshot: Codable {
    let schema: String
    let generatedAt: String
    let device: Device
    let providers: [ProviderReading]
    let codexAccounts: [SavedAccount]?
    let claudeAccounts: [SavedAccount]?
    let activity: Activity?
    var retainedCodexHistories: [String: ReportedAccountHistory]? = nil
    // Received typed evidence is ephemeral and is excluded from the activity cache's encoding.
    var typedQuota: PeerQuotaFields = .init()

    enum CodingKeys: String, CodingKey {
        case schema, device, providers, activity
        case retainedCodexHistories = "retained_codex_histories"
        case generatedAt = "generated_at"
        case codexAccounts = "codex_accounts"
        case claudeAccounts = "claude_accounts"
    }

    /// Received history is retained independently of the latest quota snapshot.
    func retainingActivity(from previous: MeterSnapshot?) -> MeterSnapshot {
        guard let previous, previous.device.id == device.id else { return self }
        var result = MeterSnapshot(schema: schema, generatedAt: generatedAt, device: device, providers: providers,
                                   codexAccounts: codexAccounts, claudeAccounts: claudeAccounts,
                                   activity: Activity.retaining(activity, from: previous.activity), typedQuota: typedQuota)
        var histories = previous.reportedAccountHistories
        for (key, incoming) in reportedAccountHistories {
            var history = incoming
            history.history.daily = (histories[key]?.history.daily ?? [:]).merging(incoming.history.daily) { _, new in new }
            if history.history.lifetimeTokens == nil { history.history.lifetimeTokens = histories[key]?.history.lifetimeTokens }
            histories[key] = history
        }
        result.retainedCodexHistories = histories
        return result
    }

    /// A corrected receiver clock must not restamp future completeness evidence
    /// with an earlier receipt. Raw observations remain available independently.
    func quarantiningFutureCoverage(through receipt: Date) -> MeterSnapshot {
        var retained = activity
        retained?.deviceCoverage = activity?.deviceCoverage?.mapValues { $0.quarantiningFuture(through: receipt) }
        retained?.deviceDayCoverage = activity?.deviceDayCoverage?.mapValues { $0.quarantiningFuture(through: receipt) }
        return MeterSnapshot(schema: schema, generatedAt: generatedAt, device: device, providers: providers,
                             codexAccounts: codexAccounts, claudeAccounts: claudeAccounts, activity: retained,
                             retainedCodexHistories: retainedCodexHistories,
                             typedQuota: typedQuota.quarantiningFuture(through: receipt))
    }

    var hasValidDayHistory: Bool {
        guard let version = activity?.dayHistoryVersion else { return activity?.deviceDayHistory == nil && activity?.accountDayHistory == nil }
        return version == 1 && activity?.deviceDayHistory != nil
            && (activity?.deviceDayHistory ?? [:]).values.allSatisfy { $0.daySchema == 1 }
            && (activity?.accountDayHistory ?? [:]).values.allSatisfy { $0.daySchema == 1 }
    }

    /// Coverage is evidence available at receipt, never a forecast. Check both
    /// legacy and qualified lanes before either can be merged into retained runs.
    func hasValidCoverage(through receipt: Date) -> Bool {
        receipt.timeIntervalSince1970.isFinite
            && (activity?.deviceCoverage ?? [:]).values.allSatisfy { $0.isValid(through: receipt) }
            && (activity?.deviceDayCoverage ?? [:]).values.allSatisfy { $0.isValid(through: receipt) }
    }

    struct Device: Codable {
        let id: String
        let name: String
        let platform: String
    }

    struct ProviderReading: Codable {
        let provider: String
        let status: String
        let updatedAt: String?
        let plan: String?
        let account: String?
        let accountType: String?
        let workspace: String?
        let windows: [LimitWindow]
        let runway: Runway?
        let workCapacity: WorkCapacity?
        var sourceDevice: String? = nil
        var error: String? = nil
        var accountUuid: String? = nil
        var organizationUuid: String? = nil

        /// Relays preserve observations but cannot certify their origin's current health.
        var sourceHealthy: Bool {
            sourceDevice == nil && status == "ok" && error == nil
                && AccountReading.hasVerifiedOwner(provider: provider, account: accountUuid, organization: organizationUuid)
        }
        var displayStatus: String {
            guard sourceDevice == nil else { return "stale" }
            return status == "ok" && !sourceHealthy ? "stale" : status
        }

        enum CodingKeys: String, CodingKey {
            case provider, status, plan, account, workspace, windows, runway, error
            case sourceDevice = "source_device"
            case updatedAt = "updated_at"
            case accountType = "account_type"
            case workCapacity = "work_capacity"
            case accountUuid = "account_uuid"
            case organizationUuid = "organization_uuid"
        }
    }

    struct WorkCapacity: Codable {
        let hours: Double
        let quality: String
        let observedHours: Double
        let observedDays: Int
        let through: String

        enum CodingKeys: String, CodingKey {
            case hours, quality, through
            case observedHours = "observed_hours"
            case observedDays = "observed_days"
        }
    }

    struct Runway: Codable {
        let remainingPercent: Double?
        let hoursToReset: Double?
        let hoursToEmpty: Double?
        let state: String?

        enum CodingKeys: String, CodingKey {
            case state
            case remainingPercent = "remaining_pct"
            case hoursToReset = "hours_to_reset"
            case hoursToEmpty = "hours_to_empty"
        }
    }

    struct ReportedTokenHistory: Codable {
        var lifetimeTokens: Int64?
        var daily: [String: Int64]
        enum CodingKeys: String, CodingKey { case daily; case lifetimeTokens = "lifetime_tokens" }
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            lifetimeTokens = try container.decodeIfPresent(Int64.self, forKey: .lifetimeTokens)
            daily = try container.decodeIfPresent([String: Int64].self, forKey: .daily) ?? [:]
            let limit: Int64 = 9_000_000_000_000_000
            var total: Int64 = 0
            for count in daily.values {
                guard count >= 0, count <= limit - total else { throw DecodingError.dataCorruptedError(forKey: .daily, in: container, debugDescription: "Invalid reported history") }
                total += count
            }
            if let lifetimeTokens, !(0...limit).contains(lifetimeTokens) {
                throw DecodingError.dataCorruptedError(forKey: .lifetimeTokens, in: container, debugDescription: "Invalid reported lifetime")
            }
        }
    }
    struct ReportedAccountHistory: Codable {
        let account: String
        let source: String
        var history: ReportedTokenHistory
        var accountType: String? = nil
        var workspace: String? = nil
        var identity: String {
            "\(source.utf8.count):\(source)" + AccountReading.identity(provider: "codex", email: account, accountType: accountType, workspace: workspace)
        }
    }
    var reportedAccountHistories: [String: ReportedAccountHistory] {
        var histories: [String: ReportedAccountHistory] = [:]
        for record in (retainedCodexHistories ?? [:]).values { histories[record.identity] = record }
        for account in codexAccounts ?? [] {
            guard let history = account.history else { continue }
            let source = account.device ?? device.id
            var record = ReportedAccountHistory(account: account.email, source: source, history: history,
                                                accountType: account.accountType, workspace: account.workspace)
            let key = record.identity
            record.history.daily = (histories[key]?.history.daily ?? [:]).merging(history.daily) { _, new in new }
            if record.history.lifetimeTokens == nil { record.history.lifetimeTokens = histories[key]?.history.lifetimeTokens }
            histories[key] = record
        }
        return histories
    }

    struct SavedAccount: Codable {
        let email: String
        let device: String?
        let plan: String?
        let accountType: String?
        let workspace: String?
        let updatedAt: String
        let windows: [LimitWindow]
        let workCapacity: WorkCapacity?
        var sourceUnavailable: Bool? = nil
        var history: ReportedTokenHistory? = nil
        var accountUuid: String? = nil
        var organizationUuid: String? = nil

        enum CodingKeys: String, CodingKey {
            case sourceUnavailable = "source_unavailable"
            case email, device, plan, workspace, windows, history
            case accountType = "account_type"
            case updatedAt = "updated_at"
            case workCapacity = "work_capacity"
            case accountUuid = "account_uuid"
            case organizationUuid = "organization_uuid"
        }
    }

    struct LimitWindow: Codable {
        let id: String
        let label: String?
        let usedPercent: Double?
        let durationMinutes: Int?
        let resetsAt: String?

        enum CodingKeys: String, CodingKey {
            case id, label
            case usedPercent = "used_pct"
            case durationMinutes = "duration_min"
            case resetsAt = "resets_at"
        }
    }

    struct RetainedCounts: Codable, Equatable {
        let input: Int64
        let output: Int64
        let cacheRead: Int64
        let cacheWrite: Int64
        let requests: Int
        let cents: Double
        var total: Double { Double(input) + Double(output) + Double(cacheRead) + Double(cacheWrite) }
        var valid: Bool { [input, output, cacheRead, cacheWrite].allSatisfy { $0 >= 0 && $0 < Int64.max / 8 } && requests >= 0 && cents.isFinite && cents >= 0 }
    }
    struct DayContext: Codable {
        let timeZone: String
        let reconstruction: Bool

        var calendar: Calendar? { Self.cachedCalendar(timeZone: timeZone) }

        private final class CalendarBox {
            var entries: [String: Calendar] = [:]
        }

        private static let calendarCacheKey = NSString(string: "ai-meter.phone.day-calendars")

        private static func cachedCalendar(timeZone identifier: String) -> Calendar? {
            let dictionary = Thread.current.threadDictionary
            let box: CalendarBox
            if let existing = dictionary.object(forKey: calendarCacheKey) as? CalendarBox {
                box = existing
            } else {
                let created = CalendarBox()
                dictionary.setObject(created, forKey: calendarCacheKey)
                box = created
            }
            if let cached = box.entries[identifier] { return cached }
            guard let zone = TimeZone(identifier: identifier) else { return nil }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            if box.entries.count >= 16 { box.entries.removeAll(keepingCapacity: true) }
            box.entries[identifier] = calendar
            return calendar
        }
    }
    struct DayBucket: Codable {
        let context: DayContext
        let label: String
        let start: Double
        let end: Double
        let models: [String: RetainedCounts]
        let projects: [String: Int64]
        var date: Date { Date(timeIntervalSince1970: start) }
        var id: String { "gregorian/\(context.timeZone)/\(context.reconstruction ? "reconstructed" : "recorded")/\(label)/\(start)" }
        var valid: Bool {
            guard start.isFinite, end.isFinite, start < end, let cal = context.calendar else { return false }
            let dayDate = date
            guard let interval = cal.dateInterval(of: .day, for: dayDate) else { return false }
            let parts = cal.dateComponents([.era, .year, .month, .day], from: dayDate)
            guard parts.era == 1, let year = parts.year, (1...9999).contains(year),
                  let month = parts.month, let day = parts.day,
                  interval.start == dayDate, interval.end.timeIntervalSince1970 == end else { return false }
            return Self.matchesDayLabel(label, year: year, month: month, day: day)
                && models.values.allSatisfy(\.valid) && projects.values.allSatisfy { $0 >= 0 && $0 < Int64.max / 8 }
        }

        private static func matchesDayLabel(_ label: String, year: Int, month: Int, day: Int) -> Bool {
            var label = label
            return label.withUTF8 { bytes in
                guard bytes.count == 10, bytes[4] == 45, bytes[7] == 45 else { return false }
                return bytes[0] == UInt8(48 + (year / 1000) % 10)
                    && bytes[1] == UInt8(48 + (year / 100) % 10)
                    && bytes[2] == UInt8(48 + (year / 10) % 10)
                    && bytes[3] == UInt8(48 + year % 10)
                    && bytes[5] == UInt8(48 + (month / 10) % 10)
                    && bytes[6] == UInt8(48 + month % 10)
                    && bytes[8] == UInt8(48 + (day / 10) % 10)
                    && bytes[9] == UInt8(48 + day % 10)
            }
        }
    }
    struct DayHistory: Codable {
        let daySchema: Int
        let legacyDayLabels: Set<String>?
        let days: [String: [String: RetainedCounts]]
        let projects: [String: [String: Int64]]
        let dailyTotalsOnly: [String: Int64]
        let dayBuckets: [String: DayBucket]
        var unresolvedDays: [String: [String: RetainedCounts]]? = nil
        var unresolvedProjects: [String: [String: Int64]]? = nil
        var unresolvedTotals: [String: Int64]? = nil
        let overlappingDayBuckets: [String: DayBucket]?
        let overlappingLegacyDays: [String: [String: RetainedCounts]]?
        let overlappingLegacyProjects: [String: [String: Int64]]?
        let overlappingLegacyTotals: [String: Int64]?
        let priorPublisherDays: [String: [String: RetainedCounts]]?
        let priorPublisherProjects: [String: [String: Int64]]?
        let priorPublisherTotals: [String: Int64]?
        enum CodingKeys: String, CodingKey { case priorPublisherDays, priorPublisherProjects, priorPublisherTotals, daySchema, legacyDayLabels, days, projects, dailyTotalsOnly, dayBuckets, overlappingDayBuckets, overlappingLegacyDays, overlappingLegacyProjects, overlappingLegacyTotals, unresolvedDays, unresolvedProjects, unresolvedTotals }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            daySchema = try c.decode(Int.self, forKey: .daySchema)
            legacyDayLabels = try c.decodeIfPresent(Set<String>.self, forKey: .legacyDayLabels)
            days = try c.decode([String: [String: RetainedCounts]].self, forKey: .days)
            projects = try c.decode([String: [String: Int64]].self, forKey: .projects)
            dailyTotalsOnly = try c.decode([String: Int64].self, forKey: .dailyTotalsOnly)
            dayBuckets = try c.decode([String: DayBucket].self, forKey: .dayBuckets)
            overlappingDayBuckets = try c.decodeIfPresent([String: DayBucket].self, forKey: .overlappingDayBuckets)
            overlappingLegacyDays = try c.decodeIfPresent([String: [String: RetainedCounts]].self, forKey: .overlappingLegacyDays)
            overlappingLegacyProjects = try c.decodeIfPresent([String: [String: Int64]].self, forKey: .overlappingLegacyProjects)
            overlappingLegacyTotals = try c.decodeIfPresent([String: Int64].self, forKey: .overlappingLegacyTotals)
            priorPublisherDays = try c.decodeIfPresent([String: [String: RetainedCounts]].self, forKey: .priorPublisherDays)
            priorPublisherProjects = try c.decodeIfPresent([String: [String: Int64]].self, forKey: .priorPublisherProjects)
            priorPublisherTotals = try c.decodeIfPresent([String: Int64].self, forKey: .priorPublisherTotals)
            guard valid else { throw DecodingError.dataCorruptedError(forKey: .dayBuckets, in: c, debugDescription: "Invalid day ownership or counts") }
            // Derive unresolved evidence from canonical raw maps; redundant wire
            // projections cannot manufacture absence or zero coverage.
            var remainder = days, remainderProjects = projects
            for bucket in dayBuckets.values {
                for (model, count) in bucket.models {
                    guard let raw = remainder[bucket.label]?[model] else { continue }
                    let cents = raw.cents - count.cents
                    remainder[bucket.label]?[model] = RetainedCounts(input: raw.input - count.input, output: raw.output - count.output,
                        cacheRead: raw.cacheRead - count.cacheRead, cacheWrite: raw.cacheWrite - count.cacheWrite,
                        requests: raw.requests - count.requests, cents: abs(cents) < 1e-8 ? 0 : cents)
                }
                for (project, count) in bucket.projects { remainderProjects[bucket.label]?[project, default: 0] -= count }
            }
            let zero = RetainedCounts(input: 0, output: 0, cacheRead: 0, cacheWrite: 0, requests: 0, cents: 0)
            for label in Set(dayBuckets.values.map(\.label)) where !(legacyDayLabels ?? []).contains(label) {
                if remainder[label]?.values.allSatisfy({ $0 == zero }) == true { remainder[label] = nil }
                if remainderProjects[label]?.values.allSatisfy({ $0 == 0 }) == true { remainderProjects[label] = nil }
            }
            unresolvedDays = remainder; unresolvedProjects = remainderProjects; unresolvedTotals = dailyTotalsOnly
        }
        var valid: Bool {
            let limit: Int64 = 9_000_000_000_000_000
            func validMaps(_ maps: [String: [String: RetainedCounts]]) -> Bool {
                var total: Int64 = 0, requests: Int64 = 0
                var cents = 0.0
                for models in maps.values { for count in models.values {
                    guard count.valid else { return false }
                    for field in [count.input, count.output, count.cacheRead, count.cacheWrite] {
                        guard field <= limit - total else { return false }; total += field
                    }
                    guard Int64(count.requests) <= limit - requests else { return false }
                    requests += Int64(count.requests); cents += count.cents
                    guard cents.isFinite else { return false }
                } }
                return true
            }
            func validTotals(_ values: [Int64]) -> Bool {
                var total: Int64 = 0
                for value in values { guard value >= 0, value <= limit - total else { return false }; total += value }
                return true
            }
            guard daySchema == 1, validMaps(days), validMaps(overlappingLegacyDays ?? [:]), validMaps(priorPublisherDays ?? [:]),
                  validMaps(dayBuckets.mapValues(\.models)), validMaps((overlappingDayBuckets ?? [:]).mapValues(\.models)),
                  dayBuckets.allSatisfy({ $0.key == $0.value.id && $0.value.valid }), (overlappingDayBuckets ?? [:]).allSatisfy({ $0.key == $0.value.id && $0.value.valid }),
                  validTotals(Array((priorPublisherTotals ?? [:]).values)), validTotals((priorPublisherProjects ?? [:]).values.flatMap { $0.values }), validTotals(Array(dailyTotalsOnly.values)), validTotals(Array((overlappingLegacyTotals ?? [:]).values)),
                  validTotals(projects.values.flatMap { $0.values }), validTotals((overlappingLegacyProjects ?? [:]).values.flatMap { $0.values }),
                  validTotals(dayBuckets.values.flatMap { $0.projects.values }),
                  validTotals((overlappingDayBuckets ?? [:]).values.flatMap { $0.projects.values }) else { return false }
            var remaining = days.mapValues { $0.mapValues { [$0.input, $0.output, $0.cacheRead, $0.cacheWrite, Int64($0.requests)] } }
            var costs = days.mapValues { $0.mapValues(\.cents) }
            var remainingProjects = projects
            for bucket in dayBuckets.values {
                for (model, count) in bucket.models {
                    guard var fields = remaining[bucket.label]?[model], let cents = costs[bucket.label]?[model] else { return false }
                    let owned = [count.input, count.output, count.cacheRead, count.cacheWrite, Int64(count.requests)]
                    for index in fields.indices { guard fields[index] >= owned[index] else { return false }; fields[index] -= owned[index] }
                    guard cents + 1e-8 >= count.cents else { return false }
                    remaining[bucket.label]?[model] = fields; costs[bucket.label]?[model] = cents - count.cents
                }
                for (project, count) in bucket.projects {
                    guard let raw = remainingProjects[bucket.label]?[project], raw >= count else { return false }
                    remainingProjects[bucket.label]?[project] = raw - count
                }
            }
            return true
        }
        var hasUnresolved: Bool {
            !(unresolvedDays ?? [:]).isEmpty || !(unresolvedProjects ?? [:]).isEmpty || !(unresolvedTotals ?? [:]).isEmpty
        }
    }

    struct Activity: Codable {
        let device: [String: [String: [String: TokenCounts]]]?
        var deviceCoverage: [String: DeviceCoverage]?
        let deviceProjects: [String: [String: [String: Double]]]?
        var historyState: [String: String]? = nil
        var dayHistoryVersion: Int? = nil
        var deviceDayHistory: [String: DayHistory]? = nil
        var accountDayHistory: [String: DayHistory]? = nil
        var deviceDayCoverage: [String: DeviceCoverage]? = nil
        var deviceHours: [String: [String: Int64]]? = nil
        var deviceFine: [String: [String: [String: Int64]]]? = nil

        enum CodingKeys: String, CodingKey {
            case device
            case historyState = "history_state"
            case dayHistoryVersion = "day_history_version"
            case deviceDayHistory = "device_day_history"
            case accountDayHistory = "account_day_history"
            case deviceDayCoverage = "device_day_coverage"
            case deviceCoverage = "device_coverage"
            case deviceProjects = "device_projects"
            case deviceHours = "device_hours"
            case deviceFine = "device_fine"
        }

        static func retaining(_ incoming: Activity?, from previous: Activity?) -> Activity? {
            guard let previous else { return incoming }
            guard let incoming else { return previous }
            var result = Activity(device: mergeBuckets(previous.device, incoming.device),
                                  deviceCoverage: retainedCoverage(previous.deviceCoverage, incoming.deviceCoverage),
                                  deviceProjects: mergeBuckets(previous.deviceProjects, incoming.deviceProjects))
            result.historyState = incoming.historyState
            result.dayHistoryVersion = incoming.dayHistoryVersion ?? previous.dayHistoryVersion
            result.deviceDayHistory = previous.deviceDayHistory
            if let incomingHistory = incoming.deviceDayHistory {
                result.deviceDayHistory = (previous.deviceDayHistory ?? [:]).merging(incomingHistory) { _, new in new }
            }
            result.accountDayHistory = previous.accountDayHistory
            if let incomingHistory = incoming.accountDayHistory {
                result.accountDayHistory = (previous.accountDayHistory ?? [:]).merging(incomingHistory) { _, new in new }
            }
            var incomingCoverage = incoming.deviceDayCoverage
            for (provider, evidence) in incoming.deviceDayCoverage ?? [:] where incoming.deviceDayHistory?[provider] == nil {
                // Omission retains the last-good set, but cannot extend its proof with
                // bounds supplied independently of an authoritative day set.
                incomingCoverage?[provider] = DeviceCoverage(status: evidence.status, reason: evidence.reason,
                    daily: nil, hourly: evidence.hourly, fine: evidence.fine, dailyIntervals: [],
                    hourlyIntervals: evidence.hourlyIntervals, fineIntervals: evidence.fineIntervals,
                    hourlyHorizon: evidence.hourlyHorizon, fineHorizon: evidence.fineHorizon)
            }
            result.deviceDayCoverage = retainedCoverage(previous.deviceDayCoverage, incomingCoverage)
            result.deviceHours = mergeBuckets(previous.deviceHours, incoming.deviceHours)
            result.deviceFine = mergeBuckets(previous.deviceFine, incoming.deviceFine)
            return result
        }

        private static func retainedCoverage(_ previous: [String: DeviceCoverage]?,
                                             _ incoming: [String: DeviceCoverage]?) -> [String: DeviceCoverage]? {
            guard let incoming else { return previous }
            var retained = previous ?? [:]
            for (provider, coverage) in incoming {
                retained[provider] = coverage.retaining(from: previous?[provider])
            }
            return retained
        }

        /// A provider's supplied bucket replaces all its models/projects, including an empty tombstone.
        /// Omitted providers and time buckets survive; polls never add to an existing count.
        private static func mergeBuckets<T>(_ previous: [String: [String: T]]?,
                                            _ incoming: [String: [String: T]]?) -> [String: [String: T]]? {
            guard let incoming else { return previous }
            var retained = previous ?? [:]
            for (bucket, providers) in incoming {
                retained[bucket, default: [:]].merge(providers) { _, new in new }
            }
            return retained
        }
    }

    struct DeviceCoverage: Codable {
        let status: String
        let reason: String?
        let daily: CoverageInterval?
        let hourly: CoverageInterval?
        let fine: CoverageInterval?
        var dailyIntervals: [CoverageInterval]? = nil
        var hourlyIntervals: [CoverageInterval]? = nil
        var fineIntervals: [CoverageInterval]? = nil
        var dailyHorizon: CoverageInterval? = nil
        var hourlyHorizon: CoverageInterval? = nil
        var fineHorizon: CoverageInterval? = nil

        enum CodingKeys: String, CodingKey {
            case status, reason, daily, hourly, fine
            case dailyIntervals = "daily_intervals"
            case hourlyIntervals = "hourly_intervals"
            case fineIntervals = "fine_intervals"
            case dailyHorizon = "daily_horizon"
            case hourlyHorizon = "hourly_horizon"
            case fineHorizon = "fine_horizon"
        }

        func quarantiningFuture(through receipt: Date) -> DeviceCoverage {
            guard !isValid(through: receipt) else { return self }
            func valid(_ interval: CoverageInterval) -> Bool {
                interval.dateRange.map { $0.upperBound <= receipt } ?? false
            }
            return DeviceCoverage(status: "partial", reason: "Coverage beyond the corrected receipt time is unverified",
                daily: daily.flatMap { valid($0) ? $0 : nil },
                hourly: hourly.flatMap { valid($0) ? $0 : nil },
                fine: fine.flatMap { valid($0) ? $0 : nil },
                dailyIntervals: verifiedDaily.filter(valid),
                hourlyIntervals: verified(hourlyIntervals, bound: hourly).filter(valid),
                fineIntervals: verified(fineIntervals, bound: fine).filter(valid),
                dailyHorizon: dailyHorizon.flatMap { valid($0) ? $0 : nil },
                hourlyHorizon: hourlyHorizon.flatMap { valid($0) ? $0 : nil },
                fineHorizon: fineHorizon.flatMap { valid($0) ? $0 : nil })
        }

        func isValid(through receipt: Date) -> Bool {
            guard ["complete", "partial", "unknown"].contains(status) else { return false }
            let bounds = [daily, hourly, fine, dailyHorizon, hourlyHorizon, fineHorizon].compactMap { $0 }
            func valid(_ interval: CoverageInterval) -> Bool {
                guard let range = interval.dateRange else { return false }
                return range.upperBound <= receipt
            }
            return bounds.allSatisfy(valid)
                && [dailyIntervals, hourlyIntervals, fineIntervals].allSatisfy { ($0 ?? []).allSatisfy(valid) }
        }

        /// Explicit verified runs can certify older history even when the latest scan is partial.
        var verifiedDaily: [CoverageInterval] { verified(dailyIntervals, bound: daily) }

        private func verified(_ intervals: [CoverageInterval]?, bound: CoverageInterval?) -> [CoverageInterval] {
            intervals ?? (status == "complete" ? bound.map { [$0] } ?? [] : [])
        }

        func retaining(from previous: DeviceCoverage?) -> DeviceCoverage {
            guard let previous else { return self }
            var retained = self
            retained.dailyIntervals = CoverageInterval.retaining(previous.verifiedDaily,
                incoming: verifiedDaily, bound: daily, horizon: dailyHorizon)
            retained.hourlyIntervals = CoverageInterval.retaining(previous.verified(previous.hourlyIntervals, bound: previous.hourly),
                incoming: verified(hourlyIntervals, bound: hourly), bound: hourly, horizon: hourlyHorizon)
            retained.fineIntervals = CoverageInterval.retaining(previous.verified(previous.fineIntervals, bound: previous.fine),
                incoming: verified(fineIntervals, bound: fine), bound: fine, horizon: fineHorizon)
            return retained
        }
    }

    struct CoverageInterval: Codable {
        let since: String
        let through: String

        var dateRange: ClosedRange<Date>? {
            guard let start = MeterDate.parse(since), let end = MeterDate.parse(through), start <= end else { return nil }
            return start...end
        }

        static func retaining(_ previous: [CoverageInterval], incoming: [CoverageInterval],
                              bound: CoverageInterval?, horizon: CoverageInterval? = nil) -> [CoverageInterval] {
            // A narrow verified run does not supersede the wider inspected horizon.
            let inspected = (incoming + [bound, horizon].compactMap { $0 }).compactMap(\.dateRange)
            guard let since = inspected.map(\.lowerBound).min(), let through = inspected.map(\.upperBound).max() else {
                return previous
            }
            var ranges = incoming.compactMap(\.dateRange)
            for old in previous.compactMap(\.dateRange) {
                if old.upperBound <= since || old.lowerBound >= through { ranges.append(old); continue }
                if old.lowerBound < since { ranges.append(old.lowerBound...since) }
                if old.upperBound > through { ranges.append(through...old.upperBound) }
            }
            return merged(ranges)
        }

        static func merged(_ ranges: [ClosedRange<Date>]) -> [CoverageInterval] {
            var merged: [ClosedRange<Date>] = []
            for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
                if let last = merged.last, last.upperBound >= range.lowerBound {
                    merged[merged.count - 1] = last.lowerBound...max(last.upperBound, range.upperBound)
                } else { merged.append(range) }
            }
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return merged.map { CoverageInterval(since: formatter.string(from: $0.lowerBound),
                                                through: formatter.string(from: $0.upperBound)) }
        }
    }

    struct TokenCounts: Codable {
        let input: Int64?
        let output: Int64?
        let cacheRead: Int64?
        let cacheWrite: Int64?
        var requests: Int? = nil
        var cents: Double? = nil

        enum CodingKeys: String, CodingKey {
            case input, output, requests, cents
            case cacheRead = "cache_read"
            case cacheWrite = "cache_write"
        }

        var total: Double {
            [input, output, cacheRead, cacheWrite].compactMap { $0 }.reduce(0.0) { $0 + Double(max(0, $1)) }
        }
    }
}

enum MeterDate {
    static func parse(_ text: String?) -> Date? {
        guard let text else { return nil }
        if let fast = fastISO8601(text) { return fast }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }

    /// `YYYY-MM-DDTHH:MM:SS[.fff…](Z|±HH:MM)` without formatters or heap allocations.
    private static func fastISO8601(_ text: String) -> Date? {
        var text = text
        return text.withUTF8 { bytes in
            guard bytes.count >= 20, bytes[4] == 45, bytes[7] == 45, bytes[10] == 84,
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
                  (1...9999).contains(year), (1...12).contains(month),
                  (1...daysInMonth(year: year, month: month)).contains(day),
                  hour < 24, minute < 60, second < 60 else { return nil }
            var index = 19
            var fraction = 0.0
            if index < bytes.count, bytes[index] == 46 {
                index += 1
                var digits = 0
                var fracValue: Int64 = 0
                var fracScale = 1.0
                while index < bytes.count, bytes[index] >= 48, bytes[index] <= 57 {
                    if digits < 9 {
                        fracValue = fracValue * 10 + Int64(bytes[index] - 48)
                        fracScale *= 10
                    }
                    digits += 1
                    index += 1
                }
                guard digits > 0 else { return nil }
                fraction = Double(fracValue) / fracScale
            }
            guard index < bytes.count else { return nil }
            var offset = 0
            if bytes[index] == 90 || bytes[index] == 122 {
                index += 1
            } else if bytes[index] == 43 || bytes[index] == 45, index + 6 <= bytes.count, bytes[index + 3] == 58,
                      let hours = number(index + 1, 2), let minutes = number(index + 4, 2),
                      hours < 24, minutes < 60 {
                offset = (hours * 3_600 + minutes * 60) * (bytes[index] == 43 ? 1 : -1)
                index += 6
            } else {
                return nil
            }
            guard index == bytes.count else { return nil }
            let y = month <= 2 ? year - 1 : year
            let era = (y >= 0 ? y : y - 399) / 400
            let yoe = y - era * 400
            let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
            let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
            let days = era * 146_097 + doe - 719_468
            let wholeSeconds = Int64(days) * 86_400 + Int64(hour * 3_600 + minute * 60 + second - offset)
            return Date(timeIntervalSince1970: Double(wholeSeconds) + fraction)
        }
    }

    private static func daysInMonth(year: Int, month: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: return 31
        case 4, 6, 9, 11: return 30
        case 2: return (year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)) ? 29 : 28
        default: return 0
        }
    }
}

extension MeterSnapshot {
    init(from decoder: Decoder) throws {
        let keys = try decoder.container(keyedBy: CodingKeys.self)
        schema = try keys.decode(String.self, forKey: .schema)
        generatedAt = try keys.decode(String.self, forKey: .generatedAt)
        device = try keys.decode(Device.self, forKey: .device)
        providers = try Self.readProviders(keys)
        codexAccounts = try keys.decodeIfPresent([SavedAccount].self, forKey: .codexAccounts)
        claudeAccounts = try keys.decodeIfPresent([SavedAccount].self, forKey: .claudeAccounts)
        activity = try keys.decodeIfPresent(Activity.self, forKey: .activity)
        retainedCodexHistories = try keys.decodeIfPresent([String: ReportedAccountHistory].self, forKey: .retainedCodexHistories)
        typedQuota = (try? PeerQuotaFields(from: decoder)) ?? .init()
    }

    private static func readProviders(_ keys: KeyedDecodingContainer<CodingKeys>) throws -> [ProviderReading] {
        enum IdentityKeys: String, CodingKey { case provider, identity = "account_identity" }
        var list = try keys.nestedUnkeyedContainer(forKey: .providers)
        var decoded: [ProviderReading] = []
        while !list.isAtEnd {
            let row = try list.superDecoder()
            // A declared typed identity uses the strict peer lane, even if the identity
            // cannot be validated. Its quota must never fall through to legacy cards.
            if let fields = try? row.container(keyedBy: IdentityKeys.self),
               fields.contains(.identity), try !fields.decodeNil(forKey: .identity),
               (try? fields.decode(PeerQuotaReading.Provider.self, forKey: .provider)) != nil {
                continue
            }
            decoded.append(try ProviderReading(from: row))
        }
        return decoded
    }

    func typedQuotaAccounts(fetchedAt: Date, now: Date) -> [PeerQuotaReading] {
        typedQuota.readings(generatedAt: PeerQuotaFields.date(generatedAt), fetchedAt: fetchedAt, now: now)
    }
}

extension MeterSnapshot.ProviderReading {
    init(from decoder: Decoder) throws {
        let keys = try decoder.container(keyedBy: CodingKeys.self)
        provider = try keys.decode(String.self, forKey: .provider)
        status = try keys.decode(String.self, forKey: .status)
        updatedAt = try keys.decodeIfPresent(String.self, forKey: .updatedAt)
        plan = try keys.decodeIfPresent(String.self, forKey: .plan)
        account = try keys.decodeIfPresent(String.self, forKey: .account)
        accountType = try keys.decodeIfPresent(String.self, forKey: .accountType)
        workspace = try keys.decodeIfPresent(String.self, forKey: .workspace)
        windows = try keys.decode([MeterSnapshot.LimitWindow].self, forKey: .windows)
        runway = try keys.decodeIfPresent(MeterSnapshot.Runway.self, forKey: .runway)
        workCapacity = try keys.decodeIfPresent(MeterSnapshot.WorkCapacity.self, forKey: .workCapacity)
        sourceDevice = try keys.decodeIfPresent(String.self, forKey: .sourceDevice)
        error = try keys.decodeIfPresent(String.self, forKey: .error)
        accountUuid = AccountReading.ownerIdentifier(try? keys.decode(String.self, forKey: .accountUuid))
        organizationUuid = AccountReading.ownerIdentifier(try? keys.decode(String.self, forKey: .organizationUuid))
    }
}

extension MeterSnapshot.SavedAccount {
    init(from decoder: Decoder) throws {
        let keys = try decoder.container(keyedBy: CodingKeys.self)
        email = try keys.decode(String.self, forKey: .email)
        device = try keys.decodeIfPresent(String.self, forKey: .device)
        plan = try keys.decodeIfPresent(String.self, forKey: .plan)
        accountType = try keys.decodeIfPresent(String.self, forKey: .accountType)
        workspace = try keys.decodeIfPresent(String.self, forKey: .workspace)
        updatedAt = try keys.decode(String.self, forKey: .updatedAt)
        windows = try keys.decode([MeterSnapshot.LimitWindow].self, forKey: .windows)
        workCapacity = try keys.decodeIfPresent(MeterSnapshot.WorkCapacity.self, forKey: .workCapacity)
        sourceUnavailable = try keys.decodeIfPresent(Bool.self, forKey: .sourceUnavailable)
        history = try keys.decodeIfPresent(MeterSnapshot.ReportedTokenHistory.self, forKey: .history)
        accountUuid = AccountReading.ownerIdentifier(try? keys.decode(String.self, forKey: .accountUuid))
        organizationUuid = AccountReading.ownerIdentifier(try? keys.decode(String.self, forKey: .organizationUuid))
    }
}

struct SavedPeer: Codable, Identifiable {
    let host: String
    let fetchedAt: Date
    let snapshot: MeterSnapshot
    var id: String { host }
    func isHistorical(now: Date) -> Bool {
        let receivedOld = !ReadingFreshness.isRecent(fetchedAt, now: now)
        let sourceOld = !ReadingFreshness.isRecent(MeterDate.parse(snapshot.generatedAt), now: now)
        return receivedOld || sourceOld
    }
}

extension SavedPeer {
    static func typedQuotaSources(_ peers: [Self], failedHosts: Set<String>, now: Date) -> [PeerQuotaSource] {
        let unique = Dictionary(grouping: peers, by: { $0.snapshot.device.id }).compactMap { group in
            group.value.max { lhs, rhs in
                (MeterDate.parse(lhs.snapshot.generatedAt) ?? .distantPast, lhs.fetchedAt, lhs.host) <
                    (MeterDate.parse(rhs.snapshot.generatedAt) ?? .distantPast, rhs.fetchedAt, rhs.host)
            }
        }
        return unique.compactMap { peer in
            let readings = peer.snapshot.typedQuotaAccounts(fetchedAt: peer.fetchedAt, now: now)
            guard !readings.isEmpty else { return nil }
            let generation = PeerQuotaFields.date(peer.snapshot.generatedAt)
            return PeerQuotaSource(id: peer.snapshot.device.id, name: peer.snapshot.device.name,
                transportCurrent: !failedHosts.contains(peer.host) && PeerQuotaFields.transportIsCurrent(
                    generatedAt: generation, fetchedAt: peer.fetchedAt, now: now), readings: readings)
        }
    }
}

struct AccountReading: Identifiable {
    let provider: String
    let email: String
    let plan: String?
    let accountType: String?
    let workspace: String?
    let updatedAt: Date
    let windows: [MeterSnapshot.LimitWindow]
    let host: String?
    let workCapacity: MeterSnapshot.WorkCapacity?
    let sourceHealthy: Bool
    let originDevice: String?
    let accountUuid: String?
    let organizationUuid: String?
    var ownerLabel: String?
    var displayName: String { ownerLabel.map { $0 + " · " + (workspace ?? email) } ?? (workspace ?? email) }
    init(provider: String, email: String, plan: String?, accountType: String?, workspace: String?,
         updatedAt: Date, windows: [MeterSnapshot.LimitWindow], host: String? = nil,
         workCapacity: MeterSnapshot.WorkCapacity? = nil, sourceHealthy: Bool = true, originDevice: String? = nil,
         accountUuid: String? = nil, organizationUuid: String? = nil) {
        self.provider = provider
        self.email = email
        self.plan = plan
        self.accountType = accountType
        self.workspace = workspace
        self.updatedAt = updatedAt
        self.windows = windows
        self.host = host
        self.workCapacity = workCapacity
        self.sourceHealthy = sourceHealthy
            && Self.hasVerifiedOwner(provider: provider, account: accountUuid, organization: organizationUuid)
        self.originDevice = originDevice
        self.accountUuid = accountUuid
        self.organizationUuid = organizationUuid
    }
    var id: String {
        Self.identity(provider: provider, email: email, accountType: accountType, workspace: workspace,
                      accountUuid: accountUuid, organizationUuid: organizationUuid)
    }

    static func hasVerifiedOwner(provider: String, account: String?, organization: String?) -> Bool {
        provider != "claude" || claudeOwnerIdentity(account: account, organization: organization) != nil
    }

    private static func claudeOwnerIdentity(account: String?, organization: String?) -> String? {
        guard let account = ownerIdentifier(account), let organization = ownerIdentifier(organization) else { return nil }
        return "claude-owner-v1/" + [account, organization].map { "\($0.utf8.count):\($0)" }.joined()
    }

    static func ownerIdentifier(_ value: String?) -> String? {
        guard let value, !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !normalized.isEmpty && normalized.utf8.count <= 128 ? normalized : nil
    }

    static func withOwnerLabels(_ accounts: [Self]) -> [Self] {
        let groups = Dictionary(grouping: accounts.filter { $0.provider == "claude" },
                                by: { ($0.workspace ?? $0.email).trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        return accounts.map { account in
            var result = account
            guard account.provider == "claude" else { return result }
            guard let organization = ownerIdentifier(account.organizationUuid), let owner = ownerIdentifier(account.accountUuid) else {
                result.ownerLabel = "Unverified organization"; return result
            }
            let group = groups[(account.workspace ?? account.email).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] ?? []
            guard group.count > 1 else { return result }
            var label = "Org " + distinctSuffix(organization, among: group.compactMap { ownerIdentifier($0.organizationUuid) })
            let sameOrganization = group.filter { ownerIdentifier($0.organizationUuid) == organization }
            if sameOrganization.count > 1 {
                label += " / Account " + distinctSuffix(owner, among: sameOrganization.compactMap { ownerIdentifier($0.accountUuid) })
            }
            result.ownerLabel = label
            return result
        }
    }

    private static func distinctSuffix(_ value: String, among identifiers: [String]) -> String {
        var length = 8
        while identifiers.contains(where: { $0 != value && $0.suffix(length) == value.suffix(length) }) && length < value.count {
            length += 4
        }
        return String(value.suffix(length))
    }

    static func identity(provider: String, email: String, accountType: String?, workspace: String?,
                         accountUuid: String? = nil, organizationUuid: String? = nil) -> String {
        if provider == "claude", let owner = claudeOwnerIdentity(account: accountUuid, organization: organizationUuid) {
            return owner
        }
        return [provider, email, accountType ?? "", workspace ?? ""].map {
            let value = $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return "\(value.utf8.count):\(value)"
        }.joined()
    }
}

struct CapacityPlan {
    struct Slot {
        let account: AccountReading
        let capacity: MeterSnapshot.WorkCapacity
        let deadline: Date
        let hours: Double
    }
    let slots: [Slot]
    let feasibleHours: Double
    let measuredAccountCount: Int
    var horizon: Date? { slots.last?.deadline }

    static func make(accounts: [AccountReading], unavailableHosts: Set<String>, now: Date) -> CapacityPlan {
        let slots = accounts.compactMap { account -> Slot? in
            guard let host = account.host, !unavailableHosts.contains(host),
                  account.sourceHealthy,
                  ReadingFreshness.isRecent(account.updatedAt, now: now),
                  let capacity = account.workCapacity, capacity.hours.isFinite, capacity.hours >= 0,
                  capacity.observedHours >= 3, capacity.observedDays >= 2,
                  capacity.quality == "ready" || capacity.quality == "early",
                  let deadline = MeterDate.parse(capacity.through), deadline > now else { return nil }
            let remaining = deadline.timeIntervalSince(now) / 3_600
            return Slot(account: account, capacity: capacity, deadline: deadline,
                        hours: min(capacity.hours, remaining))
        }.sorted { ($0.deadline, $0.account.id) < ($1.deadline, $1.account.id) }
        // Allocate only hours that still fit after the preceding account's work.
        var elapsed = 0.0
        let sequenced = slots.map { slot in
            let hours = min(slot.hours, max(0, slot.deadline.timeIntervalSince(now) / 3_600 - elapsed))
            elapsed += hours
            return Slot(account: slot.account, capacity: slot.capacity, deadline: slot.deadline, hours: hours)
        }.filter { $0.hours > 0 }
        return CapacityPlan(slots: sequenced, feasibleHours: elapsed, measuredAccountCount: slots.count)
    }
}

struct BurnPoint: Identifiable {
    let day: Date
    let provider: String
    let tokens: Double
    var id: String { "\(day.timeIntervalSince1970):\(provider)" }
}

struct BurnCoverageIssue: Identifiable {
    let device: String
    let provider: String
    let status: String
    let reason: String?
    var id: String { "\(device)|\(provider)" }
}

struct ActivityBreakdown: Identifiable {
    let day: Date
    let provider: String
    let name: String
    let tokens: Double
    var id: String { "\(day.timeIntervalSince1970):\(provider):\(name)" }
}

enum BurnScale {
    static func maximum(_ points: [BurnPoint], stacked: Bool) -> Double {
        let highest: Double
        if stacked {
            highest = Dictionary(grouping: points, by: \.day).values
                .map { $0.reduce(0.0) { $0 + $1.tokens } }.max() ?? 0
        } else {
            highest = points.map(\.tokens).max() ?? 0
        }
        return max(1, highest * 1.12)
    }
}

enum BurnLineSeries {
    static func identifiers(_ points: [BurnPoint], calendar: Calendar = .current) -> [String: String] {
        var identifiers: [String: String] = [:]
        for (provider, values) in Dictionary(grouping: points, by: \.provider) {
            var previous: Date?
            var segment = 0
            for point in values.sorted(by: { $0.day < $1.day }) {
                if let previous, calendar.dateComponents([.day], from: previous, to: point.day).day != 1 {
                    segment += 1
                }
                identifiers[point.id] = "\(provider):\(segment)"
                previous = point.day
            }
        }
        return identifiers
    }
}

enum BurnRange {
    static func domain(days: Int, now: Date, calendar: Calendar = .current) -> ClosedRange<Date> {
        let today = calendar.startOfDay(for: now)
        let start = calendar.date(byAdding: .day, value: 1 - days, to: today) ?? today
        let end = calendar.date(byAdding: .day, value: 1, to: today) ?? now
        return start...end
    }
}

/// Only qualified timestamp-derived buckets certify dates. Legacy sources remain unresolved.
/// This view-only reader never rewrites the retained wire buckets.
private struct DailyActivityAggregator {
    var tokens: [Date: [String: Double]] = [:]
    var models: [Date: [String: [String: Double]]] = [:]
    var projects: [Date: [String: [String: Double]]] = [:]
    private let wireCalendar: Calendar

    init(calendar: Calendar) {
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        wireCalendar = gregorian
    }

    mutating func append(_ snapshot: MeterSnapshot, now: Date) -> [String: String] {
        var issues: [String: String] = [:]
        let tokenBuckets = snapshot.activity?.device ?? [:]
        if snapshot.activity?.dayHistoryVersion == 1, let histories = snapshot.activity?.deviceDayHistory {
            for provider in ["claude", "codex"] { issues[provider] = "No authoritative retained day set received" }
            for (provider, history) in histories {
                guard history.daySchema == 1 else { issues[provider] = "Unsupported retained day evidence"; continue }
                issues[provider] = nil
                if history.hasUnresolved { issues[provider] = "Retained labels have unresolved calendar/timezone provenance" }
                if !(history.overlappingDayBuckets ?? [:]).isEmpty || !(history.overlappingLegacyDays ?? [:]).isEmpty
                    || !(history.priorPublisherDays ?? [:]).isEmpty || !(history.priorPublisherProjects ?? [:]).isEmpty || !(history.priorPublisherTotals ?? [:]).isEmpty || !(history.overlappingLegacyProjects ?? [:]).isEmpty || !(history.overlappingLegacyTotals ?? [:]).isEmpty || tokenBuckets.values.contains(where: { $0[provider] != nil })
                    || (snapshot.activity?.deviceProjects ?? [:]).values.contains(where: { $0[provider] != nil }) {
                    issues[provider] = "Separate retained sources may overlap; unique daily totals are unresolved"
                }
                for bucket in history.dayBuckets.values {
                    guard bucket.context.timeZone == wireCalendar.timeZone.identifier else {
                        issues[provider] = "Other recorded timezone contexts are retained separately"; continue
                    }
                    guard bucket.date <= now else { issues[provider] = "Future recorded day retained separately"; continue }
                    for (name, count) in bucket.models {
                        tokens[bucket.date, default: [:]][provider, default: 0] += count.total
                        models[bucket.date, default: [:]][provider, default: [:]][name, default: 0] += count.total
                    }
                    for (name, count) in bucket.projects { projects[bucket.date, default: [:]][provider, default: [:]][name, default: 0] += Double(count) }
                }
            }
            return issues
        }
        for provider in ["claude", "codex"] { issues[provider] = "Daily dates have unresolved source calendar/timezone; received history is retained" }
        return Self.addingUndatedTotals(tokenBuckets, to: issues)
    }

    private static func addingUndatedTotals(_ buckets: [String: [String: [String: MeterSnapshot.TokenCounts]]],
                                            to sourceIssues: [String: String]) -> [String: String] {
        var issues = sourceIssues
        var totals: [String: Double] = [:]
        for providers in buckets.values {
            for (provider, models) in providers {
                totals[provider, default: 0] += models.values.reduce(0.0) { $0 + $1.total }
            }
        }
        for (provider, total) in totals where total.isFinite && total > 0 {
            guard let reason = issues[provider] else { continue }
            let count = total.formatted(.number.precision(.fractionLength(0)))
            issues[provider] = reason + "; Date unknown: " + count + " retained tokens"
        }
        return issues
    }


}

struct MeterOverview {
    let providers: [MeterSnapshot.ProviderReading]
    let providerHosts: [String: String]
    let accounts: [AccountReading]
    let burn: [BurnPoint]
    let burnCoverage: [BurnCoverageIssue]
    let burnSources: [BurnSourceCoverage]
    let models: [ActivityBreakdown]
    let projects: [ActivityBreakdown]
    let deviceCount: Int
    struct RetainedRow: Identifiable {
        let id: String
        let title: String
        let detail: String
    }

    static func prepareRetainedDays(_ peers: [SavedPeer]) -> [RetainedRow] {
        let unique = Dictionary(grouping: peers, by: { $0.snapshot.device.id }).compactMap { group in
            group.value.max { ($0.snapshot.generatedAt, $0.fetchedAt) < ($1.snapshot.generatedAt, $1.fetchedAt) }
        }
        return unique.flatMap { peer -> [RetainedRow] in
            let snapshot = peer.snapshot
            var rows: [RetainedRow] = []
            for (provider, history) in (snapshot.activity?.deviceDayHistory ?? [:]).merging(snapshot.activity?.accountDayHistory ?? [:], uniquingKeysWith: { existing, _ in existing }) {
                let rawTotal = Set(history.days.keys).union(history.dailyTotalsOnly.keys).reduce(0.0) { total, label in
                    total + max((history.days[label] ?? [:]).values.reduce(0.0) { $0 + $1.total }, Double(history.dailyTotalsOnly[label] ?? 0))
                }
                rows.append(RetainedRow(id: "\(snapshot.device.id)/\(provider)/all-observed", title: "All retained labels · \(snapshot.device.name) · \(provider) · \(rawTotal.formatted()) tokens",
                    detail: "Observed total for this source, including unresolved dates. Other sources and account reports may overlap; this is not reconciled unique usage."))
                func append(_ days: [String: [String: MeterSnapshot.RetainedCounts]], basis: String) {
                    for (label, models) in days {
                        let detail = models.sorted { $0.key < $1.key }.map { name, c in
                            "\(name): input \(c.input), output \(c.output), cache read \(c.cacheRead), cache write \(c.cacheWrite), requests \(c.requests), cents \(c.cents)"
                        }.joined(separator: "\n")
                        rows.append(RetainedRow(id: "\(snapshot.device.id)/\(provider)/\(basis)/\(label)",
                            title: "\(label) · \(snapshot.device.name) · \(provider) · \(models.values.reduce(0.0) { $0 + $1.total }.formatted()) tokens",
                            detail: basis + "\n" + detail))
                    }
                }
                append(history.unresolvedDays ?? [:], basis: "Unresolved calendar/timezone")
                append(history.overlappingLegacyDays ?? [:], basis: "Separate retained source; overlap unknown; excluded from totals")
                append(history.priorPublisherDays ?? [:], basis: "Earlier publisher retained by receiver; overlap unknown; excluded from totals")
                for (basis, projects, totals) in [
                    ("Separate retained source; overlap unknown", history.overlappingLegacyProjects ?? [:], history.overlappingLegacyTotals ?? [:]),
                    ("Earlier publisher retained by receiver; overlap unknown", history.priorPublisherProjects ?? [:], history.priorPublisherTotals ?? [:])
                ] {
                    for label in Set(projects.keys).union(totals.keys) {
                        rows.append(RetainedRow(id: "\(snapshot.device.id)/\(provider)/\(basis)/detail/\(label)", title: "\(label) · \(provider) · retained detail",
                            detail: basis + "; excluded from totals\n" + (totals[label].map { "Total-only: \($0)\n" } ?? "") + (projects[label] ?? [:]).sorted { $0.key < $1.key }.map { "\($0.key): \($0.value) tokens" }.joined(separator: "\n")))
                    }
                }
                for (label, names) in history.unresolvedProjects ?? [:] {
                    rows.append(RetainedRow(id: "\(snapshot.device.id)/\(provider)/projects/\(label)", title: "\(label) · \(provider) · retained project detail",
                        detail: "Unresolved calendar/timezone\n" + names.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value) tokens" }.joined(separator: "\n")))
                }
                for (label, total) in history.unresolvedTotals ?? [:] {
                    rows.append(RetainedRow(id: "\(snapshot.device.id)/\(provider)/totals/\(label)", title: "\(label) · \(provider) · \(total) retained tokens",
                        detail: "Total-only evidence; unresolved calendar/timezone"))
                }
                for (id, bucket) in history.overlappingDayBuckets ?? [:] {
                    append([bucket.label: bucket.models], basis: "Overlapping recorded context · \(bucket.context.timeZone) · \(id) · excluded from totals")
                    if !bucket.projects.isEmpty {
                        rows.append(RetainedRow(id: "\(snapshot.device.id)/\(provider)/overlap-projects/\(id)", title: "\(bucket.label) · \(provider) · overlapping project detail",
                            detail: "Gregorian · \(bucket.context.timeZone) · excluded from totals\n" + bucket.projects.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value) tokens" }.joined(separator: "\n")))
                    }
                }
                for (id, bucket) in history.dayBuckets {
                    if !bucket.projects.isEmpty {
                        rows.append(RetainedRow(id: "\(snapshot.device.id)/\(provider)/projects/\(id)", title: "\(bucket.label) · \(provider) · recorded projects",
                            detail: "Gregorian · \(bucket.context.timeZone)\n" + bucket.projects.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value) tokens" }.joined(separator: "\n")))
                    }
                    append([bucket.label: bucket.models], basis: "Gregorian · \(bucket.context.timeZone) · \(bucket.context.reconstruction ? "reconstructed" : "recorded") · \(bucket.date.formatted(.iso8601)) to \(Date(timeIntervalSince1970: bucket.end).formatted(.iso8601)) · \(id)")
                }
            }
            for (label, providers) in snapshot.activity?.device ?? [:] {
                for (provider, models) in providers {
                    rows.append(RetainedRow(id: "\(snapshot.device.id)/legacy/\(provider)/\(label)",
                        title: "\(label) · \(snapshot.device.name) · \(provider) · \(models.values.reduce(0.0) { $0 + $1.total }.formatted()) tokens",
                        detail: "Legacy source; calendar/timezone unresolved. May overlap newer recorded history.\n" + models.sorted { $0.key < $1.key }.map { name, count in
                            "\(name): input \(count.input ?? 0), output \(count.output ?? 0), cache read \(count.cacheRead ?? 0), cache write \(count.cacheWrite ?? 0), requests \(count.requests.map(String.init) ?? "unknown"), cents \(count.cents.map { String($0) } ?? "unknown")"
                        }.joined(separator: "\n")))
                }
            }
            for (identity, account) in snapshot.reportedAccountHistories {
                let basis = "Provider-reported dates; boundaries unspecified. Account and local observations may overlap; excluded from dated device totals."
                for (label, total) in account.history.daily {
                    rows.append(RetainedRow(id: "\(snapshot.device.id)/reported-account/\(identity)/\(label)",
                        title: "\(label) · Codex · \(account.account) · \(total.formatted()) reported tokens",
                        detail: basis + "\nSource: " + account.source + "\nAccount type: " + (account.accountType ?? "unspecified") + "\nWorkspace: " + (account.workspace ?? "unspecified")))
                }
                if let lifetime = account.history.lifetimeTokens {
                    rows.append(RetainedRow(id: "\(snapshot.device.id)/reported-account/\(identity)/lifetime", title: "Codex · \(account.account) · \(lifetime.formatted()) lifetime reported tokens",
                        detail: basis + "\nSource: " + account.source + "\nAccount type: " + (account.accountType ?? "unspecified") + "\nWorkspace: " + (account.workspace ?? "unspecified")))
                }
            }
            for (label, providers) in snapshot.activity?.deviceProjects ?? [:] {
                for (provider, names) in providers {
                    rows.append(RetainedRow(id: "\(snapshot.device.id)/legacy-projects/\(provider)/\(label)",
                        title: "\(label) · \(snapshot.device.name) · \(provider) · retained project detail",
                        detail: "Legacy project labels; calendar/timezone and overlap unresolved.\n" + names.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value.formatted()) tokens" }.joined(separator: "\n")))
                }
            }
            return rows
        }.sorted { $0.title > $1.title }

    }

    init(peers: [SavedPeer], now: Date = Date(), calendar: Calendar = .current) {
        let unique = Dictionary(grouping: peers, by: { $0.snapshot.device.id }).compactMap { group in
            group.value.max {
                (MeterDate.parse($0.snapshot.generatedAt) ?? .distantPast, $0.fetchedAt, $0.host)
                    < (MeterDate.parse($1.snapshot.generatedAt) ?? .distantPast, $1.fetchedAt, $1.host)
            }
        }
        .sorted { $0.host < $1.host }
        deviceCount = unique.count

        var latestProviders: [String: (Date, String, MeterSnapshot.ProviderReading)] = [:]
        var latestAccounts: [String: AccountReading] = [:]
        var daily = DailyActivityAggregator(calendar: calendar)
        var sourceCoverage: [BurnSourceCoverage] = []
        for peer in unique {
            let snapshot = peer.snapshot
            let dailyIssues = daily.append(snapshot, now: now)
            for provider in ["claude", "codex"] {
                let coverage = snapshot.activity?.dayHistoryVersion == 1 ? snapshot.activity?.deviceDayCoverage?[provider] : snapshot.activity?.deviceCoverage?[provider]
                sourceCoverage.append(BurnSourceCoverage(device: snapshot.device.name, provider: provider,
                                                         coverage: coverage, historical: peer.isHistorical(now: now),
                                                         dailyIssue: dailyIssues[provider]))
            }
            for reading in snapshot.providers {
                let date = MeterDate.parse(reading.updatedAt) ?? .distantPast
                let rank = (reading.sourceDevice == nil ? 1 : 0, date)
                if latestProviders[reading.provider].map({ rank > ($0.2.sourceDevice == nil ? 1 : 0, $0.0) }) ?? true {
                    latestProviders[reading.provider] = (date, peer.host, reading)
                }
                if let email = reading.account, !email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let updatedAt = MeterDate.parse(reading.updatedAt) {
                    Self.insert(AccountReading(provider: reading.provider, email: email, plan: reading.plan,
                                          accountType: reading.accountType, workspace: reading.workspace,
                                          updatedAt: updatedAt, windows: reading.windows, host: peer.host,
                                          workCapacity: reading.sourceDevice == nil ? reading.workCapacity : nil,
                                          sourceHealthy: reading.sourceHealthy, originDevice: reading.sourceDevice,
                                          accountUuid: reading.accountUuid, organizationUuid: reading.organizationUuid), into: &latestAccounts)
                }
            }
            for (provider, saved) in [("codex", snapshot.codexAccounts ?? []), ("claude", snapshot.claudeAccounts ?? [])] {
                for account in saved {
                    guard let updatedAt = MeterDate.parse(account.updatedAt) else { continue }
                    Self.insert(AccountReading(provider: provider, email: account.email, plan: account.plan,
                                          accountType: account.accountType, workspace: account.workspace,
                                          updatedAt: updatedAt, windows: account.windows, host: peer.host,
                                          workCapacity: account.workCapacity,
                                          sourceHealthy: Self.savedAccountHealthy(account, provider: provider, snapshot: snapshot), originDevice: account.device,
                                          accountUuid: account.accountUuid, organizationUuid: account.organizationUuid), into: &latestAccounts)
                }
            }
        }
        for provider in Set(latestAccounts.values.map(\.provider)) where latestProviders[provider] == nil {
            latestProviders[provider] = (.distantPast, "", MeterSnapshot.ProviderReading(
                provider: provider, status: "cached", updatedAt: nil, plan: nil, account: nil,
                accountType: nil, workspace: nil, windows: [], runway: nil, workCapacity: nil))
        }
        providers = latestProviders.values.map(\.2).sorted {
            Self.providerOrder($0.provider) < Self.providerOrder($1.provider)
        }
        providerHosts = latestProviders.mapValues(\.1)
        burnSources = sourceCoverage
        burnCoverage = sourceCoverage.compactMap { $0.issue() }.sorted { ($0.device, $0.provider) < ($1.device, $1.provider) }
        accounts = AccountReading.withOwnerLabels(latestAccounts.values.sorted {
            ($0.provider, $0.email, $0.accountType ?? "", $0.workspace ?? "", $0.id) <
                ($1.provider, $1.email, $1.accountType ?? "", $1.workspace ?? "", $1.id)
        })
        burn = daily.tokens.flatMap { day, providers in
            providers.map { BurnPoint(day: day, provider: $0.key, tokens: $0.value) }
        }.sorted { $0.day < $1.day }
        models = Self.breakdowns(daily.models)
        projects = Self.breakdowns(daily.projects)
    }

    private static func savedAccountHealthy(_ account: MeterSnapshot.SavedAccount, provider: String,
                                            snapshot: MeterSnapshot) -> Bool {
        guard account.device == nil,
              AccountReading.hasVerifiedOwner(provider: provider, account: account.accountUuid,
                                              organization: account.organizationUuid) else { return false }
        // Current producers know the exact observation time before it is rounded on the wire.
        if let unavailable = account.sourceUnavailable { return !unavailable }
        let matching = snapshot.providers.filter { reading in
            reading.provider == provider && reading.account.map {
                AccountReading.identity(provider: provider, email: $0, accountType: reading.accountType,
                                        workspace: reading.workspace, accountUuid: reading.accountUuid,
                                        organizationUuid: reading.organizationUuid)
            } == AccountReading.identity(provider: provider, email: account.email,
                                         accountType: account.accountType, workspace: account.workspace,
                                         accountUuid: account.accountUuid, organizationUuid: account.organizationUuid)
                && MeterDate.parse(reading.updatedAt) == MeterDate.parse(account.updatedAt)
        }
        if !matching.isEmpty { return matching.allSatisfy(\.sourceHealthy) }
        // A successful Claude read says nothing about another organization's health.
        return provider != "claude" && snapshot.providers.contains { $0.provider == provider && $0.sourceHealthy }
    }

    private static func providerOrder(_ provider: String) -> String {
        let order = ["codex": "0", "claude": "1", "cursor": "2", "antigravity": "3"]
        return (order[provider] ?? "4") + provider
    }

    private static func breakdowns(_ days: [Date: [String: [String: Double]]]) -> [ActivityBreakdown] {
        days.flatMap { day, providers in
            providers.flatMap { provider, names in
                names.map { ActivityBreakdown(day: day, provider: provider, name: $0.key, tokens: $0.value) }
            }
        }
    }

    private static func insert(_ reading: AccountReading, into accounts: inout [String: AccountReading]) {
        let key = reading.id
        guard let existing = accounts[key] else { accounts[key] = reading; return }
        // A relay has no authority over the origin's health or measured capacity.
        let incomingRank = (reading.originDevice == nil ? 1 : 0, reading.updatedAt,
                            reading.sourceHealthy ? 0 : 1, reading.workCapacity == nil ? 0 : 1, reading.host ?? "")
        let existingRank = (existing.originDevice == nil ? 1 : 0, existing.updatedAt,
                            existing.sourceHealthy ? 0 : 1, existing.workCapacity == nil ? 0 : 1, existing.host ?? "")
        if incomingRank > existingRank { accounts[key] = reading }
    }
}

extension MeterSnapshot.LimitWindow {
    var displayLabel: String {
        if let label, !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return label }
        switch durationMinutes {
        case 300: return "5 hours"
        case 10080: return "Week"
        case let minutes? where minutes > 0 && minutes % 1440 == 0: return "\(minutes / 1440) days"
        case let minutes? where minutes > 0 && minutes % 60 == 0: return "\(minutes / 60) hours"
        case let minutes? where minutes > 0: return "\(minutes) minutes"
        default: return id
        }
    }


}

enum ReadingFreshness {
    static let lifetime: TimeInterval = 600

    static func isRecent(_ readAt: Date?, now: Date) -> Bool {
        readAt.map { (0...lifetime).contains(now.timeIntervalSince($0)) } ?? false
    }
}

/// Shared by anonymous providers and identified accounts on every phone surface.
struct WindowState {
    let remaining: Double?
    let isCurrent: Bool
    let valueLabel: String
    let resetLabel: String

    init(window: MeterSnapshot.LimitWindow, readAt: Date?, sourceHealthy: Bool,
         hostAvailable: Bool, now: Date) {
        let reset = MeterDate.parse(window.resetsAt)
        let current = sourceHealthy && hostAvailable && ReadingFreshness.isRecent(readAt, now: now)
        isCurrent = current && (reset.map { $0 > now } ?? (window.resetsAt == nil))
        if let reset, reset <= now {
            remaining = nil
            valueLabel = "—"
            resetLabel = "Reset \(reset.formatted(date: .omitted, time: .shortened)) · not re-read"
            return
        }
        let validReset = reset != nil || (window.resetsAt == nil && current)
        if let used = window.usedPercent, used.isFinite, (0...100).contains(used), validReset {
            remaining = 100 - used
            valueLabel = "\(Int((100 - used).rounded()))% \(current ? "left" : "then")"
        } else {
            remaining = nil
            valueLabel = "—"
        }
        resetLabel = reset.map {
            "Resets in \(Self.countdown($0.timeIntervalSince(now))) · \($0.formatted(date: .omitted, time: .shortened))"
        } ?? "Reset time unavailable"
    }

    enum Level { case normal, low, critical }

    /// Shared meter thresholds: 5% or less (including exhausted) is critical, 20% or less is low.
    var level: Level? {
        guard let remaining else { return nil }
        return remaining <= 5 ? .critical : remaining <= 20 ? .low : .normal
    }

    private static func countdown(_ interval: TimeInterval) -> String {
        let minutes = max(1, Int(ceil(interval / 60)))
        if minutes >= 1440 { return "\(minutes / 1440)d \((minutes % 1440) / 60)h" }
        if minutes >= 60 { return "\(minutes / 60)h \(minutes % 60)m" }
        return "\(minutes)m"
    }
}

/// The limits the Overview shows for one account: the desktops' main limit, then any other limit
/// that is used up. Limits past their reset are left out unless nothing else was reported.
enum OverviewLimits {
    static func shown(_ windows: [MeterSnapshot.LimitWindow], provider: String, now: Date) -> [MeterSnapshot.LimitWindow] {
        let live = windows.filter { window in MeterDate.parse(window.resetsAt).map { $0 > now } ?? true }
        // The first reported limit names the provider's own group, even once it has passed its reset.
        let group = windows.first.map(bucket)
        guard let lead = main(live.filter { bucket($0) == group }, provider: provider) else {
            let exhausted = live.filter(isExhausted)
            if !exhausted.isEmpty { return exhausted }
            return (main(live, provider: provider) ?? main(windows, provider: provider)).map { [$0] } ?? []
        }
        return [lead] + live.filter { $0.id != lead.id && isExhausted($0) }
    }

    /// As on Mac and Windows: the longest window with a known reading, not the fullest one.
    private static func main(_ windows: [MeterSnapshot.LimitWindow], provider: String) -> MeterSnapshot.LimitWindow? {
        func best(_ windows: [MeterSnapshot.LimitWindow],
                  _ better: (MeterSnapshot.LimitWindow, MeterSnapshot.LimitWindow) -> Bool) -> MeterSnapshot.LimitWindow? {
            windows.dropFirst().reduce(windows.first) { held, next in held.map { better(next, $0) ? next : $0 } }
        }
        let known = windows.filter { $0.usedPercent != nil }
        // Antigravity reports separate model allowances instead of shared windows.
        if provider == "antigravity" {
            return best(known) { ($0.usedPercent ?? 0) < ($1.usedPercent ?? 0) } ?? windows.first
        }
        return best(known.filter { $0.durationMinutes != nil }) { ($0.durationMinutes ?? 0) > ($1.durationMinutes ?? 0) }
            ?? best(known) { ($0.usedPercent ?? 0) > ($1.usedPercent ?? 0) } ?? windows.first
    }

    private static func isExhausted(_ window: MeterSnapshot.LimitWindow) -> Bool {
        window.usedPercent.map { $0.isFinite && $0 >= 100 } ?? false
    }

    /// Limit IDs are "group/window" on every platform.
    private static func bucket(_ window: MeterSnapshot.LimitWindow) -> String {
        window.id.split(separator: "/", maxSplits: 1).first.map(String.init) ?? window.id
    }
}
