import AppKit
import SwiftUI
import Combine

/// Prepared only when account metadata changes, never on the display clock.
/// The native tooltip cannot scroll (clicks pass through), so overflow points to All plans.
@MainActor struct DockAccountsHoverSnapshot {
    static let accountLimit = 3
    static let windowLimit = 2
    struct Account: Identifiable {
        let input: CapacityOverviewModel.Input
        let identity: String
        let category: AccountCategory
        let windows: [UsageEntry]
        let omittedWindows: Int
        var compact = false
        var id: String { input.id }
        var height: CGFloat {
            let lines = 4 + max(1, windows.count * 3) + (omittedWindows > 0 && !compact ? 1 : 0) + (input.provider == .codex ? 2 : 0)
            // Native 10-point text occupies 13 points, with two points between rows.
            return CGFloat(lines * 15 - 2)
        }
        func limitingWindows(to count: Int) -> Account {
            Account(input: input, identity: identity, category: category,
                    windows: Array(windows.prefix(count)), omittedWindows: omittedWindows + max(0, windows.count - count),
                    compact: count < windows.count || compact)
        }
        func label(for entry: UsageEntry) -> String {
            if input.provider == .cursor || entry.bucketId != input.report.entries.first?.bucketId {
                return entry.bucketName == entry.window.label ? entry.bucketName : entry.bucketName + " · " + entry.window.label
            }
            return entry.window.label
        }
    }
    let accounts: [Account]
    let omittedAccounts: Int
    let accountCount: Int
    let details: [String]
    let summaryOnly: Bool
    let estimatedHeight: CGFloat
    let detailPath: String
    var overflowText: String? {
        omittedAccounts > 0 ? "\(omittedAccounts) more accounts · click dock → \(detailPath)" : nil
    }

    init(meter: ProviderMeter, store: MeterStore, classifications: AccountClassificationStore, availableHeight: CGFloat = 760) {
        switch store.density {
        case .compact: detailPath = "Standard → Quota history → All plans"
        case .standard: detailPath = "Quota history → All plans"
        case .expanded: detailPath = "All plans"
        }
        let displayed = meter.displayReport
        let headline = CapacityOverviewModel.Input(provider: meter.provider,
            report: displayed ?? UsageReport(entries: []), observedAt: displayed == nil ? nil : meter.displayUpdatedAt,
            source: meter.showingSavedQuota ? .saved : .current,
            healthy: displayed != nil && !meter.showingSavedQuota && meter.error == nil)
        var inputs = displayed == nil ? [] : [headline]
        let cache = meter.provider == .codex ? store.codexAccounts : meter.provider == .claude ? store.claudeAccounts : nil
        for account in cache?.currentAccounts ?? [] {
            let report = account.usageReport
            inputs.append(.init(provider: meter.provider, report: report, observedAt: account.quotaObservedAt,
                source: account.device.map(CapacityOverviewModel.Source.peer) ?? .saved, healthy: false))
        }
        if meter.provider == .cursor {
            inputs += store.cursorAccounts.accounts.map {
                .init(provider: .cursor, report: $0.report, observedAt: $0.updatedAt, source: .saved, healthy: false)
            }
        }
        if meter.provider == .antigravity {
            inputs += store.antigravityAccounts.accounts.map {
                .init(provider: .antigravity, report: $0.report, observedAt: $0.updatedAt, source: .saved, healthy: false)
            }
        }
        if inputs.isEmpty { inputs = [headline] }
        let unique = CapacityOverviewModel.deduplicated(inputs)
        let claudeLabels = meter.provider == .claude ? ClaudeQuotaOwner.displayLabels(unique.map(\.report)) : [:]
        let hide = store.hideAccountEmails
        let identityLabels = ProviderAccountIdentity.displayLabels(for: unique.compactMap { $0.report.accountIdentity }, hide: hide)
        func identity(_ report: UsageReport) -> String {
            let value = [AccountPrivacy.redact(report.account, hide: hide) ?? report.accountIdentity.flatMap { identityLabels[$0.key] },
                         AccountPrivacy.workspace(report.workspace, hide: hide), report.accountType]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: " · ")
            return value.isEmpty ? "Account unverified" : value
        }
        // Encoded keys contain length prefixes. Resolve readable sort labels once
        // so storage-key order cannot hide an alphabetically first account.
        let selected = unique.map { input in
            let base = identity(input.report)
            let label = input.report.claudeOwnerKey.flatMap { claudeLabels[$0] }.map { $0 + " · " + base } ?? base
            return (input: input, identity: label, sort: base.lowercased(), id: input.id)
        }.sorted {
            ($0.id == headline.id ? 0 : 1, $0.sort, $0.id) < ($1.id == headline.id ? 0 : 1, $1.sort, $1.id)
        }
        let selectedEntryID = meter.entry?.id
        accountCount = selected.filter { $0.input.identified }.count
        let prepared = selected.prefix(Self.accountLimit).map { selected in
            let input = selected.input
            let report = input.report
            let main = report.entries.first?.bucketId
            var windows = report.entries.filter { $0.bucketId == main } + report.entries.filter { $0.bucketId != main }
            // Reorder only the chosen observation's own entry. A newer retained reading
            // can win deduplication; copying the older meter window would falsify its read time.
            if input.id == headline.id, let highlighted = report.entries.first(where: { $0.id == selectedEntryID }) {
                windows.removeAll { $0.id == highlighted.id }
                windows.insert(highlighted, at: 0)
            }
            return Account(input: input, identity: selected.identity,
                category: classifications.category(provider: meter.provider, report: report),
                windows: Array(windows.prefix(Self.windowLimit)),
                omittedWindows: max(0, report.entries.count - min(windows.count, Self.windowLimit)))
        }
        var facts = meter.error.map { [$0] } ?? []
        let reportDetails = meter.report?.details ?? []
        // Credits and banked resets are rendered inside their account, never duplicated as benefits.
        facts += reportDetails.filter { !["codex credits", "usage-limit resets"].contains($0.label.lowercased()) }
            .map { "\($0.label): \($0.value)" }
        let labels = Set(reportDetails.map { $0.label.lowercased() })
        facts += (meter.report?.promotions ?? []).filter {
            !labels.contains($0.title.lowercased()) && !["codex credits", "usage-limit resets"].contains($0.title.lowercased())
        }.map { "\($0.title): \($0.value)" }
        let preparedDetails = Array(facts.prefix(3)) + (facts.count > 3 ? ["More current details in the panel"] : [])
        let budget = availableHeight.isFinite ? max(1, availableHeight) : 760
        let chrome = CGFloat(81 + preparedDetails.count * 19 + (meter.provider == .antigravity ? 14 : 0))
        // Prefer more identities before extra windows. Fixed single-line rows make this
        // bounded calculation independent of layout measurement and countdown text.
        var fitting: [Account] = [], height: CGFloat = 60
        for count in stride(from: prepared.count, through: 1, by: -1) where fitting.isEmpty {
            for windows in stride(from: Self.windowLimit, through: 1, by: -1) where fitting.isEmpty {
                let candidates = prepared.prefix(count).map { $0.limitingWindows(to: windows) }
                let candidateHeight = chrome + candidates.reduce(CGFloat.zero) { $0 + $1.height + 15 }
                if candidateHeight <= budget { fitting = candidates; height = candidateHeight }
            }
        }
        accounts = fitting
        omittedAccounts = selected.count - fitting.count
        summaryOnly = fitting.isEmpty
        details = summaryOnly ? [] : preparedDetails
        estimatedHeight = height
    }
}

/// Only mounted while a tooltip is visible; one coalesced capture for source notifications.
@MainActor final class DockAccountsHoverController: ObservableObject {
    @Published private(set) var snapshot: DockAccountsHoverSnapshot
    private let meter: ProviderMeter
    private let store: MeterStore
    private let preferences: UserDefaults
    private let availableHeight: CGFloat
    private var categories: [String: String]
    private var subscriptions: Set<AnyCancellable> = []
    private var captureScheduled = false
    #if METER_TESTS
    private(set) var captureCount = 1
    #endif

    init(meter: ProviderMeter, store: MeterStore, preferences: UserDefaults, availableHeight: CGFloat = 760) {
        self.meter = meter; self.store = store; self.preferences = preferences
        self.availableHeight = availableHeight
        categories = preferences.dictionary(forKey: AccountClassificationStore.preferenceKey) as? [String: String] ?? [:]
        snapshot = DockAccountsHoverSnapshot(meter: meter, store: store,
            classifications: AccountClassificationStore(preferences: preferences), availableHeight: availableHeight)
        var changes = [AccountPlanningController.sourceChanges([meter]), meter.$selectedID.map { _ in () }.eraseToAnyPublisher(),
                       store.$density.removeDuplicates().map { _ in () }.eraseToAnyPublisher()]
        switch meter.provider {
        case .codex: changes.append(store.codexAccounts.objectWillChange.eraseToAnyPublisher())
        case .claude: changes.append(store.claudeAccounts.objectWillChange.eraseToAnyPublisher())
        case .cursor: changes.append(store.cursorAccounts.objectWillChange.eraseToAnyPublisher())
        case .antigravity: changes.append(store.antigravityAccounts.objectWillChange.eraseToAnyPublisher())
        }
        Publishers.MergeMany(changes).sink { [weak self] _ in self?.scheduleCapture() }.store(in: &subscriptions)
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in
                guard let self else { return }
                let values = self.preferences.dictionary(forKey: AccountClassificationStore.preferenceKey) as? [String: String] ?? [:]
                guard values != self.categories else { return }
                self.categories = values
                self.scheduleCapture()
            }.store(in: &subscriptions)
    }

    private func scheduleCapture() {
        guard !captureScheduled else { return }
        captureScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.captureScheduled = false
            self.snapshot = DockAccountsHoverSnapshot(meter: self.meter, store: self.store,
                classifications: AccountClassificationStore(preferences: self.preferences), availableHeight: self.availableHeight)
            #if METER_TESTS
            self.captureCount += 1
            #endif
        }
    }
}

struct DockAccountsHoverContent: View {
    let meter: ProviderMeter
    @StateObject private var controller: DockAccountsHoverController

    init(meter: ProviderMeter, store: MeterStore, preferences: UserDefaults = .standard, availableHeight: CGFloat = 760) {
        self.meter = meter
        _controller = StateObject(wrappedValue: DockAccountsHoverController(meter: meter, store: store,
            preferences: preferences, availableHeight: availableHeight))
    }

    var body: some View {
        let snapshot = controller.snapshot
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Image(nsImage: ProviderGlyph.image(meter.provider, size: 15)).frame(width: 15, height: 15)
                Text(meter.provider.name).font(.system(size: 12, weight: .semibold))
                Spacer()
                Text("\(snapshot.accountCount) account\(snapshot.accountCount == 1 ? "" : "s")")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }.frame(height: 16)
            ForEach(snapshot.accounts) { account in
                Divider().frame(height: 1)
                DockHoverAccountReading(account: account, meter: meter)
            }
            if let overflow = snapshot.overflowText {
                Text(overflow).font(.system(size: 9)).lineLimit(1).frame(height: 12)
            }
            ForEach(Array(snapshot.details.enumerated()), id: \.offset) { _, text in
                Text(text).font(.system(size: 10)).lineLimit(1).frame(height: 12)
            }
            if !snapshot.summaryOnly {
                DockHoverCurrentFacts(meter: meter)
                if snapshot.overflowText == nil {
                    Text("Click dock → \(snapshot.detailPath)")
                        .font(.system(size: 9)).foregroundStyle(.secondary).lineLimit(1).frame(height: 12)
                }
            }
        }.padding(12).frame(width: 380, alignment: .leading)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.12), lineWidth: 0.5))
            .accessibilityElement(children: .combine)
    }
}

/// Fixed line counts prevent countdown wrap/reflow. No account capture or sorting on ticks.
struct DockHoverAccountReading: View {
    let account: DockAccountsHoverSnapshot.Account
    let meter: ProviderMeter
    @State private var now: Date

    init(account: DockAccountsHoverSnapshot.Account, meter: ProviderMeter) {
        self.account = account; self.meter = meter
        _now = State(initialValue: meter.now)
    }

    var body: some View {
        DockHoverAccountRows(account: account, now: now).frame(height: account.height, alignment: .topLeading)
            .onReceive(meter.$now.removeDuplicates()) { now = $0 }
    }
}

/// Pure rows also expose intrinsic content sizing without the clock's fixed footprint.
struct DockHoverAccountRows: View {
    let account: DockAccountsHoverSnapshot.Account
    let now: Date

    var body: some View {
        let fresh = account.input.sourceHealthy && account.input.observedAt.map { (0...600).contains(now.timeIntervalSince($0)) } == true
        VStack(alignment: .leading, spacing: 2) {
            Text(account.identity).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
            Text("\(account.category.label) · \(account.input.report.plan ?? "Plan unknown") · \(account.input.source.label)" +
                (account.compact && account.omittedWindows > 0 ? " · \(account.omittedWindows) other limits" : ""))
                .lineLimit(1).foregroundStyle(.secondary)
            Text(account.input.observedAt == nil ? "No saved quota reading" : fresh ? "Current reading" : "Saved reading · current usage unknown")
                .lineLimit(1).foregroundStyle(fresh ? Color.secondary : Color.orange)
            Text(account.input.observedAt.flatMap { RetainedResetPresentation.calendarLabel($0.timeIntervalSince1970) }
                .map { "Read " + $0 } ?? "Quota read time unavailable").lineLimit(1).foregroundStyle(.secondary)
            if account.windows.isEmpty { Text("Usage unavailable · reset time unavailable").lineLimit(1).foregroundStyle(.secondary) }
            ForEach(account.windows) { entry in
                let reading = RetainedResetPresentation(window: entry.window, observedAt: account.input.observedAt,
                    sourceHealthy: account.input.sourceHealthy, now: now, announcedResetAt: account.input.report.announcedResetAt, quotaUnconfirmed: account.input.report.quotaUnconfirmed)
                Text("\(account.label(for: entry)) · \(reading.amount)").monospacedDigit()
                    .lineLimit(1).foregroundStyle(reading.currentUsageKnown ? Color.primary : Color.orange)
                Text(reading.status).monospacedDigit().lineLimit(1)
                    .foregroundStyle(reading.state == .unconfirmed ? Color.orange : Color.secondary)
                Text(reading.reportedDate.map { "Reported reset: " + $0 } ?? "Reported reset date unavailable")
                    .monospacedDigit().lineLimit(1).foregroundStyle(.secondary)
            }
            if account.omittedWindows > 0 && !account.compact {
                Text("\(account.omittedWindows) more limits in All plans").lineLimit(1).foregroundStyle(.secondary)
            }
            if account.input.provider == .codex {
                Text("Usage-limit resets: " + (account.input.report.availableResetCount.map {
                    fresh ? "\($0) available" : "\($0) at last read · availability unknown"
                } ?? "Unavailable")).lineLimit(1)
                Text("Codex credits: " + CodexCredits.text(account.input.report.codexCredits, stale: !fresh)).lineLimit(1)
            }
        }.font(.system(size: 10)).frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
    }
}

/// These cheap facts depend on the live clock; immutable captured account metadata does not.
private struct DockHoverCurrentFacts: View {
    @ObservedObject var meter: ProviderMeter
    var body: some View {
        let state = StripState(meter)
        let paceSuffix = meter.provider == .antigravity ? "" : (state.fiveHourPace.map { " · 5h \($0.text.lowercased())" } ?? "")
        VStack(alignment: .leading, spacing: 2) {
            let runway = !meter.headlineUncertain && !meter.showsAggregate
                ? meter.headlineEntry.flatMap { Runway(window: $0.window, now: meter.now) } : nil
            if let blocked = state.blockedText {
                Text(blocked).foregroundStyle(Color(nsColor: MeterHealth.criticalText)).lineLimit(1)
            } else if meter.showsAggregate {
                Text(meter.aggregate.remainingPercent.map { "Combined estimate · \(percentage($0)) left" }
                     ?? "Combined estimate unavailable · \(meter.report?.entries.count ?? 0) model quotas available").lineLimit(1)
            } else if meter.showingSavedQuota, let text = state.lastKnownText {
                Text(text + paceSuffix).lineLimit(1)
            } else if let assumed = meter.headlineAssumedReset {
                Text(assumed.summary + paceSuffix).lineLimit(1)
            } else {
                Text((meter.refreshing && meter.report == nil ? "Reading usage…" : runway?.shortSummary ?? "Average pace unavailable") + paceSuffix)
                    .lineLimit(1)
            }
            if meter.provider == .antigravity { Text(meter.modelAllowanceContext).lineLimit(1) }
        }.font(.system(size: 10)).foregroundStyle(.secondary)
            .frame(height: meter.provider == .antigravity ? 28 : 14, alignment: .topLeading)
    }
}
