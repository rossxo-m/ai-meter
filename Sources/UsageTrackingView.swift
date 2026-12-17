import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct UsageTrackingView: View {
    @ObservedObject var activity: ActivityStore
    @ObservedObject var imports: UsageSourceImports
    var capabilities: ModelCapabilities? = nil
    @State private var expanded = false
    @State private var lane = "local"
    @State private var provider = "all"
    @State private var account = "all"
    @State private var source = "all"
    @State private var page = 0
    @AppStorage("usageSources.hideAccountIdentities") private var hideAccounts = true
    @Environment(\.hideAccountEmails) private var hideEmails
    /// The app-wide Hide account emails setting always wins over this section's own toggle.
    private var hidden: Bool { hideAccounts || hideEmails }
    private let pageSize = 30
    #if METER_TESTS
    mutating func configureForTests(lane: String, preferences: UserDefaults) {
        _expanded = State(initialValue: true); _lane = State(initialValue: lane)
        _hideAccounts = AppStorage(wrappedValue: true, "usageSources.hideAccountIdentities", store: preferences)
    }
    #endif

    private var rows: [UsageSourceRow] {
        let imported = imports.reports.map { report in
            UsageSourceRow(report: report, origin: "import", account_key: "import:" + report.provider + ":" + report.account.key,
                account_label: report.account.label, note: "Imported claim; not verified by a provider session. Independent report; may overlap other sources.")
        }
        return (activity.usageSourceRows() + imported).sorted { a, b in
            if a.report.observed_at != b.report.observed_at { return a.report.observed_at > b.report.observed_at }; return a.id < b.id
        }
    }
    var body: some View {
        DisclosureGroup("Usage sources", isExpanded: $expanded) {
            if expanded { contents }
        }.font(.caption)
    }
    private var contents: some View {
        let all = rows
        let laneRows = all.filter { $0.report.lane == lane && (provider == "all" || $0.report.provider == provider) }
        let accounts = Array(Set(laneRows.map(\.account_key))).sorted()
        let names = Dictionary(laneRows.map { ($0.account_key, $0.account_label) }, uniquingKeysWith: { first, _ in first })
        let sources = Array(Set(laneRows.map { $0.report.source_label })).sorted()
        let filtered = laneRows.filter { (account == "all" || $0.account_key == account) && (source == "all" || $0.report.source_label == source) }
        let pages = max(1, (filtered.count + pageSize - 1) / pageSize)
        let shownPage = min(page, pages - 1)
        return VStack(alignment: .leading, spacing: 8) {
            Picker("Usage view", selection: $lane) {
                Text("Local").tag("local")
                Text("Cloud / remote agents").tag("cloud")
                Text("Account totals").tag("account")
            }.pickerStyle(.menu)
            Text("Separate observations, never added across views or reports. Account totals overlap local and cloud activity; no remainder is inferred.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Picker("Provider", selection: $provider) {
                Text("All providers").tag("all")
                ForEach(UsageSourceImport.providers, id: \.self) { Text($0).tag($0) }
            }
            Picker("Account / device", selection: $account) {
                Text("All independent sources").tag("all")
                ForEach(Array(accounts.enumerated()), id: \.element) { index, key in
                    Text(hidden ? "Source identity \(index + 1)" : names[key] ?? "Unknown").tag(key)
                }
            }
            Picker("Source", selection: $source) {
                Text("All source reports").tag("all")
                ForEach(sources, id: \.self) { Text($0).tag($0) }
            }
            Toggle("Hide account identities", isOn: Binding(get: { hidden }, set: { hideAccounts = $0 }))
                .disabled(hideEmails).help(hideEmails ? "Hide account emails is on in Settings." : "")
            VStack(alignment: .leading) {
                Button(imports.busy ? "Reading metadata…" : "Import metadata JSON…", action: chooseImport).disabled(imports.busy)
                Button("Reload saved reports") { Task { await imports.reload() } }.disabled(imports.busy)
            }
            if let warning = imports.warning { Text(warning).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
            let statuses = activity.usageSourceStatuses().filter { $0.lane == lane && (provider == "all" || $0.provider == provider) }
            DisclosureGroup(statuses.contains { $0.state == "unavailable" } ? "Automatic source coverage · read/save issue" : "Automatic source coverage") {
                ForEach(statuses) { status in
                    Text("\(status.provider): \(status.state) · \(status.reason)").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            if filtered.isEmpty { Text("No recorded reports for these filters. Missing usage is unknown.").foregroundStyle(.secondary) }
            ForEach(Array(filtered.dropFirst(shownPage * pageSize).prefix(pageSize))) { row in
                rowView(row, identityIndex: accounts.firstIndex(of: row.account_key).map { $0 + 1 } ?? 1)
            }
            if pages > 1 {
                HStack {
                    Button("Previous") { page = max(0, shownPage - 1) }.disabled(shownPage == 0)
                    Text("Page \(shownPage + 1) of \(pages) · \(filtered.count) independent records")
                    Button("Next") { page = min(pages - 1, shownPage + 1) }.disabled(shownPage + 1 >= pages)
                }
            }
        }
        .onChange(of: lane) { _ in account = "all"; source = "all"; page = 0 }
        .onChange(of: provider) { _ in account = "all"; source = "all"; page = 0 }
        .onChange(of: account) { _ in page = 0 }
        .onChange(of: source) { _ in page = 0 }
    }
    private func rowView(_ row: UsageSourceRow, identityIndex: Int) -> some View {
        let report = row.report
        return VStack(alignment: .leading, spacing: 3) {
            Text("\(report.provider) · \(report.source_label) · \(row.origin == "import" ? "Imported claim" : row.origin == "device" ? "Device observation" : "Provider report")").fontWeight(.medium)
            Text(report.account.email == nil && report.account.subject == nil
                 ? "Account unassigned · " + report.source_label
                 : hidden ? "Source identity \(identityIndex)" : row.account_label)
            if row.origin == "import" { Text("Report: " + report.report_id) }
            Text(periodLabel(report.period))
            Text(row.observed_at_known ? "Read " + Date(timeIntervalSince1970: report.observed_at).formatted(date: .abbreviated, time: .shortened) : "Read time unknown")
            Text(report.tokens?.total.map { $0.formatted() + " tokens" } ?? "Token total unknown")
            if let token = report.tokens {
                Text("Basis: \(token.basis) · input \(quantity(token.input)) · output \(quantity(token.output)) · cache read \(quantity(token.cache_read)) · cache write \(quantity(token.cache_write))")
            }
            Text("Model: \(report.model ?? "unknown") · \(report.coverage) · \(report.attribution)")
            Text(priceLabel(report)).foregroundStyle(.secondary)
            if let money = report.reported_cost { Text("Reported charge: " + moneyLabel(money)) }
            if let money = report.estimated_cost { Text("Source estimate: " + moneyLabel(money) + " (not a charge)") }
            if let credits = report.credits_micros { Text("Credits: " + usageSourceMicros(credits) + " (not tokens or money)") }
            if let note = row.note { Text(note).foregroundStyle(.secondary) }
            if row.origin == "import", imports.reports.contains(where: { UsageSourceImport.overlaps(report, $0) }) {
                Text("Overlaps or may overlap another imported report. Kept independent.").foregroundStyle(.orange)
            }
        }.padding(7).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.secondary.opacity(0.06)).cornerRadius(5)
            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
    }
    private func priceLabel(_ report: UsageSourceReport) -> String {
        guard let model = report.model, let counts = report.priceCounts,
              let quote = capabilities?.priceQuote(for: model) else { return "Published API equivalent unavailable" }
        let estimate = quote.price.estimate(counts)
        guard estimate.unpricedTokens == 0 else { return "Published API equivalent unavailable: incomplete category pricing" }
        let amount = String(format: "%.6f", estimate.minimum)
            + (estimate.maximum > estimate.minimum ? "–" + String(format: "%.6f", estimate.maximum) : "")
        return "Published API equivalent: USD " + amount + ". " + quote.explanation
    }
    private func quantity(_ value: Int64?) -> String { value.map { $0.formatted() } ?? "unknown" }
    private func moneyLabel(_ money: UsageSourceMoney) -> String { money.currency + " " + usageSourceMicros(money.micros) }
    private func periodLabel(_ period: UsageSourcePeriod) -> String {
        guard let start = period.start, let end = period.end else { return (period.label ?? "Unknown period") + " · absolute bounds unknown" }
        return (period.label.map { $0 + " · " } ?? "") + Date(timeIntervalSince1970: start).formatted(date: .abbreviated, time: .shortened)
            + " – " + Date(timeIntervalSince1970: end).formatted(date: .abbreviated, time: .shortened)
            + " (end exclusive; displayed in " + TimeZone.current.identifier + ")"
    }
    private func chooseImport() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]; panel.allowsMultipleSelection = false; panel.canChooseDirectories = false
        panel.message = "Select an ai-meter.usage-report/1 metadata report. Prompts, messages and credential fields are rejected."
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in await imports.importFile(url) }
        }
    }
}
