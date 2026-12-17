import Foundation

/// Display-only evidence. This never changes quota, cadence, forecasts, or reset credits.
enum QuotaResetTimeline {
    enum Provenance: String {
        case verifiedAccount, earlierAccount, providerReading, earlierProvider

        var label: String {
            switch self {
            case .verifiedAccount: return "Account"
            case .earlierAccount: return "Earlier account"
            case .providerReading: return "Provider"
            case .earlierProvider: return "Earlier provider"
            }
        }
    }

    enum Kind: String {
        case reportedReset, usageDrop
        var label: String { self == .reportedReset ? "Reported reset" : "Usage dropped" }
    }

    enum ScheduleState: String { case upcoming, passedUnconfirmed }

    struct Marker: Identifiable, Equatable {
        /// A deadline for a schedule, or the time the lower usage was first observed.
        let time: Date
        let kind: Kind
        let provenance: Provenance
        let detail: String
        let reportedAt: Date
        let scheduleState: ScheduleState?
        /// The real bounding observations, not an estimated time of the change. The
        /// earlier bound may precede the chart range; clip only its visual rendering.
        let observationBounds: ClosedRange<Date>?
        let usedBefore: Double?
        let usedAfter: Double?
        let readingIsStale: Bool

        var id: String {
            "\(provenance.rawValue)/\(kind.rawValue)/\(time.timeIntervalSince1970)"
        }
        var label: String { kind.label }
    }

    /// `history` must come from one retainedHistory account/plan/window lookup.
    /// Never concatenate histories from different identities. No comparisons cross
    /// provenance groups; provider-only history cannot establish account continuity.
    static func markers(history: BurnHistory.DisplayHistory, window: RateLimitWindow,
                        observedAt: Date?, range: ClosedRange<Date>, now: Date,
                        accountIdentified: Bool = true) -> [Marker] {
        guard valid(now), valid(range.lowerBound), valid(range.upperBound) else { return [] }
        let readingTime = observedAt.flatMap { valid($0) && $0 <= now ? $0 : nil }
        let through = min(readingTime ?? now, now)
        var verified = normalized(history.verified, through: through)
        if let readingTime, let used = window.usedPercent, used.isFinite, (0...100).contains(used) {
            // The report is authoritative if a retained poll has the exact same time.
            verified.removeAll { $0.time == readingTime }
            verified.append(.init(time: readingTime, used: used, resetsAt: window.resetsAt))
            verified.sort { $0.time < $1.time }
        }
        let provenance: Provenance = accountIdentified ? .verifiedAccount : .providerReading
        var result = accountIdentified ? drops(verified, provenance: provenance, range: range, now: now) : []
        if accountIdentified {
            let legacy = normalized(history.legacyAccount, through: through)
            result += drops(legacy, provenance: .earlierAccount, range: range, now: now)
        }
        // Legacy account/provider readings do not record their window duration. The
        // current duration cannot establish that their historical deadlines were fixed.
        if (window.windowDurationMins ?? 0) > 0 {
            result += deadlines(verified, currentReset: window.resetsAt, observedAt: readingTime,
                                provenance: provenance, range: range, now: now)
        }
        if let readingTime, let reset = window.resetsAt, reset.isFinite {
            let deadline = Date(timeIntervalSince1970: reset)
            // Only the current report supplies an upcoming schedule. Unknown-duration
            // windows can have one current deadline, never a historical reset sequence.
            if range.contains(deadline), deadline > now {
                result += [schedule(deadline, reportedAt: readingTime, provenance: provenance, now: now)]
            }
        }
        return result.sorted {
            ($0.time, $0.kind.rawValue, $0.provenance.rawValue) <
                ($1.time, $1.kind.rawValue, $1.provenance.rawValue)
        }
    }

    private static func valid(_ date: Date) -> Bool { date.timeIntervalSince1970.isFinite }

    private static func normalized(_ samples: [BurnHistory.Sample], through: Date) -> [BurnHistory.Sample] {
        var unique: [Date: BurnHistory.Sample] = [:]
        for sample in samples {
            guard valid(sample.time), sample.time <= through, sample.used.isFinite,
                  (0...100).contains(sample.used), sample.resetsAt.map(\.isFinite) ?? true else { continue }
            // Match retainedHistory's deterministic last valid value at an exact time.
            unique[sample.time] = sample
        }
        return unique.values.sorted { $0.time < $1.time }
    }

    private static func drops(_ samples: [BurnHistory.Sample], provenance: Provenance,
                              range: ClosedRange<Date>, now: Date) -> [Marker] {
        zip(samples, samples.dropFirst()).compactMap { before, after in
            guard after.used < before.used, range.contains(after.time) else { return nil }
            return Marker(time: after.time, kind: .usageDrop, provenance: provenance,
                          detail: "Usage was lower at the later reading. The change happened between these readings; its exact time and cause are unknown.",
                          reportedAt: after.time, scheduleState: nil,
                          observationBounds: before.time...after.time, usedBefore: before.used,
                          usedAfter: after.used, readingIsStale: now.timeIntervalSince(after.time) > 600)
        }
    }

    private struct Deadline {
        let anchor: Date
        var time: Date
        var reportedAt: Date
    }

    private static func deadlines(_ samples: [BurnHistory.Sample], currentReset: Double?, observedAt: Date?,
                                  provenance: Provenance,
                                  range: ClosedRange<Date>, now: Date) -> [Marker] {
        var readings = Dictionary(uniqueKeysWithValues: samples.compactMap { sample in
            sample.resetsAt.map { (sample.time, Date(timeIntervalSince1970: $0)) }
        })
        // A reported deadline is evidence even when the provider omitted usage.
        if let observedAt, let currentReset, currentReset.isFinite {
            readings[observedAt] = Date(timeIntervalSince1970: currentReset)
        }
        var reported: [Deadline] = []
        for (readAt, deadline) in readings.sorted(by: { $0.key < $1.key }) {
            if let last = reported.last, readAt < last.time,
               abs(last.anchor.timeIntervalSince(deadline)) > 1 {
                // A new report supersedes a pending deadline, including when the
                // provider returns to an older deadline already in the timeline.
                reported.removeLast()
            }
            if let index = reported.firstIndex(where: { abs($0.anchor.timeIntervalSince(deadline)) <= 1 }) {
                // Anchor jitter instead of joining a chain of drifting timestamps.
                reported[index].time = deadline
                reported[index].reportedAt = readAt
            } else {
                reported.append(.init(anchor: deadline, time: deadline, reportedAt: readAt))
            }
        }
        return reported.filter { $0.time <= now && range.contains($0.time) }.map {
            schedule($0.time, reportedAt: $0.reportedAt, provenance: provenance, now: now)
        }
    }

    private static func schedule(_ time: Date, reportedAt: Date, provenance: Provenance, now: Date) -> Marker {
        let state: ScheduleState = time > now ? .upcoming : .passedUnconfirmed
        let detail = state == .upcoming
            ? "Provider-reported reset schedule, not a forecast or a confirmed refill."
            : "A reported reset deadline passed. A refill at this exact time is unconfirmed."
        return Marker(time: time, kind: .reportedReset, provenance: provenance, detail: detail,
                      reportedAt: reportedAt, scheduleState: state, observationBounds: nil,
                      usedBefore: nil, usedAfter: nil, readingIsStale: now.timeIntervalSince(reportedAt) > 600)
    }
}
