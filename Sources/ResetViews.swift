import SwiftUI
import Charts

extension QuotaResetTimeline.Marker {
    var inspectionText: String {
        let amount = usedBefore.flatMap { before in usedAfter.map { " · \(Int(before.rounded()))% → \(Int($0.rounded()))% used" } } ?? ""
        return "\(label)\(amount) · \(time.formatted(date: .abbreviated, time: .shortened)) · \(provenance.label)"
    }

    var accessibleEvidence: String {
        let bounds = observationBounds.map { " Between \($0.lowerBound.formatted(date: .abbreviated, time: .shortened)) and \($0.upperBound.formatted(date: .abbreviated, time: .shortened))." } ?? ""
        let stale = readingIsStale && scheduleState == .upcoming ? " Saved schedule." : ""
        return inspectionText + ". " + detail + bounds + stale
    }
}

extension ResetOutlook {
    var summary: String {
        let prefix = early ? "Early estimate · " : ""
        switch state {
        case .unknown: return "Reset outlook unavailable"
        case .stale: return "Last reading · outlook unavailable"
        case .resetUnconfirmed: return "Reset passed · awaiting a reading"
        case .unverified: return "Outlook needs account identity"
        case .learning: return "Learning your usage before reset"
        case .exhausted: return "Used up · reset in \(duration(possibleWait))"
        case .runsOut: return "\(prefix)≈\(duration(possibleWait)) gap before reset"
        case .lastsUntilReset: return "\(prefix)≈\(Int((remainingAtReset ?? 0).rounded()))% left at reset"
        case .partial: return "Forecast through \(supportedThrough?.formatted(date: .omitted, time: .shortened) ?? "—")"
        }
    }

    private func duration(_ seconds: TimeInterval?) -> String {
        guard let seconds else { return "—" }
        let minutes = max(1, Int(ceil(seconds / 60)))
        if minutes < 60 { return "\(minutes)m" }
        if minutes < 1_440 { return "\(minutes / 60)h \(minutes % 60)m" }
        return "\(minutes / 1_440)d \(minutes % 1_440 / 60)h"
    }
}

struct ResetOutlookDetails: View {
    let outlook: ResetOutlook

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(outlook.summary).fontWeight(.medium)
            if let reset = outlook.reset {
                Text("Reported reset: \(reset.formatted(date: .abbreviated, time: .shortened))")
            }
            if let exhausts = outlook.exhausts, outlook.state == .runsOut {
                Text("Projected limit: \(exhausts.formatted(date: .abbreviated, time: .shortened))")
                Text("The gap assumes the same usage pattern and the reported reset. Switching accounts or redeeming a credit can change it.")
            }
            if let rate = outlook.sustainablePointsPerHour {
                Text("Remaining pace: \(String(format: "%.1f", rate)) quota points/h to reset.")
                    .help("Remaining percentage points divided by hours until the reported reset. A budget reference, not a measured burn rate or token allowance.")
            }
            if outlook.state == .learning || outlook.state == .partial {
                Text("More repeated coverage is needed to project all the way to reset.")
            }
            Text("Reset deadlines come from the provider. Forecasts use this account’s covered history; global reset predictions add no capacity.")
                .foregroundStyle(.secondary)
        }.font(.system(size: 11))
    }
}

/// A drop is located at the first lower reading, with the observation interval
/// shaded. It is never promoted to a known reset time or cause.
struct QuotaResetMarks: ChartContent {
    let markers: [QuotaResetTimeline.Marker]
    let range: ClosedRange<Date>
    var compact = false

    var body: some ChartContent {
        ForEach(markers) { marker in
            if marker.kind == .usageDrop {
                if !compact, let bounds = marker.observationBounds {
                    RectangleMark(xStart: .value("Before reading", max(bounds.lowerBound, range.lowerBound)),
                                  xEnd: .value("Lower reading", min(bounds.upperBound, range.upperBound)),
                                  yStart: .value("Lower", 0), yEnd: .value("Upper", 100))
                        .foregroundStyle(Color.teal.opacity(0.07))
                        .accessibilityHidden(true)
                }
                RuleMark(x: .value("Usage dropped", marker.time))
                    .foregroundStyle(Color.teal.opacity(0.65)).lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 2]))
                    .accessibilityLabel(marker.accessibleEvidence)
                if !compact {
                    PointMark(x: .value("Lower reading", marker.time), y: .value("Event", 98))
                        .symbol(.triangle).symbolSize(20).foregroundStyle(Color.teal)
                        .accessibilityHidden(true)
                }
            } else {
                RuleMark(x: .value("Reported reset", marker.time))
                    .foregroundStyle(Color.secondary.opacity(marker.readingIsStale ? 0.35 : 0.7))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [5, 3]))
                    .accessibilityLabel(marker.accessibleEvidence)
            }
        }
    }
}

struct QuotaResetDetails: View {
    let markers: [QuotaResetTimeline.Marker]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Dashed rule: reported deadline. Teal tick: a lower usage reading; the shaded interval is when the change could have occurred.")
                .foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(markers.reversed()) { marker in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(marker.label) · \(marker.time.formatted(date: .abbreviated, time: .shortened))").fontWeight(.medium)
                            Text(marker.provenance.label + (marker.readingIsStale && marker.scheduleState == .upcoming ? " · saved schedule" : ""))
                                .foregroundStyle(.secondary)
                            if let bounds = marker.observationBounds, let before = marker.usedBefore, let after = marker.usedAfter {
                                Text("\(Int(before.rounded()))% → \(Int(after.rounded()))% used · \(bounds.lowerBound.formatted(date: .abbreviated, time: .shortened)) – \(bounds.upperBound.formatted(date: .abbreviated, time: .shortened))")
                            }
                            Text(marker.detail).foregroundStyle(.secondary)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }.frame(maxHeight: 180)
        }.font(.system(size: 10)).fixedSize(horizontal: false, vertical: true)
    }
}

struct GlobalResetPredictorLinks: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Global reset predictors").fontWeight(.medium)
            Link("Reset Tracker ↗", destination: URL(string: "https://codexresettracker.com/")!)
                .help("Community estimates of discretionary global resets, using recent inter-reset gaps.")
            Link("Reset Observatory ↗", destination: URL(string: "https://codex.gussuriworks.com/en")!)
                .help("Community forecasts include global resets and broad banked-credit grants. These are not personal reset deadlines.")
            Text("Community estimates · separate from your scheduled resets and available credits.")
                .foregroundStyle(.secondary)
        }.font(.system(size: 10))
    }
}
