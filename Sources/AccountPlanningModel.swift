import Foundation
import CoreGraphics

/// Conditional planning is display-only. It never mutates observations, freshness, capacity, or routing.
struct AccountPlanningModel {
    enum Scope: String, CaseIterable, Identifiable {
        case all, work, personal, uncategorized
        var id: String { rawValue }
        var label: String { rawValue.capitalized }
        func includes(_ category: AccountCategory) -> Bool { self == .all || rawValue == category.rawValue }
    }
    enum Grouping: String, CaseIterable, Identifiable {
        case provider, category, account
        var id: String { rawValue }
        var label: String { rawValue.capitalized }
    }
    enum Scenario: String, CaseIterable, Identifiable {
        case cadence, idle
        var id: String { rawValue }
        var label: String { self == .cadence ? "Last observed cadence" : "If unused since last read" }
    }
    struct Input {
        let source: CapacityOverviewModel.Input
        let category: AccountCategory
        let cadence: [String: [BurnHistory.CadenceHour]]
    }
    struct Curve {
        let points: [CadenceForecast.Point]
        let reset: Date
        let exhausts: Date?
        func remaining(at time: Date) -> Double? {
            guard time < reset, let first = points.first, let last = points.last,
                  first.time <= time, time <= last.time else { return nil }
            if let exhausts, time >= exhausts { return 0 }
            if time == last.time { return max(0, 100 - last.used) }
            // Binary lookup is also used by event composition; no scan of the whole history per point.
            var low = 0, high = points.count - 1
            while low + 1 < high {
                let middle = (low + high) / 2
                if points[middle].time <= time { low = middle } else { high = middle }
            }
            let before = points[low], after = points[high]
            let duration = after.time.timeIntervalSince(before.time)
            guard duration > 0 else { return max(0, 100 - before.used) }
            let fraction = time.timeIntervalSince(before.time) / duration
            return max(0, 100 - before.used - fraction * (after.used - before.used))
        }
    }
    struct Limit {
        let entry: UsageEntry
        let main: Bool
        let historicRate: Double?
        let windowAverageAtRead: Double?
        let idleRate: Double?
        let forecast: CadenceForecast?
        let curve: Curve?
    }
    struct Account: Identifiable {
        let input: Input
        let limits: [Limit]
        let reason: String
        let validClock: Bool
        let identityLabel: String?
        var id: String { input.source.id }
        var label: String {
            let report = input.source.report
            var parts = [input.source.provider.name]
            if input.source.provider == .claude, let identityLabel { parts.append(identityLabel) }
            if let workspace = report.workspace, !workspace.isEmpty { parts.append(workspace) }
            if let account = report.account, !account.isEmpty, !parts.contains(account) { parts.append(account) }
            if let identity = report.accountIdentity, input.source.identified { return identityLabel ?? identity.label }
            if parts.count == 1 { parts.append("Unverified provider") }
            return parts.joined(separator: " · ")
        }
        var main: [Limit] { limits.filter(\.main) }
        var supported: Bool { !main.isEmpty && main.allSatisfy { $0.curve != nil } }
        func bindingRate(idle: Bool) -> Double? {
            let limits = main
            guard !limits.isEmpty, limits.allSatisfy({ limit in
                guard let used = limit.entry.window.usedPercent else { return false }
                return used.isFinite && (0...100).contains(used) && (idle ? limit.idleRate : limit.historicRate) != nil
            }), let used = limits.compactMap({ $0.entry.window.usedPercent }).max() else { return nil }
            // The derivative of minimum headroom is the fastest depletion among tied limits.
            return limits.filter { $0.entry.window.usedPercent == used }
                .compactMap { idle ? $0.idleRate : $0.historicRate }.max()
        }
        func observedRemaining(at time: Date) -> Double? {
            guard validClock, time.timeIntervalSince1970.isFinite, input.source.identified, input.source.sourceHealthy,
                  let read = input.source.observedAt, read.timeIntervalSince1970.isFinite,
                  (0...600).contains(time.timeIntervalSince(read)), !main.isEmpty else { return nil }
            let values = main.compactMap { limit -> Double? in
                guard limit.entry.window.resetsAt.map({ $0.isFinite && time.timeIntervalSince1970 < $0 }) ?? true,
                      let used = limit.entry.window.usedPercent, used.isFinite, (0...100).contains(used) else { return nil }
                return 100 - used
            }
            return values.count == main.count ? values.min() : nil
        }
        func remaining(at time: Date) -> Double? {
            guard !main.isEmpty else { return nil }
            let remaining = main.compactMap { $0.curve?.remaining(at: time) }
            return remaining.count == main.count ? remaining.min() : nil
        }
    }
    /// Evaluate each account once per worker result, then reuse the same nil/conditional
    /// evidence in provider summaries and the aggregate's fixed denominator.
    private struct CurrentSummary {
        let provider: Provider
        let observed: Double?
        let forecast: Double?
        let measuredRate: Double?
        let idleRate: Double?
        var remaining: Double? { observed ?? forecast }
        var conditional: Bool { observed == nil && forecast != nil }

        init(_ account: Account, now: Date) {
            provider = account.input.source.provider
            observed = account.observedRemaining(at: now)
            forecast = account.remaining(at: now)
            measuredRate = account.bindingRate(idle: false)
            idleRate = account.bindingRate(idle: true)
        }
    }

    struct Layer: Identifiable {
        let key: String
        let label: String
        let time: Date
        let lower: Double
        let upper: Double
        let segment: String
        let projected: Bool
        let unknown: Bool
        var id: String { "\(key)/\(segment)/\(time.timeIntervalSince1970)" }
        var seriesID: String { key + "|segment|" + segment }
    }
    /// Immutable unit-coordinate paths prepared on the worker. Each evidence segment is
    /// separate; drawing never joins unknown/reset/correction boundaries.
    struct ChartSeries: Identifiable {
        let id: String
        let key: String
        let points: [Layer]
        let areaPath: CGPath?
        let boundaryPath: CGPath?
        init(id: String, key: String, points: [Layer], range: ClosedRange<Date>) {
            self.id = id; self.key = key; self.points = points
            guard points.contains(where: { $0.upper > $0.lower }) else { areaPath = nil; boundaryPath = nil; return }
            let duration = range.upperBound.timeIntervalSince(range.lowerBound)
            func vertex(_ point: Layer, _ value: Double) -> CGPoint {
                CGPoint(x: point.time.timeIntervalSince(range.lowerBound) / duration, y: 1 - value / 100)
            }
            let area = CGMutablePath(), boundary = CGMutablePath()
            for (index, point) in points.enumerated() {
                let upper = vertex(point, point.upper)
                if index == 0 { area.move(to: upper); boundary.move(to: upper) }
                else { area.addLine(to: upper); boundary.addLine(to: upper) }
            }
            for point in points.reversed() { area.addLine(to: vertex(point, point.lower)) }
            area.closeSubpath()
            areaPath = area.copy(); boundaryPath = boundary.copy()
            #if METER_TESTS
            AccountPlanningComputationProbe.recordPaths()
            #endif
        }
    }
    struct ProviderSummary: Identifiable {
        let id: Provider
        let count: Int
        let supported: Int
        let headroom: Double
        let conditionalCount: Int
        let unknownWeight: Double
        let observedPace: PaceSummary
        let idlePace: PaceSummary
    }
    struct PaceSummary {
        let indexRate: Double?
        let covered: Int
        let total: Int
    }
    struct Legend: Identifiable {
        let id: String
        let label: String
        let count: Int
        let accountCount: Int
        var memberDescription: String {
            let unknown = count - accountCount
            let accounts = "\(accountCount) account\(accountCount == 1 ? "" : "s")"
            let providers = "\(unknown) unverified provider\(unknown == 1 ? "" : "s")"
            return unknown == 0 ? accounts : accountCount == 0 ? providers : accounts + " + " + providers
        }
    }
    enum Evidence: String { case observed = "Observed", conditional = "Conditional", unknown = "Unknown" }
    struct Composition: Identifiable {
        let id: String
        let label: String
        let remaining: Double?
        let category: AccountCategory
        let provider: Provider
        let observedAt: Date?
        let readTimes: [Date]
        let latestRead: Date?
        let supportedThrough: Date?
        let evidence: Evidence
    }
    struct InspectionRow: Identifiable {
        let id: String
        let label: String
        let value: String
        let detail: String
        let reads: String?
        let index: String?
        let support: String?
    }
    struct Inspection: Identifiable {
        var id: Date { time }
        let time: Date
        let composition: [Composition]
        var timeLabel = ""
        var rows: [InspectionRow] = []
        var heading: String {
            let evidence = Set(composition.map { $0.evidence.rawValue })
            if evidence == [Evidence.observed.rawValue] { return "Observed readings" }
            if evidence == [Evidence.conditional.rawValue] { return "Conditional scenario" }
            if evidence.isEmpty || evidence == [Evidence.unknown.rawValue] { return "Unknown composition" }
            return "Mixed evidence"
        }
    }
    struct Event: Identifiable {
        let accountID: String
        let accountLabel: String
        let limitLabel: String
        let limitID: String
        let time: Date
        let modelCap: Bool
        let composition: [Composition]
        // A clock refresh changes the estimate, not the selected account and limit.
        var id: String { "\(accountID)/\(limitID)" }
    }
    let accounts: [Account]
    let layers: [Layer]
    let inspections: [Inspection]
    let series: [ChartSeries]
    let providerSummaries: [ProviderSummary]
    let legend: [Legend]
    let events: [Event]
    let modelEvents: [Event]
    let range: ClosedRange<Date>
    let now: Date
    let scenario: Scenario
    let memberCount: Int
    let supportedCount: Int
    let knownHeadroom: Double
    let conditionalCount: Int
    let unknownWeight: Double
    let pointBudget: Int
    let observedPace: PaceSummary
    let idlePace: PaceSummary
    let chartID: UUID
    let condensed: Bool
    var memberDescription: String {
        let verified = accounts.filter { $0.input.source.identified }.count
        let unknown = memberCount - verified
        let description = "\(verified) account\(verified == 1 ? "" : "s")"
        return unknown == 0 ? description : description + " + \(unknown) unverified provider\(unknown == 1 ? "" : "s")"
    }
    var headroomLabel: String {
        guard memberCount > 0, unknownWeight < 100 else { return "Index unknown" }
        let basis = conditionalCount > 0 ? "conditional index" : "index"
        let partial = unknownWeight > 0 ? " + \(Int(unknownWeight.rounded()))% unknown" : ""
        return "\(Int(knownHeadroom.rounded())) \(basis)\(partial)"
    }

    static func make(_ inputs: [Input], now: Date, scope: Scope = .all, grouping: Grouping = .provider,
                     scenario: Scenario = .cadence, horizon: TimeInterval = 6 * 3_600) -> Self {
        #if METER_TESTS
        AccountPlanningComputationProbe.record()
        #endif
        let clockValid = now.timeIntervalSince1970.isFinite
        let now = clockValid ? now : Date(timeIntervalSince1970: 0)
        let horizon = horizon.isFinite && horizon > 0 ? min(horizon, 35 * 86_400) : 6 * 3_600
        let scoped = inputs.filter { scope.includes($0.category) }.sorted { $0.source.id < $1.source.id }
        let identityLabels = ProviderAccountIdentity.displayLabels(for: inputs.compactMap { $0.source.report.accountIdentity })
        let claudeLabels = ClaudeQuotaOwner.displayLabels(inputs.filter { $0.source.provider == .claude }.map(\.source.report))
        let accounts = scoped.map { input in
            account(input, now: now, scenario: scenario, clockValid: clockValid,
                    identityLabel: input.source.report.accountIdentity.flatMap { identityLabels[$0.key] }
                    ?? input.source.report.claudeOwnerKey.flatMap { claudeLabels[$0] })
        }
        let range = now.addingTimeInterval(-86_400)...now.addingTimeInterval(horizon)
        let events = exhaustionEvents(accounts, now: now, modelCaps: false)
        let modelEvents = exhaustionEvents(accounts, now: now, modelCaps: true)
        let groups = Dictionary(grouping: accounts) { groupKey($0, grouping: grouping) }
        let legend = groups.keys.sorted().map { key in
            Legend(id: key, label: groupLabel(groups[key]!.first!, grouping: grouping), count: groups[key]!.count,
                   accountCount: groups[key]!.filter { $0.input.source.identified }.count)
        }
        let chart = stacked(accounts, legend: legend, now: now, range: range, grouping: grouping, events: events + modelEvents)
        let styles = Dictionary(grouping: chart.layers, by: \.seriesID).map { id, points in
            ChartSeries(id: id, key: points[0].key, points: points, range: range)
        }.sorted { $0.id < $1.id }
        let current = accounts.map { CurrentSummary($0, now: now) }
        let summaries = Provider.allCases.compactMap { provider -> ProviderSummary? in
            let members = current.filter { $0.provider == provider }
            guard !members.isEmpty else { return nil }
            let remaining = members.compactMap(\.remaining)
            return ProviderSummary(id: provider, count: members.count,
                supported: members.filter { $0.forecast != nil }.count,
                headroom: remaining.reduce(0, +) / Double(members.count),
                conditionalCount: members.filter(\.conditional).count,
                unknownWeight: Double(members.count - remaining.count) * 100 / Double(members.count),
                observedPace: pace(members, idle: false), idlePace: pace(members, idle: true))
        }
        let known = current.compactMap(\.remaining)
        let denominator = Double(max(1, accounts.count))
        return Self(accounts: accounts, layers: chart.layers, inspections: preparedInspections(chart.inspections, members: accounts.count),
                    series: styles, providerSummaries: summaries, legend: legend, events: events, modelEvents: modelEvents,
                    range: range, now: now, scenario: scenario, memberCount: accounts.count,
                    supportedCount: current.filter { $0.forecast != nil }.count, knownHeadroom: known.reduce(0, +) / denominator,
                    conditionalCount: current.filter(\.conditional).count,
                    unknownWeight: Double(accounts.count - known.count) * 100 / denominator, pointBudget: 240,
                    observedPace: pace(current, idle: false), idlePace: pace(current, idle: true), chartID: UUID(), condensed: chart.condensed)
    }

    /// Format bounded inspector content once on the worker, including historical provenance.
    /// Repeated read dates share strings; pointer changes only select an immutable row array.
    private static func preparedInspections(_ inspections: [Inspection], members: Int) -> [Inspection] {
        var dateLabels: [Date: String] = [:], timeLabels: [Date: String] = [:]
        func date(_ value: Date) -> String {
            if let cached = dateLabels[value] { return cached }
            let label = value.formatted(date: .abbreviated, time: .shortened)
            dateLabels[value] = label; return label
        }
        func time(_ value: Date) -> String {
            if let cached = timeLabels[value] { return cached }
            let label = value.formatted(date: .omitted, time: .shortened)
            timeLabels[value] = label; return label
        }
        return inspections.map { original in
            var result = original
            result.timeLabel = date(original.time)
            result.rows = original.composition.map { item in
                #if METER_TESTS
                AccountPlanningComputationProbe.recordLabel()
                #endif
                return InspectionRow(id: item.id, label: item.label,
                    value: item.remaining.map { String(format: "%.0f%%", $0) } ?? "Unknown",
                    detail: "\(item.category.label) · \(item.evidence.rawValue) · read \(item.observedAt.map(date) ?? "unknown")",
                    reads: item.readTimes.count > 1 ? "Contributing reads: " + item.readTimes.map(time).joined(separator: ", ") : nil,
                    index: item.remaining.map { String(format: "%.1f index points", $0 / Double(max(1, members))) },
                    support: item.evidence == .conditional ? item.supportedThrough.map { "Supported through " + date($0) } : nil)
            }
            return result
        }
    }

    private static func pace(_ accounts: [CurrentSummary], idle: Bool) -> PaceSummary {
        let rates = accounts.compactMap { idle ? $0.idleRate : $0.measuredRate }
        return PaceSummary(indexRate: rates.isEmpty ? nil : rates.reduce(0, +) / Double(max(1, accounts.count)),
                           covered: rates.count, total: accounts.count)
    }

    private static func account(_ input: Input, now: Date, scenario: Scenario, clockValid: Bool, identityLabel: String?) -> Account {
        let source = input.source
        let historicalRead = source.identified && !source.report.quotaUnconfirmed && source.observedAt.map { $0.timeIntervalSince1970.isFinite && $0 <= now } == true
        let validRead = clockValid && source.sourceHealthy && historicalRead
        let limits = source.report.entries.map { entry -> Limit in
            let read = source.observedAt
            let historical = read.flatMap { windowAverage(entry.window, at: $0) }
            // A failed latest read cannot establish current quota. The explicit idle
            // scenario can still hold a verified successful reading under its assumption.
            let idleEligible = clockValid && historicalRead && historical != nil
            let idle = idleEligible ? windowAverage(entry.window, at: now) : nil
            let forecast = validRead ? read.map {
                CadenceForecast.make(window: entry.window, hours: input.cadence[entry.id] ?? [], now: $0)
            } : nil
            // Antigravity reports model resets without a window duration. Covered
            // observed cadence can still support a model forecast; an elapsed-window
            // average is required only for the idle scenario. Model limits never
            // contribute to the account index or account exhaustion events.
            let cadenceEligible = validRead && (historical != nil || source.provider == .antigravity)
            let scenarioRead = scenario == .idle ? idleEligible : cadenceEligible
            let curve = scenarioRead ? makeCurve(entry.window, forecast: forecast, rate: idle,
                                             now: now, scenario: scenario) : nil
            return Limit(entry: entry, main: source.provider != .antigravity && entry.bucketId == source.report.entries.first?.bucketId,
                         historicRate: measuredRate(input.cadence[entry.id] ?? [], at: read, valid: historicalRead), windowAverageAtRead: historicalRead ? historical : nil, idleRate: idle, forecast: forecast, curve: curve)
        }
        let reason: String
        if !clockValid { reason = "Clock unavailable · no planning estimate" }
        else if !source.identified { reason = "Unverified account" }
        else if !source.sourceHealthy {
            let main = limits.filter(\.main)
            reason = scenario == .idle && !main.isEmpty && main.allSatisfy({ $0.curve != nil })
                ? "If unused since last read · source unavailable · conditional only"
                : "Source unavailable · no planning estimate"
        }
        else if source.observedAt == nil { reason = "No successful reading" }
        else if source.observedAt.map({ $0 > now }) == true { reason = "Future reading · no planning estimate" }
        else if limits.contains(where: { $0.main && $0.entry.window.resetsAt.map({ $0 <= now.timeIntervalSince1970 }) == true }) {
            reason = "Reset crossed · current usage unknown"
        } else if source.provider == .antigravity { reason = "Per-model limits · account quota unknown" }
        else if !limits.contains(where: \.main) { reason = "Main quota unavailable" }
        else if limits.filter(\.main).contains(where: { $0.curve == nil }) {
            reason = scenario == .cadence ? "Historic pace retained · forward coverage unavailable" : "Idle scenario unavailable · window unknown"
        } else { reason = scenario.label + " · conditional future use" }
        return Account(input: input, limits: limits, reason: reason, validClock: clockValid, identityLabel: identityLabel)
    }

    private static func measuredRate(_ hours: [BurnHistory.CadenceHour], at read: Date?, valid: Bool) -> Double? {
        guard valid, let read else { return nil }
        let eligible = hours.filter { hour in
            hour.start.addingTimeInterval(3_600) <= read && read.timeIntervalSince(hour.start) < 35 * 86_400 &&
            hour.coveredSeconds >= 900 && hour.coveredSeconds <= 3_600 && hour.points.isFinite &&
            hour.points >= 0 && hour.rate.isFinite && hour.rate <= 100
        }
        let covered = eligible.reduce(0) { $0 + $1.coveredSeconds }
        return covered > 0 ? eligible.reduce(0) { $0 + $1.points } * 3_600 / covered : nil
    }

    /// A held observation divided by advancing elapsed-window time, never a new observed cadence tick.
    static func windowAverage(_ window: RateLimitWindow, at time: Date) -> Double? {
        guard time.timeIntervalSince1970.isFinite, let used = window.usedPercent, let reset = window.resetsAt, let minutes = window.windowDurationMins,
              minutes > 0, reset.isFinite, used.isFinite, (0...100).contains(used), time.timeIntervalSince1970 < reset else { return nil }
        let elapsed = time.timeIntervalSince1970 - (reset - Double(minutes) * 60)
        guard elapsed > 0, elapsed <= Double(minutes) * 60 else { return nil }
        return used * 3_600 / elapsed
    }

    private static func makeCurve(_ window: RateLimitWindow, forecast: CadenceForecast?, rate: Double?,
                                  now: Date, scenario: Scenario) -> Curve? {
        guard let resetSeconds = window.resetsAt, resetSeconds > now.timeIntervalSince1970,
              let used = window.usedPercent else { return nil }
        let reset = Date(timeIntervalSince1970: resetSeconds)
        if scenario == .cadence {
            guard let forecast, let end = forecast.supportedThrough, end > now,
                  (forecast.evaluationPoints.first?.time ?? .distantFuture) <= now else { return nil }
            var points = forecast.evaluationPoints
            if let exhausts = forecast.exhausts, let first = points.first, let last = points.last,
               first.time <= exhausts, exhausts <= last.time, exhausts < reset {
                points.removeAll { $0.time == exhausts }
                points.append(.init(time: exhausts, used: 100))
                points.sort { $0.time < $1.time }
            }
            return Curve(points: points, reset: reset, exhausts: forecast.exhausts)
        }
        guard let rate, rate.isFinite, rate >= 0 else { return nil }
        let exhausts = used >= 100 ? now : rate > 0 ? now.addingTimeInterval((100 - used) / rate * 3_600) : nil
        let endUsed = min(100, used + rate * reset.timeIntervalSince(now) / 3_600)
        var points = [CadenceForecast.Point(time: now, used: used)]
        if let exhausts, exhausts > now, exhausts < reset { points.append(.init(time: exhausts, used: 100)) }
        points.append(.init(time: reset, used: endUsed))
        return Curve(points: points, reset: reset, exhausts: exhausts.flatMap { $0 < reset ? $0 : nil })
    }

    private static func exhaustionEvents(_ accounts: [Account], now: Date, modelCaps: Bool) -> [Event] {
        var result: [Event] = []
        for account in accounts {
            let candidates = account.limits.filter { modelCaps ? !$0.main : $0.main }.compactMap { limit -> (Limit, Date)? in
                guard let curve = limit.curve, let time = curve.exhausts, time >= now, time < curve.reset,
                      curve.remaining(at: time) != nil else { return nil }
                if !modelCaps && account.remaining(at: time) == nil { return nil }
                return (limit, time)
            }.sorted { ($0.1, $0.0.entry.id) < ($1.1, $1.0.entry.id) }
            for (limit, time) in modelCaps ? candidates : Array(candidates.prefix(1)) {
                let composition: [Composition] = modelCaps ? [] : accounts.map { other in
                    Self.composition(other, remaining: other.remaining(at: time))
                }
                result.append(Event(accountID: account.id, accountLabel: account.label,
                                    limitLabel: modelCaps ? limit.entry.bucketName + " " + limit.entry.window.label : limit.entry.window.label,
                                    limitID: limit.entry.id, time: time, modelCap: modelCaps, composition: composition))
            }
        }
        return result.sorted { ($0.time, $0.id) < ($1.time, $1.id) }
    }

    private static func composition(_ account: Account, remaining: Double?, observed: Bool = false, readTimes: [Date]? = nil) -> Composition {
        let reads = readTimes ?? account.input.source.observedAt.map { [$0] } ?? []
        return Composition(id: account.id, label: account.label, remaining: remaining, category: account.input.category,
                    provider: account.input.source.provider, observedAt: reads.min(), readTimes: reads,
                    latestRead: account.input.source.observedAt,
                    supportedThrough: account.main.compactMap { $0.curve?.points.last?.time }.min(),
                    evidence: remaining == nil ? .unknown : observed ? .observed : .conditional)
    }

    private static func groupKey(_ account: Account, grouping: Grouping) -> String {
        switch grouping { case .provider: return account.input.source.provider.rawValue
        case .category: return account.input.category.rawValue
        case .account: return account.id }
    }
    private static func groupLabel(_ account: Account, grouping: Grouping) -> String {
        switch grouping { case .provider: return account.input.source.provider.name
        case .category: return account.input.category.label
        case .account: return account.label }
    }

    /// At most 239 chart/inspection timestamps. Cells containing a gap or reset become
    /// entirely unknown instead of joining unsupported endpoints. Dense events stay separate.
    private static func stacked(_ accounts: [Account], legend: [Legend], now: Date, range: ClosedRange<Date>,
                                grouping: Grouping, events: [Event]) -> (layers: [Layer], inspections: [Inspection], condensed: Bool) {
        guard !accounts.isEmpty else { return ([], [], false) }
        let streams = accounts.map { historicalPoints($0, range: range, now: now) }
        var critical: Set<Date> = [range.lowerBound, now, range.upperBound]
        for account in accounts {
            for limit in account.main {
                for time in limit.curve?.points.map(\.time) ?? [] where time > now && range.contains(time) { critical.insert(time) }
                if let reset = limit.entry.window.resetsAt, reset.isFinite {
                    let time = Date(timeIntervalSince1970: reset)
                    if time > now && range.contains(time) { critical.insert(time) }
                }
            }
        }
        for event in events where event.time > now && range.contains(event.time) { critical.insert(event.time) }
        let condensed = critical.count > 120 || streams.contains { $0.count > 120 }
        var boundaries: Set<Date> = critical.count <= 120 ? critical : [range.lowerBound, now, range.upperBound]
        let available = max(0, 120 - boundaries.count)
        let pastCount = available * 3 / 4, futureCount = available - pastCount
        for index in 1...max(1, pastCount) where index <= pastCount {
            boundaries.insert(range.lowerBound.addingTimeInterval(now.timeIntervalSince(range.lowerBound) * Double(index) / Double(pastCount + 1)))
        }
        for index in 1...max(1, futureCount) where index <= futureCount {
            boundaries.insert(now.addingTimeInterval(range.upperBound.timeIntervalSince(now) * Double(index) / Double(futureCount + 1)))
        }
        let ordered = boundaries.sorted()
        let groupIndices = legend.map { group in accounts.indices.filter { groupKey(accounts[$0], grouping: grouping) == group.id } }
        var cursors = Array(repeating: 0, count: accounts.count), layers: [Layer] = [], inspections: [Inspection] = []
        var priorSupport: [String]?, priorFuture = false, joinedSegment = ""
        func append(time: Date, values: [Double?], reads: [[Date]], segment: String, projected: Bool, observed: [Bool]) {
            inspections.append(Inspection(time: time, composition: accounts.indices.map {
                composition(accounts[$0], remaining: values[$0], observed: observed[$0], readTimes: reads[$0])
            }))
            let weight = 1 / Double(accounts.count)
            var lower = 0.0
            for (index, group) in legend.enumerated() {
                let sum = groupIndices[index].compactMap { values[$0] }.reduce(0, +) * weight
                layers.append(Layer(key: group.id, label: group.label, time: time, lower: lower, upper: lower + sum,
                                    segment: segment, projected: projected, unknown: false))
                lower += sum
            }
            let unknown = Double(values.filter { $0 == nil }.count) * 100 * weight
            layers.append(Layer(key: "unknown", label: "Unknown member share", time: time, lower: lower, upper: lower + unknown,
                                segment: segment, projected: projected, unknown: true))
        }
        for index in 0..<(ordered.count - 1) {
            let lower = ordered[index], upper = ordered[index + 1]
            let future = lower >= now
            let start = lower == now ? lower.addingTimeInterval(0.001) : lower
            let end = upper.addingTimeInterval(-0.001)
            guard end >= start else { continue }
            var startValues: [Double?] = [], endValues: [Double?] = [], startReads: [[Date]] = [], endReads: [[Date]] = []
            var supportIDs: [String?] = []
            for accountIndex in accounts.indices {
                let account = accounts[accountIndex]
                if future {
                    // Missing a dense exhaustion knot must produce uncertainty, not a diagonal past zero.
                    let interiorKnot = account.main.contains { limit in
                        (limit.curve?.points ?? []).contains { $0.time > start && $0.time < end }
                    }
                    let before = interiorKnot ? nil : account.remaining(at: start)
                    let after = interiorKnot ? nil : account.remaining(at: end)
                    let supported = before != nil && after != nil
                    supportIDs.append(supported ? account.id : nil)
                    startValues.append(supported ? before : nil); endValues.append(supported ? after : nil)
                    let reads = account.input.source.observedAt.map { [$0] } ?? []
                    startReads.append(reads); endReads.append(reads)
                } else {
                    let support = historicalInterval(streams[accountIndex], start: start, end: end, cursor: &cursors[accountIndex])
                    supportIDs.append(support?.0.segment)
                    startValues.append(support?.0.remaining); endValues.append(support?.1.remaining)
                    startReads.append(support?.0.readTimes ?? []); endReads.append(support?.1.readTimes ?? [])
                }
            }
            let signature = supportIDs.compactMap { $0 }
            // Only fully supported adjacent cells in the same verified runs can share
            // a drawing series. Unknown, reset, correction and observed/future boundaries
            // always start a new series; composition timestamps and budgets stay unchanged.
            let fullySupported = signature.count == accounts.count
            if !fullySupported || priorSupport != signature || priorFuture != future { joinedSegment = "cell/\(index)" }
            let segment = joinedSegment
            priorSupport = fullySupported ? signature : nil
            priorFuture = future
            append(time: start, values: startValues, reads: startReads, segment: segment, projected: future, observed: Array(repeating: !future, count: accounts.count))
            append(time: end, values: endValues, reads: endReads, segment: segment, projected: future, observed: Array(repeating: !future, count: accounts.count))
        }
        let current = accounts.map { $0.observedRemaining(at: now) ?? $0.remaining(at: now) }
        append(time: now, values: current, reads: accounts.map { $0.input.source.observedAt.map { [$0] } ?? [] }, segment: "now",
               projected: false, observed: accounts.map { $0.observedRemaining(at: now) != nil })
        inspections.sort { $0.time < $1.time }
        return (layers, inspections, condensed)
    }

    private static func historicalInterval(_ points: [HistoricalPoint], start: Date, end: Date, cursor: inout Int) -> (HistoricalPoint, HistoricalPoint)? {
        guard !points.isEmpty else { return nil }
        while cursor + 1 < points.count && points[cursor + 1].time <= start { cursor += 1 }
        let first = points[cursor]
        guard first.time <= start, start < first.supportThrough else { return nil }
        var last = first, index = cursor
        while index + 1 < points.count && points[index + 1].time <= end {
            let next = points[index + 1]
            guard next.time < last.supportThrough, next.segment == first.segment else { return nil }
            last = next; index += 1
        }
        guard end < last.supportThrough else { return nil }
        return (first, last)
    }

    private struct HistoricalPoint {
        let time: Date
        let remaining: Double
        let segment: String
        let supportThrough: Date
        let readTimes: [Date]
    }

    private static func historicalPoints(_ account: Account, range: ClosedRange<Date>, now: Date) -> [HistoricalPoint] {
        guard account.input.source.identified, !account.main.isEmpty else { return [] }
        guard account.validClock, let read = account.input.source.observedAt, read.timeIntervalSince1970.isFinite else { return [] }
        let streams = account.main.map { limit -> [BurnHistory.Sample] in
            var unique: [Date: BurnHistory.Sample] = [:]
            for reading in account.input.source.history[limit.entry.id] ?? [] where reading.provenance == .observed {
                let sample = reading.sample
                if sample.time.timeIntervalSince1970.isFinite, sample.time <= read && sample.time <= now, range.contains(sample.time), sample.used.isFinite,
                   (0...100).contains(sample.used), sample.resetsAt.map({ $0.isFinite && sample.time.timeIntervalSince1970 < $0 }) ?? true {
                    unique[sample.time] = sample
                }
            }
            if read <= now, range.contains(read), let used = limit.entry.window.usedPercent, used.isFinite, (0...100).contains(used),
               limit.entry.window.resetsAt.map({ $0.isFinite && read.timeIntervalSince1970 < $0 }) ?? true {
                unique[read] = .init(time: read, used: used, resetsAt: limit.entry.window.resetsAt)
            }
            return unique.values.sorted { $0.time < $1.time }
        }
        let times = Set(streams.flatMap { $0.map(\.time) }).sorted()
        var cursors = Array(repeating: 0, count: streams.count), result: [HistoricalPoint] = []
        var previousReset = "", previousTime: Date?, previousWindowUsage: [Double] = [], segment = 0
        for time in times {
            var samples: [BurnHistory.Sample] = []
            for index in streams.indices {
                let stream = streams[index]
                while cursors[index] + 1 < stream.count && stream[cursors[index] + 1].time <= time { cursors[index] += 1 }
                if !stream.isEmpty {
                    let sample = stream[cursors[index]]
                    if sample.time <= time, time.timeIntervalSince(sample.time) <= 600,
                       sample.resetsAt.map({ $0.isFinite && time.timeIntervalSince1970 < $0 }) ?? true { samples.append(sample) }
                }
            }
            guard samples.count == streams.count, let used = samples.map(\.used).max() else { previousTime = nil; continue }
            let reset = samples.map { sample -> String in sample.resetsAt.map { String($0) } ?? "no-reset" }.joined(separator: "/")
            let corrected = zip(previousWindowUsage, samples).contains { $1.used < $0 }
            if previousTime == nil || reset != previousReset || time.timeIntervalSince(previousTime!) > 600 || corrected { segment += 1 }
            let through = samples.map { sample in
                min(sample.time.addingTimeInterval(600.001), sample.resetsAt.map(Date.init(timeIntervalSince1970:)) ?? .distantFuture)
            }.min()!
            result.append(HistoricalPoint(time: time, remaining: 100 - used, segment: String(segment),
                                          supportThrough: through, readTimes: Array(Set(samples.map(\.time))).sorted()))
            previousReset = reset; previousTime = time; previousWindowUsage = samples.map(\.used)
        }
        return result
    }
}
