import AppKit
import SwiftUI

/// Official product news is intentionally below the usage charts and only appears in Expanded.
struct OfficialUpdatesSection: View {
    @ObservedObject var updates: OfficialUpdates
    let enabled: Set<Provider>
    let width: CGFloat

    private var sources: [UpdateSource] { UpdateSource.allCases.filter { enabled.contains($0.provider) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Text("What's new").font(.system(size: 12, weight: .semibold))
                Text("Official provider updates").font(.system(size: 9)).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Button { updates.refreshIfDue(enabled: enabled, force: true) } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.plain)
                .help("Check official update feeds now")
                .accessibilityLabel("Refresh official provider updates")
            }
            if sources.isEmpty {
                Text("Enable Claude, Cursor or Antigravity to see official updates.")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            } else {
                HStack(alignment: .top, spacing: 10) {
                    ForEach(sources) { source in
                        feed(source).frame(width: (width - CGFloat(sources.count - 1) * 10) / CGFloat(sources.count),
                                           alignment: .topLeading)
                    }
                }
            }
        }
        .frame(width: width, alignment: .leading)
        .onAppear { updates.refreshIfDue(enabled: enabled) }
    }

    private func feed(_ source: UpdateSource) -> some View {
        let state = updates.state(source)
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Image(nsImage: ProviderGlyph.image(source.provider, size: 12))
                Text(source.title).font(.system(size: 11, weight: .semibold))
                Spacer(minLength: 2)
                Button("All") { NSWorkspace.shared.open(source.historyURL) }
                    .buttonStyle(.link).font(.system(size: 9))
                    .help("Open \(source.attribution)")
                    .accessibilityLabel("Open all \(source.title) updates")
            }
            Text(source.attribution).font(.system(size: 9)).foregroundStyle(.secondary)
            status(state)
            ForEach(Array(state.items.prefix(2))) { item in UpdateItemRow(item: item) }
            if state.items.count > 2 {
                DisclosureGroup("Past updates · \(state.items.count - 2)") {
                    ScrollView(.vertical) {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(Array(state.items.dropFirst(2))) { item in UpdateItemRow(item: item) }
                        }.padding(.top, 5)
                    }
                    .frame(maxHeight: 240)
                }
                .font(.system(size: 10))
                .accessibilityHint("Expand to scroll older official updates")
            }
        }
        .padding(9)
        .background(RoundedRectangle(cornerRadius: 9).fill(Color.primary.opacity(0.035)))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.5))
    }

    @ViewBuilder private func status(_ state: UpdateFeedState) -> some View {
        if state.loading {
            Label("Checking feed…", systemImage: "arrow.clockwise")
                .foregroundStyle(.secondary)
        } else if state.failed {
            Label(state.items.isEmpty ? "Feed unavailable · retry later"
                  : "Feed unavailable · showing saved updates", systemImage: "exclamationmark.circle")
                .foregroundStyle(.orange)
        } else if let checked = state.lastSuccess {
            if state.items.isEmpty {
                Label("No recent updates returned", systemImage: "tray")
                    .foregroundStyle(.secondary)
            } else if Date().timeIntervalSince(checked) > 86_400 {
                Label("Saved · last checked \(ageText(checked, now: Date()))", systemImage: "clock")
                    .foregroundStyle(.orange)
            } else {
                Text("Checked \(ageText(checked, now: Date()))")
                    .foregroundStyle(.secondary)
            }
        } else {
            Text("Not checked yet").foregroundStyle(.secondary)
        }
    }
}

/// The newest official update per provider, right under the overview in Standard and Expanded, so a
/// changelog is never buried under the charts. Cheap: it reads the states the feeds already hold and
/// draws one line per enabled source; details stay in the full section or the official post.
struct WhatsNewStrip: View {
    @ObservedObject var updates: OfficialUpdates
    let enabled: Set<Provider>
    let width: CGFloat
    var now: Date = Date()

    private var sources: [UpdateSource] { UpdateSource.allCases.filter { enabled.contains($0.provider) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text("What's new").font(.system(size: 11, weight: .semibold))
                Text("latest official update per provider").font(.system(size: 9)).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Button { updates.refreshIfDue(enabled: enabled, force: true) } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.plain).font(.system(size: 9)).foregroundStyle(.secondary)
                    .help("Check official update feeds now")
                    .accessibilityLabel("Refresh official provider updates")
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: min(width, 300)), alignment: .leading)], alignment: .leading, spacing: 4) {
                ForEach(sources) { source in
                    let state = updates.state(source)
                    if let item = state.items.first {
                        WhatsNewRow(source: source, item: item, now: now, stale: state.failed || state.lastSuccess.map { now.timeIntervalSince($0) > 86_400 } ?? false)
                    } else {
                        HStack(spacing: 5) {
                            Image(nsImage: ProviderGlyph.image(source.provider, size: 11)).frame(width: 11, height: 11)
                            Text(source.title).font(.system(size: 10, weight: .medium))
                            Text(state.loading ? "checking feed…" : state.failed ? "feed unavailable" : "no updates yet")
                                .font(.system(size: 10)).foregroundStyle(.secondary)
                            Button("Changelog ↗") { NSWorkspace.shared.open(source.historyURL) }
                                .buttonStyle(.link).font(.system(size: 9))
                        }
                    }
                }
            }
        }
        .frame(width: width, alignment: .leading)
        .onAppear { updates.refreshIfDue(enabled: enabled) }
    }
}

private struct WhatsNewRow: View {
    let source: UpdateSource
    let item: ProductUpdate
    let now: Date
    let stale: Bool

    private var recent: Bool { now.timeIntervalSince(item.date) <= 7 * 86_400 }

    var body: some View {
        Button { NSWorkspace.shared.open(item.url) } label: {
            HStack(spacing: 5) {
                Image(nsImage: ProviderGlyph.image(source.provider, size: 11)).frame(width: 11, height: 11)
                Text(source.title).font(.system(size: 10, weight: .medium))
                if recent {
                    Text("NEW").font(.system(size: 7, weight: .bold)).foregroundStyle(Color.accentColor)
                } else if item.isFeature {
                    Text(item.category?.lowercased() == "model" ? "MODEL" : "FEATURE")
                        .font(.system(size: 7, weight: .bold)).foregroundStyle(Color.accentColor)
                }
                Text(item.title).font(.system(size: 10)).lineLimit(1).truncationMode(.tail)
                Text("· \(postDateLabel(item.date, now: now))\(stale ? " · saved" : "")").font(.system(size: 9)).foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
            .help("\(source.title) · \(item.title)\n\(item.summary ?? "Read the official post for details.")\nClick to open \(source.attribution).")
            .accessibilityLabel("\(source.title) update: \(item.title), \(postDateLabel(item.date, now: now)). Opens the official post.")
    }
}

private struct UpdateItemRow: View {
    let item: ProductUpdate
    @State private var expanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 5) {
                if let detail = item.detail ?? item.summary {
                    Text(detail).textSelection(.enabled)
                } else {
                    Text("Read the official post for details.").foregroundStyle(.secondary)
                }
                Button("Read full update ↗") { NSWorkspace.shared.open(item.url) }
                    .buttonStyle(.link)
                    .accessibilityLabel("Read full \(item.source.title) update")
            }
            .font(.system(size: 10))
            .padding(.top, 4)
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    if item.isFeature {
                        Text(item.category?.lowercased() == "model" ? "MODEL" : "FEATURE")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(Color.accentColor)
                    }
                    Text(item.date.formatted(.dateTime.month(.abbreviated).day()))
                        .font(.system(size: 9)).foregroundStyle(.secondary)
                }
                Text(item.title).font(.system(size: 10, weight: .medium)).lineLimit(2)
                if let summary = item.summary {
                    Text(summary).font(.system(size: 9)).foregroundStyle(.secondary)
                        .lineLimit(expanded ? 4 : 2)
                }
            }
        }
        .accessibilityHint("Expand for details and the official link")
    }
}
