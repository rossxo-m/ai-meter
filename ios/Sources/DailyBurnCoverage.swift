import Foundation

/// A completed scan proves only its exported resolution-specific interval.
struct BurnSourceCoverage {
    let device: String
    let provider: String
    let coverage: MeterSnapshot.DeviceCoverage?
    let historical: Bool
    private let daily: [ClosedRange<Date>]
    private let dailyIssue: String?

    init(device: String, provider: String, coverage: MeterSnapshot.DeviceCoverage?, historical: Bool,
         dailyIssue: String? = nil) {
        self.device = device
        self.provider = provider
        self.coverage = coverage
        self.historical = historical
        self.dailyIssue = dailyIssue
        let verified = dailyIssue == nil ? coverage?.verifiedDaily.compactMap(\.dateRange) ?? [] : []
        daily = MeterSnapshot.CoverageInterval.merged(verified).compactMap(\.dateRange)
    }

    func covers(since start: Date, through end: Date) -> Bool {
        daily.contains { $0.lowerBound <= start && $0.upperBound >= end }
    }

    func issue(since start: Date? = nil, through end: Date? = nil) -> BurnCoverageIssue? {
        var status = coverage?.status ?? "unknown"
        var reason = coverage?.reason
        if let dailyIssue {
            status = "unknown"
            reason = dailyIssue
        } else if historical { status = "historical" }
        else if status == "complete" && daily.isEmpty {
            status = "unknown"
            reason = "Daily scan bounds unavailable"
        } else if status == "complete", let start, let end, !covers(since: start, through: end) {
            status = "partial"
            reason = "Daily scan does not cover this entire range"
        }
        guard status != "complete" else { return nil }
        return BurnCoverageIssue(device: device, provider: provider, status: status, reason: reason)
    }
}

extension MeterOverview {
    func isBurnDayKnown(_ day: Date, provider: String, now: Date, calendar: Calendar = .current) -> Bool {
        let start = calendar.startOfDay(for: day)
        guard start <= now, let next = calendar.date(byAdding: .day, value: 1, to: start) else { return false }
        let sources = burnSources.filter { $0.provider == provider }
        return !sources.isEmpty && sources.allSatisfy { $0.covers(since: start, through: min(next, now)) }
    }

    func dailyBurn(days: Int, now: Date, calendar: Calendar = .current) -> [BurnPoint] {
        let domain = BurnRange.domain(days: days, now: now, calendar: calendar)
        // Both reported and omitted zeros need the same coverage proof. Keep raw buckets
        // in burn; project positives now and add only certified idle days below.
        var points = burn.filter { $0.tokens > 0 && $0.day >= domain.lowerBound && $0.day < domain.upperBound }
        let observed = Set(points.map(\.id))
        let providers = Set(burnSources.map(\.provider))
        var day = domain.lowerBound
        while day < domain.upperBound && day <= now {
            for provider in providers where isBurnDayKnown(day, provider: provider, now: now, calendar: calendar) {
                let zero = BurnPoint(day: day, provider: provider, tokens: 0)
                if !observed.contains(zero.id) { points.append(zero) }
            }
            guard let next = calendar.date(byAdding: .day, value: 1, to: day), next > day else { break }
            day = next
        }
        return points.sorted { ($0.day, $0.provider) < ($1.day, $1.provider) }
    }

    func coverageIssues(days: Int, now: Date, calendar: Calendar = .current) -> [BurnCoverageIssue] {
        let domain = BurnRange.domain(days: days, now: now, calendar: calendar)
        return burnSources.compactMap { $0.issue(since: domain.lowerBound, through: min(domain.upperBound, now)) }
            .sorted { ($0.device, $0.provider) < ($1.device, $1.provider) }
    }
}
