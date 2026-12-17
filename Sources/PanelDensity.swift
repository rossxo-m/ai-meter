import AppKit
import SwiftUI

enum PanelChartSection: String, CaseIterable, Identifiable {
    case activity = "Activity"
    case quotaHistory = "Quota history"
    var id: String { rawValue }
}

/// The panel keeps one viewport: Compact is a sleek single-column popover list, Standard is a
/// balanced 2-column grid with zero dead voids, and Expanded uses up to 4 columns for analytics.
struct MeterPanelLayout {
    let density: Density
    let providerCount: Int
    let availableSize: CGSize
    var showActivity = false
    static let pairedChartWidth: CGFloat = 960
    static let columnGap: CGFloat = 12

    var columnGap: CGFloat { density == .expanded ? Self.columnGap : 8 }

    var columnCount: Int {
        switch density {
        case .compact:
            return 1
        case .standard:
            return min(max(1, providerCount), 2)
        case .expanded:
            let room = max(1, availableSize.width - 56)
            let fitting = max(1, Int((room + columnGap) / (density.columnWidth + columnGap)))
            return min(max(1, providerCount), fitting)
        }
    }
    var contentWidth: CGFloat {
        let margin: CGFloat = density == .expanded ? 56 : 40
        let maxRoom = max(1, availableSize.width - margin)
        let desired = CGFloat(columnCount) * density.columnWidth + CGFloat(max(0, columnCount - 1)) * columnGap
        // On a wide Mac, disabling one provider shouldn't push Activity below all of Limits.
        if density == .expanded, showActivity, providerCount >= 2, maxRoom >= Self.pairedChartWidth {
            return min(max(Self.pairedChartWidth, desired), maxRoom)
        }
        return min(max(300, desired), maxRoom)
    }
    var columnWidth: CGFloat { (contentWidth - CGFloat(max(0, columnCount - 1)) * columnGap) / CGFloat(columnCount) }
    /// Scroll area under the header: every density sizes to its actual compact layout first, and
    /// only scrolls if user-opened disclosures exceed the available display height.
    var maxContentHeight: CGFloat {
        max(240, availableSize.height - 92)
    }
}

/// Compare actual card heights at each candidate width. Keep short status cards together
/// when doing so costs at most two gaps of extra height and saves a column of empty space.
struct ProviderMasonry: Layout {
    var maxColumns: Int
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(width: proposal.width, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let frames = arrange(width: bounds.width, subviews: subviews).frames
        for (subview, frame) in zip(subviews, frames) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }

    private func arrange(width: CGFloat?, subviews: Subviews) -> (frames: [CGRect], size: CGSize) {
        let columnsLimit = max(1, min(maxColumns, subviews.count))
        let available = width.flatMap { $0.isFinite ? $0 : nil }
            ?? CGFloat(columnsLimit) * Density.expanded.columnWidth + CGFloat(columnsLimit - 1) * spacing
        var choices: [(frames: [CGRect], size: CGSize, freeSpace: CGFloat)] = []
        for columns in stride(from: columnsLimit, through: 1, by: -1) {
            let columnWidth = max(1, (available - CGFloat(columns - 1) * spacing) / CGFloat(columns))
            let heights = subviews.map { $0.sizeThatFits(ProposedViewSize(width: columnWidth, height: nil)).height }
            let frames = Self.pack(heights: heights, columns: columns, columnWidth: columnWidth, spacing: spacing)
            let height = frames.map(\.maxY).max() ?? 0
            let occupied = heights.reduce(0, +) + CGFloat(max(0, heights.count - columns)) * spacing
            let freeSpace = height - occupied / CGFloat(columns)
            choices.append((frames, CGSize(width: available, height: height), freeSpace))
        }
        let best = Self.preferredIndex(choices.map { ($0.size.height, $0.freeSpace) }, spacing: spacing)
        return (choices[best].frames, choices[best].size)
    }

    static func preferredIndex(_ options: [(height: CGFloat, freeSpace: CGFloat)], spacing: CGFloat) -> Int {
        // The chart position takes priority. Break near-ties using the average unused
        // height per column. A shallow status card should not strand a whole right column.
        let minHeight = options.map { $0.height }.min() ?? 0
        let close = options.indices.filter { options[$0].height <= minHeight + 2 * spacing }
        return close.min { a, b in
            options[a].height + options[a].freeSpace < options[b].height + options[b].freeSpace
        } ?? 0
    }

    /// Shortest-column packing in order; ties go to the leftmost column.
    static func pack(heights: [CGFloat], columns: Int, columnWidth: CGFloat, spacing: CGFloat) -> [CGRect] {
        var bottoms = Array(repeating: CGFloat(0), count: max(1, columns))
        return heights.map { height in
            let column = bottoms.indices.min { bottoms[$0] < bottoms[$1] } ?? 0
            let frame = CGRect(x: CGFloat(column) * (columnWidth + spacing), y: bottoms[column], width: columnWidth, height: height)
            bottoms[column] += height + spacing
            return frame
        }
    }
}

/// Compact preserves the same selected sources, with a small 30-day overview instead of chart controls.
struct CompactActivitySummary: View {
    @ObservedObject var activity: ActivityStore
    let enabled: Set<Provider>
    let now: Date
    let width: CGFloat
    let showDetails: () -> Void

    private var data: ActivityBarData {
        ActivityBarData(breakdown: activity.daily(enabled: enabled).mapValues { ["Tokens": $0] },
                        now: now, days: 30, knownDays: activity.knownDays(enabled: enabled, now: now, days: 30))
    }

    var coverageProblems: [String] {
        let selected = activity.selectedProviders(enabled: enabled)
        var issues = activity.coverage(enabled: enabled,
            since: Calendar.current.startOfDay(for: daysAgo(29, from: now)), through: now,
            bucketMinutes: 1440, now: now).problems
        for provider in selected {
            if let error = activity.errors[provider] { issues.append("\(provider.name): \(error)") }
        }
        if !activity.isDeviceScoped, selected.contains(.codex), let error = activity.codexHistoryError {
            issues.append(error)
        }
        return Array(Set(issues)).sorted()
    }

    private func dayDescription(_ day: ActivityBarData.Day) -> String {
        let value = day.total > 0 ? "\(tokenAmount(day.total))\(day.known ? "" : " observed") tokens"
            : day.known ? "No activity" : "No report"
        return "\(day.id): \(value)"
    }

    var body: some View {
        let chart = data
        let problems = coverageProblems
        let unread = activity.selectedProviders(enabled: enabled).allSatisfy { !activity.hasRead($0) }
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("Activity · 30d").font(.system(size: 10, weight: .semibold))
                Text(activity.loading.isEmpty ? chart.summary : "Reading…")
                    .font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 4)
                if !chart.complete || !problems.isEmpty {
                    HoverDetails(unread ? "Unavailable" : "Partial", width: 390, symbol: "info.circle") {
                        Text(problems.isEmpty ? "Some days have no verified report. Outlined days are unknown." : problems.joined(separator: "\n"))
                            .fixedSize(horizontal: false, vertical: true)
                    }.font(.system(size: 10)).foregroundStyle(.orange)
                }
                Button("Details", action: showDetails).buttonStyle(.link).font(.system(size: 10))
                    .help("Switch to Standard for source selection, date ranges and model detail.")
            }
            HStack(alignment: .bottom, spacing: 2) {
                ForEach(chart.rows) { day in
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(day.total > 0 ? Color.accentColor : Color.secondary.opacity(day.known ? 0.22 : 0))
                        .overlay(RoundedRectangle(cornerRadius: 1.5).strokeBorder(day.known || day.total > 0 ? Color.clear : Color.secondary.opacity(0.4)))
                        .frame(maxWidth: .infinity)
                        .frame(height: day.total > 0 ? max(3, 22 * CGFloat(day.total) / CGFloat(chart.peak)) : 3)
                        .help(dayDescription(day))
                        .accessibilityLabel(dayDescription(day))
                }
            }.frame(height: 22, alignment: .bottom)
        }.frame(width: width, alignment: .leading)
    }
}
