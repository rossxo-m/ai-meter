import Foundation

/// An equal-weight account headroom index, never a pooled quota or token budget.
/// Every cohort retains fixed membership, including accounts without usable readings.
struct CapacityAggregate {
    struct Point: Identifiable {
        let time: Date
        let remaining: Double
        let segment: String
        var id: String { "\(segment)/\(time.timeIntervalSince1970)" }
    }
    struct Cohort: Identifiable {
        let id: String
        let label: String
        let accountCount: Int
        let points: [Point]
    }
    private struct Observation {
        let sample: BurnHistory.Sample
        let segment: Int
        let eligible: Bool
    }
    private struct Stream {
        let accountID: String
        let cutoff: Date?
        let observations: [Observation]
    }
    private struct Group {
        let label: String
        var streams: [Stream]
    }
    private static let tolerance: TimeInterval = BurnHistory.unchangedSampleInterval + 600

    static func make(rows: [CapacityOverviewModel.Row], now: Date, range: ClosedRange<Date>) -> [Cohort] {
        var groups: [String: Group] = [:]
        var seen = Set<String>()
        for row in rows where row.identified && seen.insert(row.id).inserted {
            for limit in row.mainLimits {
                guard let key = cohortKey(row, limit: limit) else { continue }
                let stream = Stream(accountID: row.id, cutoff: row.input.observedAt,
                                    observations: observations(row, limit: limit, now: now))
                if groups[key.id] == nil { groups[key.id] = Group(label: key.label, streams: []) }
                groups[key.id]?.streams.append(stream)
            }
        }
        return groups.keys.sorted().map { key in
            let group = groups[key]!
            return Cohort(id: key, label: group.label, accountCount: Set(group.streams.map(\.accountID)).count,
                          points: points(group.streams, cohortID: key, now: now, range: range))
        }
    }

    private static func cohortKey(_ row: CapacityOverviewModel.Row,
                                  limit: CapacityOverviewModel.Limit) -> (id: String, label: String)? {
        let window = limit.entry.window
        guard let minutes = window.windowDurationMins, minutes > 0 else { return nil }
        let name = window.periodName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if name.isEmpty && [300, 10_080].contains(minutes) {
            return ("standard/\(minutes)", minutes == 300 ? "5-hour accounts" : "Weekly accounts")
        }
        // Equal billing durations alone do not establish comparable quota semantics.
        let parts = [row.input.provider.rawValue, limit.entry.bucketId, String(minutes), name]
        let id = parts.map { "\($0.utf8.count):\($0)" }.joined(separator: "/")
        return (id, "\(row.input.provider.name) · \(limit.entry.bucketName) · \(window.label)")
    }

    private static func observations(_ row: CapacityOverviewModel.Row,
                                     limit: CapacityOverviewModel.Limit, now: Date) -> [Observation] {
        guard let cutoff = row.input.observedAt, cutoff <= now else { return [] }
        var readings = row.input.history[limit.id] ?? []
        readings.removeAll { $0.sample.time == cutoff }
        readings.append(.init(sample: .init(time: cutoff, used: limit.entry.window.usedPercent ?? .nan,
                                           resetsAt: limit.entry.window.resetsAt)))
        readings = unambiguous(readings.filter { $0.sample.time <= cutoff && $0.sample.time <= now })
        var result: [Observation] = [], previous: BurnHistory.Sample?, segment = 0
        for reading in readings {
            let sample = reading.sample
            guard sample.time.timeIntervalSince1970.isFinite else { continue }
            let eligible = reading.provenance == .observed && sample.used.isFinite && (0...100).contains(sample.used)
            if let before = previous, breaksSegment(before, sample) { segment += 1 }
            if !eligible { segment += 1 }
            result.append(Observation(sample: sample, segment: segment, eligible: eligible))
            previous = eligible ? sample : nil
        }
        return result
    }

    private static func unambiguous(_ readings: [CapacityOverviewModel.Reading]) -> [CapacityOverviewModel.Reading] {
        Dictionary(grouping: readings, by: { $0.sample.time }).values.map { duplicates in
            let first = duplicates[0]
            let agrees = duplicates.allSatisfy {
                $0.provenance == first.provenance && $0.sample.used == first.sample.used &&
                    $0.sample.resetsAt == first.sample.resetsAt
            }
            return agrees ? first : .init(sample: first.sample, provenance: .legacy)
        }.sorted { $0.sample.time < $1.sample.time }
    }

    private static func breaksSegment(_ before: BurnHistory.Sample, _ after: BurnHistory.Sample) -> Bool {
        if after.time.timeIntervalSince(before.time) > tolerance || after.used < before.used { return true }
        switch (before.resetsAt, after.resetsAt) {
        case let (old?, new?): return !old.isFinite || !new.isFinite || abs(old - new) > 1
        case (nil, nil): return false
        default: return true
        }
    }

    private static func reading(_ stream: Stream, at time: Date) -> Observation? {
        guard let cutoff = stream.cutoff, time <= cutoff,
              let observation = stream.observations.last(where: { $0.sample.time <= time }), observation.eligible,
              time.timeIntervalSince(observation.sample.time) <= tolerance else { return nil }
        if let reset = observation.sample.resetsAt {
            guard reset.isFinite, time.timeIntervalSince1970 < reset else { return nil }
        } else if time != observation.sample.time { return nil }
        return observation
    }

    private static func points(_ streams: [Stream], cohortID: String, now: Date,
                               range: ClosedRange<Date>) -> [Point] {
        let times = Set(streams.flatMap { $0.observations.map { $0.sample.time } })
            .filter { range.contains($0) && $0 <= now }.sorted()
        var result: [Point] = [], previousSignature: [Int]?, previousTime: Date?, segment = 0
        for time in times {
            let values = streams.compactMap { reading($0, at: time) }
            guard values.count == streams.count else {
                previousSignature = nil; previousTime = nil; segment += 1; continue
            }
            let signature = values.map(\.segment)
            if signature != previousSignature || previousTime.map({ time.timeIntervalSince($0) > tolerance }) == true {
                segment += 1
            }
            var accounts: [String: Double] = [:]
            for (stream, value) in zip(streams, values) {
                let remaining = 100 - value.sample.used
                accounts[stream.accountID] = min(accounts[stream.accountID] ?? 100, remaining)
            }
            result.append(Point(time: time, remaining: accounts.values.reduce(0, +) / Double(accounts.count),
                                segment: "\(cohortID)/\(segment)"))
            previousSignature = signature; previousTime = time
        }
        return result
    }
}
