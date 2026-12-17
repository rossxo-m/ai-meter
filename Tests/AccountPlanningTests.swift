import Foundation
import CoreGraphics
import Combine

/// Every observation, cadence tick, identity, and preference domain here is synthetic.
@main
enum AccountPlanningTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static func check(_ condition: @autoclosure () -> Bool, _ message: String) { precondition(condition(), message) }
    static func entry(_ id: String = "main/session", used: Double? = 40, hours: Double = 5,
                      reset: Double = 2, bucket: String = "main") -> UsageEntry {
        .init(id: id, bucketId: bucket, bucketName: bucket == "main" ? "Main" : "Model cap",
              window: .init(usedPercent: used, windowDurationMins: Int(hours * 60),
                            resetsAt: now.addingTimeInterval(reset * 3_600).timeIntervalSince1970))
    }
    static func input(_ index: Int = 0, category: AccountCategory = .personal, age: Double = 0,
                      entries: [UsageEntry] = [entry()], healthy: Bool = true, rate: Double = 10) -> AccountPlanningModel.Input {
        let read = now.addingTimeInterval(-age)
        var evidence: [String: [BurnHistory.CadenceHour]] = [:]
        for entry in entries {
            evidence[entry.id] = (1...96).map { index in
                .init(start: read.addingTimeInterval(-Double(index) * 3_600), points: rate, coveredSeconds: 3_600)
            }
        }
        return .init(source: .init(provider: index % 2 == 0 ? .codex : .claude,
            report: .init(entries: entries, plan: "Synthetic Pro", account: "account-\(index)@example.test"),
            observedAt: read, source: age == 0 ? .current : .saved, healthy: healthy), category: category, cadence: evidence)
    }
    static func model(_ inputs: [AccountPlanningModel.Input], time: Date = now, scenario: AccountPlanningModel.Scenario = .idle,
                      grouping: AccountPlanningModel.Grouping = .provider) -> AccountPlanningModel {
        .make(inputs, now: time, grouping: grouping, scenario: scenario)
    }

    @MainActor static func main() async {
        classificationsSurviveReplacement()
        cursorDisplayLabelsStayDistinct()
        idleIsConditionalAndImmutable()
        unknownWeightAndGrouping()
        supportedEventsRespectEveryWindow()
        eventSelectionSurvivesClockRefresh()
        exactCadenceExhaustionAndBindingTie()
        modelCadenceDoesNotRequireWindowDuration()
        monthlyEvaluationKeepsOmittedHourlyKnots()
        exactForecastBoundAndWorstCaseCost()
        preparedPathsKeepEverySupportedEndpoint()
        freshNotStartedAndInvalidValues()
        retainedCadenceIsNotFreshCapacity()
        historicalSupportAndReadProvenance()
        historicalGapsAndBoundedStress()
        joinedSegmentsKeepGapsAndCorrections()
        immutableEvidenceCapture()
        inactiveCadenceSurvivesRestart()
        await literalLogoutIdleScenario()
        await coalescingAndClock()
        await selectivePublisherPath()
        await popupWorkerCancellation()
        print("Account planning tests passed: classification identity, immutable idle scenarios, fixed denominator, support/reset boundaries, coalescing, and bounded stress.")
    }

    static func cursorDisplayLabelsStayDistinct() {
        let subjects = ["synthetic-issuer|personal-account", "synthetic-issuer|work-account",
                        "synthetic-issuer|other-work-account"]
        let identities = subjects.map { ProviderAccountIdentity(cursorSubject: $0)! }
        let keys = identities.map(\.key)
        let labels = ProviderAccountIdentity.displayLabels(for: identities + identities)
        check(Set(labels.values).count == subjects.count, "Colliding opaque subjects have distinct display labels")
        check(labels == ProviderAccountIdentity.displayLabels(for: Array(identities.reversed())), "Labels do not depend on discovery order")
        check(keys == identities.map(\.key), "Display resolution never changes identity/history/category keys")
        let inputs = identities.enumerated().map { index, identity in
            AccountPlanningModel.Input(source: .init(provider: .cursor,
                report: .init(entries: [entry()], accountIdentity: identity), observedAt: now, source: .saved, healthy: false),
                category: index == 0 ? .personal : .work, cadence: [:])
        }
        let all = AccountPlanningModel.make(inputs, now: now, grouping: .account, scenario: .idle)
        let work = AccountPlanningModel.make(inputs, now: now, scope: .work, grouping: .account, scenario: .idle)
        check(Set(all.accounts.map(\.label)).count == inputs.count, "Chart legends and events can distinguish accounts")
        check(work.accounts.allSatisfy { account in all.accounts.first { $0.id == account.id }?.label == account.label },
              "Work/Personal filtering retains resolved account labels")
    }

    static func modelCadenceDoesNotRequireWindowDuration() {
        let opus = UsageEntry(id: "antigravity-model-v1/opus", bucketId: "antigravity", bucketName: "Antigravity",
            window: .init(usedPercent: 100, windowDurationMins: nil,
                          resetsAt: now.addingTimeInterval(6 * 3_600).timeIntervalSince1970, periodName: "Opus"))
        let flash = UsageEntry(id: "antigravity-model-v1/flash", bucketId: "antigravity", bucketName: "Antigravity",
            window: .init(usedPercent: 80, windowDurationMins: nil,
                          resetsAt: now.addingTimeInterval(6 * 3_600).timeIntervalSince1970, periodName: "Flash"))
        let readings = input(entries: [opus, flash]).cadence
        func source(healthy: Bool) -> AccountPlanningModel.Input {
            .init(source: .init(provider: .antigravity,
                report: .init(entries: [opus, flash], account: "model-pace@example.test"),
                observedAt: now, source: .current, healthy: healthy), category: .work, cadence: readings)
        }
        let measured = model([source(healthy: true)], scenario: .cadence)
        let limits = measured.accounts[0].limits
        check(limits.allSatisfy { !$0.main && $0.historicRate == 10 && $0.curve != nil },
              "Covered model cadence supports a model forecast without inventing a window duration")
        check(measured.events.isEmpty && measured.unknownWeight == 100 && measured.observedPace.indexRate == nil,
              "Model forecasts cannot contribute account exhaustion, account headroom, or aggregate pace")
        check(measured.modelEvents.count == 2 && measured.modelEvents.last?.time == now.addingTimeInterval(2 * 3_600),
              "Exhausted Opus and remaining Flash keep independent model exhaustion times")
        let failed = model([source(healthy: false)], scenario: .cadence)
        check(failed.accounts[0].limits.allSatisfy { $0.historicRate == 10 && $0.curve == nil },
              "Logout keeps last measured model pace but cannot establish a current cadence forecast")
        let idle = model([source(healthy: true)])
        check(idle.accounts[0].limits.allSatisfy { $0.windowAverageAtRead == nil && $0.idleRate == nil && $0.curve == nil },
              "Unknown window start cannot invent a decreasing idle window-average rate")
    }

    @MainActor static func classificationsSurviveReplacement() {
        let domain = "AIMeter.AccountPlanning.Synthetic.\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: domain)!
        defer { preferences.removePersistentDomain(forName: domain) }
        let labels = AccountClassificationStore(preferences: preferences)
        var report = UsageReport(entries: [entry()], plan: "Pro", accountType: "team", workspace: "Work Studio", account: "same@example.test")
        check(labels.category(provider: .claude, report: report) == .uncategorized, "Workspace name and team plan cannot infer Work")
        labels.set(.personal, provider: .claude, report: report)
        report = UsageReport(entries: [entry(used: 90)], plan: "Max", accountType: report.accountType, workspace: report.workspace, account: report.account)
        let replacement = AccountClassificationStore(preferences: preferences)
        check(replacement.category(provider: .claude, report: report) == .personal, "Plan/login-cache replacement cannot erase preference")
        report.workspace = "Different studio"
        check(replacement.category(provider: .claude, report: report) == .uncategorized, "Exact workspace identity remains distinct")
        report.workspace = "Work Studio"
        check(replacement.category(provider: .codex, report: report) == .uncategorized, "Other providers do not inherit a label")
        replacement.set(.work, provider: .codex, report: report)
        let reloaded = AccountClassificationStore(preferences: preferences)
        check(reloaded.category(provider: .codex, report: report) == .work, "Explicit Work label survives restart")
        check(reloaded.category(provider: .claude, report: report) == .personal, "Setting Work leaves the other provider's label intact")
        report.workspace = nil; report.account = "work@example.test"
        check(replacement.category(provider: .claude, report: report) == .uncategorized, "Email cannot infer Work")
    }

    static func idleIsConditionalAndImmutable() {
        let source = input(age: 3_600)
        let before = source.cadence
        let first = model([source]).accounts[0].main[0]
        let later = model([source], time: now.addingTimeInterval(3_600)).accounts[0].main[0]
        check(first.idleRate! > later.idleRate!, "Held used percentage / elapsed window decreases while idle")
        check(first.windowAverageAtRead == later.windowAverageAtRead, "Historic average stays fixed at read")
        check(source.cadence == before, "Never write synthetic idle evidence")
        check(source.source.report.entries[0].window.usedPercent == 40, "Scenario cannot change stored quota")
        let reset = model([source], time: now.addingTimeInterval(7_200))
        check(reset.accounts[0].remaining(at: reset.now) == nil && reset.unknownWeight == 100, "Reset cannot invent refill")
        check(model([input(age: -60)]).unknownWeight == 100, "Future reads cannot supply a scenario")
        check(model([input(healthy: false)], scenario: .cadence).unknownWeight == 100, "Failed source remains unknown in default cadence scenario")
        check(model([input(healthy: false)]).accounts[0].main[0].historicRate == 10, "Failure cannot erase separately labeled last successful cadence")
        check(model([input(entries: [entry(used: nil)])]).unknownWeight == 100, "Missing quota remains unknown")
    }

    static func unknownWeightAndGrouping() {
        let inputs = [input(0, category: .work, entries: [entry(used: 20)]), input(1, entries: [entry(used: nil)])]
        for grouping in AccountPlanningModel.Grouping.allCases {
            let result = model(inputs, grouping: grouping)
            check(result.memberCount == 2 && result.unknownWeight == 50, "Unknown member retains half the denominator")
            check(result.observedPace.covered == 1 && result.observedPace.indexRate == 5, "Historic aggregate rate retains unknown member weight")
            check(abs(result.knownHeadroom - 40) < 0.001, "Known 80% contributes 80/2 rather than dropping unknown member")
            let atNow = result.layers.filter { $0.time == now }
            check(abs(atNow.filter { !$0.unknown }.reduce(0) { $0 + $1.upper - $1.lower } - 40) < 0.001, "Grouping preserves known total")
            check(atNow.last?.upper == 90, "Unknown band denotes unknown weight, not available quota")
        }
        let work = AccountPlanningModel.make(inputs, now: now, scope: .work, scenario: .idle)
        check(work.memberCount == 1 && work.knownHeadroom == 80, "Scoped denominator includes exactly selected members")
        let minimum = model([input(entries: [entry(used: 20), entry("main/week", used: 80, hours: 168, reset: 48), entry("model/cap", used: 99, bucket: "model")])])
        check(minimum.knownHeadroom == 20, "Main minimum, not model cap, binds index")
    }

    static func supportedEventsRespectEveryWindow() {
        let a = input(0, entries: [entry(used: 90, reset: 2)])
        let b = input(1, entries: [entry(used: 30, reset: 0.1)])
        let result = model([a, b])
        check(result.events.count == 1, "Only main exhaustion strictly before own reset is an event")
        let event = result.events[0]
        check(event.accountID == a.source.id && event.time > now, "Find earliest supported main binding")
        check(event.composition.first { $0.id == b.source.id }?.remaining == nil, "Other account reset before event stays Unknown")
        let caps = model([input(entries: [entry(used: 90), entry("model/cap", used: 99, bucket: "model")])])
        check(caps.events.count == 1 && caps.modelEvents.count == 1, "Separate named model-cap events")
        check(caps.modelEvents[0].time < caps.events[0].time, "Earlier model cap does not replace main event")
        let unsupportedMain = model([input(entries: [entry(used: 90), entry("main/week", used: nil, hours: 168, reset: 48)])])
        check(unsupportedMain.events.isEmpty, "An unknown main window cannot establish full account exhaustion")
    }

    static func eventSelectionSurvivesClockRefresh() {
        let inputs = [input(0, entries: [entry(used: 90)]), input(1, entries: [entry(used: 80)])]
        let before = model(inputs)
        check(before.events.count == 2, "Selection regression has two supported exhaustion events")
        let selected = before.events[1]
        let after = model(inputs, time: now.addingTimeInterval(60))
        let retained = after.events.first { $0.id == selected.id }
        check(retained?.accountID == selected.accountID && retained?.limitID == selected.limitID,
              "A selected later event retains its account and limit through an idle clock refresh")
        check(retained!.time != selected.time, "Selection follows the newly adjusted idle exhaustion time")
        check(Set(after.events.map(\.id)).count == after.events.count, "Stable event identities remain distinct across accounts")
        let otherLimit = AccountPlanningModel.Event(accountID: selected.accountID, accountLabel: selected.accountLabel,
            limitLabel: "Weekly", limitID: "main/week", time: selected.time, modelCap: false, composition: [])
        check(otherLimit.id != selected.id, "A different binding limit remains a different selected event")
    }

    static func retainedCadenceIsNotFreshCapacity() {
        let saved = input(age: 3_600, entries: [entry(used: 40, hours: 10, reset: 5)])
        let result = model([saved], scenario: .cadence)
        check(result.accounts[0].main[0].historicRate != nil, "Saved rate retained after ten minutes")
        check(result.accounts[0].remaining(at: now) != nil, "Covered prefix may retain a labeled conditional scenario")
        check(CapacityOverviewModel.make([saved.source], now: now).rows[0].remaining == nil, "Planning cannot revive stale strict quota")
        check(CapacityOverviewModel.make([saved.source], now: now).feasibleHours == nil, "Planning cannot invent active-use hours")
        var sparse = saved
        sparse = .init(source: sparse.source, category: sparse.category, cadence: sparse.cadence.mapValues { Array($0.prefix(1)) })
        check(model([sparse], scenario: .cadence).accounts[0].remaining(at: now) == nil, "No bridging missing cadence coverage")
    }

    static func exactCadenceExhaustionAndBindingTie() {
        let result = model([input(entries: [entry(used: 90)], rate: 20)], scenario: .cadence)
        let curve = result.accounts[0].main[0].curve!
        let exhaustion = now.addingTimeInterval(1_800)
        check(abs(curve.exhausts!.timeIntervalSince(exhaustion)) < 0.001, "90 used at 20 points/h exhausts in thirty minutes")
        check(curve.remaining(at: exhaustion) == 0, "Exact inserted exhaustion knot is zero")
        check(curve.remaining(at: exhaustion.addingTimeInterval(60)) == 0, "After supported exhaustion remains zero")
        check(abs(curve.remaining(at: exhaustion.addingTimeInterval(-60))! - 1 / 3.0) < 0.001, "Before exhaustion retains the exact slope")
        check(curve.remaining(at: curve.reset) == nil, "Exhaustion never crosses reset support")
        let source = input(entries: [entry(used: 90)], rate: 20)
        let missingHour = Calendar.current.component(.hour, from: now.addingTimeInterval(3_600))
        let limited = source.cadence.mapValues { $0.filter { Calendar.current.component(.hour, from: $0.start) != missingHour } }
        let prefix = model([.init(source: source.source, category: source.category, cadence: limited)], scenario: .cadence).accounts[0].main[0].curve!
        check(prefix.remaining(at: exhaustion) == 0 && prefix.remaining(at: now.addingTimeInterval(3_601)) == nil,
              "Exact exhaustion zero stays inside the truly supported prefix")
        let base = input(entries: [entry("main/a", used: 40), entry("main/z", used: 40, hours: 168, reset: 48)], rate: 5)
        var cadence = base.cadence
        cadence["main/a"] = cadence["main/a"]!.map { .init(start: $0.start, points: 20, coveredSeconds: $0.coveredSeconds) }
        let tie = model([.init(source: base.source, category: base.category, cadence: cadence)])
        check(tie.observedPace.indexRate == 20, "Fastest tied binding limit determines index derivative regardless of entry ID")
    }

    static func freshNotStartedAndInvalidValues() {
        let notStarted = UsageEntry(id: "main/session", bucketId: "main", bucketName: "Main",
            window: .init(usedPercent: 0, windowDurationMins: 300, resetsAt: nil))
        let known = model([input(entries: [notStarted])])
        check(known.knownHeadroom == 100 && known.unknownWeight == 0 && known.supportedCount == 0,
              "Fresh not-started window has observed headroom without invented forward support")
        for used in [Double.nan, .infinity] {
            let invalid = model([input(entries: [entry(used: used)])])
            check(invalid.unknownWeight == 100 && invalid.observedPace.indexRate == nil, "Invalid percentages remain unknown")
        }
        check(model([input()], time: Date(timeIntervalSince1970: .nan)).unknownWeight == 100, "Invalid clock fails closed")
        var source = input().source
        source = .init(provider: .antigravity, report: source.report, observedAt: now, source: .current, healthy: true)
        let models = model([.init(source: source, category: .personal, cadence: [:])])
        check(models.unknownWeight == 100 && models.accounts[0].main.isEmpty && models.events.isEmpty,
              "Separate Antigravity model pools cannot establish a main account quota")
        let unverified = CapacityOverviewModel.Input(provider: .cursor, report: .init(entries: [entry()]),
                                                    observedAt: now, source: .current, healthy: true)
        let unknown = model([.init(source: unverified, category: .uncategorized, cadence: [:])])
        check(unknown.unknownWeight == 100,
              "Unverified provider readings cannot establish an identified account contribution")
        check(unknown.memberDescription == "0 accounts + 1 unverified provider" &&
              unknown.legend[0].memberDescription == "1 unverified provider",
              "An unverified provider placeholder cannot be labeled as a known account")
    }

    static func monthlyEvaluationKeepsOmittedHourlyKnots() {
        let monthly = entry("main/month", used: 40, hours: 720, reset: 480)
        let base = input(0, entries: [monthly])
        let secondHour = Calendar.current.component(.hour, from: now.addingTimeInterval(3_600))
        let hours = base.cadence[monthly.id]!.map { hour in
            BurnHistory.CadenceHour(start: hour.start,
                points: Calendar.current.component(.hour, from: hour.start) == secondHour ? 10 : 0,
                coveredSeconds: hour.coveredSeconds)
        }
        let source = AccountPlanningModel.Input(source: base.source, category: .personal, cadence: [monthly.id: hours])
        let other = input(1, entries: [entry(used: 90, reset: 3)], rate: 10)
        let result = model([source, other], scenario: .cadence)
        let limit = result.accounts.first { $0.id == source.source.id }!.main[0]
        let firstHour = now.addingTimeInterval(3_600)
        FileHandle.standardError.write(Data("Synthetic monthly omitted-knot evaluation: +1h remaining \(String(describing: limit.curve!.remaining(at: firstHour))); \(limit.forecast!.points.count) decimated display points.\n".utf8))
        check(limit.forecast!.points.count <= 241 && !limit.forecast!.points.contains { $0.time == firstHour },
              "Monthly display forecast stays decimated and omits the first hourly knot")
        check(limit.forecast!.evaluationPoints.count == 481 && limit.forecast!.evaluationPoints.contains { $0.time == firstHour },
              "Full monthly numerical evidence retains every supported hourly boundary")
        check(limit.curve!.remaining(at: firstHour) == 60,
              "Exact planning evaluator retains zero first-hour usage despite display downsampling")
        let event = result.events.first { $0.accountID == other.source.id }!
        check(event.time == firstHour && event.composition.first { $0.id == source.source.id }?.remaining == 60,
              "Another account's exhaustion composition uses the exact omitted monthly knot")
    }

    static func exactForecastBoundAndWorstCaseCost() {
        let partial = now.addingTimeInterval(1_234)
        let reset = partial.addingTimeInterval(35 * 86_400)
        let windows = ["main/month-a", "main/month-b"].map { id in
            UsageEntry(id: id, bucketId: "main", bucketName: "Main",
                window: .init(usedPercent: id.hasSuffix("a") ? 40 : 60, windowDurationMins: 50 * 1_440,
                              resetsAt: reset.timeIntervalSince1970))
        }
        let inputs = (0..<20).map { index -> AccountPlanningModel.Input in
            let base = input(index, entries: windows)
            let source = CapacityOverviewModel.Input(provider: base.source.provider, report: base.source.report,
                observedAt: partial, source: .current, healthy: true)
            return .init(source: source, category: .personal, cadence: base.cadence)
        }
        let begin = Date()
        let result = AccountPlanningModel.make(inputs, now: partial, grouping: .account, scenario: .cadence,
                                               horizon: 35 * 86_400)
        let elapsed = Date().timeIntervalSince(begin)
        let forecasts = result.accounts.flatMap { $0.main.compactMap(\.forecast) }
        check(forecasts.count == 40 && forecasts.allSatisfy { $0.evaluationPoints.count == 842 && $0.points.count <= 241 },
              "Partial first hour plus 35-day horizon stays at 842 numerical points and bounded display points per limit")
        check(result.accounts.flatMap(\.main).allSatisfy { ($0.curve?.points.count ?? 0) <= 843 },
              "Planning curve adds at most one exact exhaustion knot to the bounded hourly evaluator")
        check(result.inspections.count <= 240 && result.layers.count <= 21 * 240,
              "Full numerical forecast arrays cannot expand rendered layer/composition allocation")
        check(elapsed < 3, "Worst-case numerical aggregation stays within the bounded fixture cost target")
        print(String(format: "Synthetic 35-day numerical aggregation: 20 accounts, 40 limits, %d hourly evaluation points, %d render points, %.3f s", forecasts.reduce(0) { $0 + $1.evaluationPoints.count }, result.layers.count, elapsed))
    }

    static func preparedPathsKeepEverySupportedEndpoint() {
        let range = now...now.addingTimeInterval(2)
        let points = [20.0, 10.0, 0.0].enumerated().map { index, upper in
            AccountPlanningModel.Layer(key: "a", label: "A", time: now.addingTimeInterval(Double(index)),
                lower: 0, upper: upper, segment: "verified", projected: false, unknown: false)
        }
        let series = AccountPlanningModel.ChartSeries(id: "a/verified", key: "a", points: points, range: range)
        var boundaryPoints: [CGPoint] = []
        series.boundaryPath!.applyWithBlock { element in
            if element.pointee.type == .moveToPoint || element.pointee.type == .addLineToPoint {
                boundaryPoints.append(element.pointee.points[0])
            }
        }
        check(boundaryPoints.count == points.count && boundaryPoints.last == CGPoint(x: 1, y: 1),
            "Prepared boundary retains the exact zero/exhaustion endpoint of a positive series")
        check(abs(boundaryPoints[0].x) < 1e-12 && abs(boundaryPoints[0].y - 0.8) < 1e-12 &&
              abs(boundaryPoints[1].x - 0.5) < 1e-12 && abs(boundaryPoints[1].y - 0.9) < 1e-12,
            "Prepared path origin and midpoint use exact normalized time/quota coordinates")
        check(series.areaPath!.boundingBoxOfPath.minX >= 0 && series.areaPath!.boundingBoxOfPath.maxX <= 1 &&
              series.areaPath!.boundingBoxOfPath.minY >= 0 && series.areaPath!.boundingBoxOfPath.maxY <= 1,
              "Prepared area stays in normalized plot coordinates")
        let zero = points.map { point in
            AccountPlanningModel.Layer(key: point.key, label: point.label, time: point.time,
                lower: 0, upper: 0, segment: point.segment, projected: point.projected, unknown: point.unknown)
        }
        let omitted = AccountPlanningModel.ChartSeries(id: "a/zero", key: "a", points: zero, range: range)
        check(omitted.areaPath == nil && omitted.boundaryPath == nil && omitted.points.count == points.count,
            "Only entire zero-height series omit rendering; numerical evidence remains intact")
        let result = model([input()])
        check(result.inspections.allSatisfy { !$0.timeLabel.isEmpty && $0.rows.count == $0.composition.count },
            "All bounded inspection text is prepared with the immutable model")
    }

    static func historicalSupportAndReadProvenance() {
        let entries = [entry("main/session", hours: 168, reset: 48), entry("main/week", hours: 168, reset: 48)]
        var source = input(entries: entries).source
        let earliest = now.addingTimeInterval(-900)
        for (index, entry) in entries.enumerated() {
            source.history[entry.id] = (0..<70).map { tick in
                let time = earliest.addingTimeInterval(-Double(69 - tick) * 200 + Double(index) * 100)
                return .init(sample: .init(time: time, used: 10 + Double(tick) / 4,
                                          resetsAt: entry.window.resetsAt))
            }
        }
        // A more recent week reading must not renew the session's older support deadline.
        source.history["main/week"]!.append(.init(sample: .init(time: now.addingTimeInterval(-450), used: 29,
                                                               resetsAt: entries[1].window.resetsAt)))
        let result = model([.init(source: source, category: .personal, cadence: [:])])
        let observed = result.inspections.filter { $0.time < now && $0.composition[0].remaining != nil }
        check(!observed.isEmpty, "Asynchronously sampled windows retain verified common support")
        check(observed.allSatisfy { inspection in
            let item = inspection.composition[0]
            return item.observedAt != now && !item.readTimes.isEmpty && item.readTimes.allSatisfy { $0 <= inspection.time }
        }, "Historical inspection reports actual contributing reads instead of latest source read")
        check(result.inspections.filter { $0.time >= earliest.addingTimeInterval(600.001) && $0.time < now }
            .allSatisfy { $0.composition[0].remaining == nil }, "Newer coarse-window samples cannot renew an older main window")
        let pastReset = now.addingTimeInterval(-7_200)
        source.history["main/session"] = (0..<31).map { tick in
            .init(sample: .init(time: pastReset.addingTimeInterval(-300 - Double(30 - tick) * 200), used: 20,
                                resetsAt: pastReset.timeIntervalSince1970))
        }
        source.history["main/week"] = source.history["main/session"]
        let reset = model([.init(source: source, category: .personal, cadence: [:])])
        check(reset.inspections.filter { $0.time >= pastReset && $0.time < now }
            .allSatisfy { $0.composition[0].remaining == nil }, "Reading five minutes before reset stops at reset rather than freshness expiry")
        let conditional = model([input(age: 1_800)])
        check(conditional.inspections.first { $0.time == now }?.heading == "Conditional scenario", "At-Now scenario cannot claim observed readings")
        let mixed = model([input(), input(1, age: 1_800)])
        check(mixed.inspections.first { $0.time == now }?.heading == "Mixed evidence", "At-Now mixed provenance is explicit")
        let shared = [input(1), input(3)].map { value -> AccountPlanningModel.Input in
            var report = value.source.report; report.workspace = "Same studio"
            let source = CapacityOverviewModel.Input(provider: value.source.provider, report: report,
                observedAt: now, source: .current, healthy: true)
            return .init(source: source, category: .work, cadence: value.cadence)
        }
        let labels = model(shared).accounts.map(\.label)
        check(Set(labels).count == 2 && labels.allSatisfy { $0.contains("Same studio") && $0.contains("@example.test") },
              "Workspace-sharing accounts retain their individual login labels")
    }

    @MainActor static func immutableEvidenceCapture() {
        let history = BurnHistory(url: nil, now: now)
        let first = input().source.report
        history.record(.codex, report: first, at: now.addingTimeInterval(-300))
        let captured = history.evidenceSnapshot()
        history.record(.codex, report: input(entries: [entry(used: 50)]).source.report, at: now)
        let before = captured.retainedHistory(.codex, window: first.entries[0], report: first, observedAt: now, now: now)
        check(before.verified.count == 1 && before.verified[0].used == 40, "Immutable COW archive does not follow later live mutations")
        check(history.evidenceSnapshot().samples != captured.samples, "Later evidence captures see the new archive")
    }

    @MainActor static func inactiveCadenceSurvivesRestart() {
        let archive = BurnHistory(url: nil, now: now)
        let quota = entry(used: 34, hours: 168)
        let source = input(entries: [quota]).source
        for tick in 0...24 {
            let reading = input(entries: [entry(used: Double(10 + tick), hours: 168)]).source.report
            archive.record(.codex, report: reading, at: now.addingTimeInterval(-21_600 + Double(tick) * 900))
        }
        let before = archive.evidenceSnapshot()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("account-planning-retention-\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let url = directory.appendingPathComponent("burn-history.plist")
            try PropertyListEncoder().encode(before.samples).write(to: url)
            try PropertyListEncoder().encode(before.cadence).write(to: directory.appendingPathComponent("burn-cadence.plist"))
            let later = now.addingTimeInterval(40 * 86_400)
            let restarted = BurnHistory(url: url, now: later)
            let after = restarted.evidenceSnapshot()
            check(after.cadence == before.cadence, "Inactive raw cadence namespace survives restart more than thirty-five days later")
            let retained = AccountPlanningModel.Input(source: source, category: .personal,
                cadence: [quota.id: after.cadenceHours(.codex, window: quota, report: source.report)])
            let result = model([retained], time: later, scenario: .cadence)
            check(result.accounts[0].main[0].historicRate == 4, "Historic pace is evaluated at its actual old read rather than today's date")
            check(result.unknownWeight == 100 && result.events.isEmpty, "Retained historic cadence cannot invent forward support beyond reset")
        } catch { preconditionFailure("Synthetic retention fixture failed: \(error)") }
    }

    static func historicalGapsAndBoundedStress() {
        var inputs: [AccountPlanningModel.Input] = []
        for accountIndex in 0..<20 {
            let base = input(accountIndex, entries: [entry(used: Double(20 + accountIndex), hours: 168)])
            var source = base.source
            source.history["main/session"] = (0..<288).map { index -> CapacityOverviewModel.Reading in
                let time = now.addingTimeInterval(-Double(288 - index) * 300 - Double(accountIndex) * 7)
                let resetOffset = -Double(288 - index - 6 + index % 6) * 300
                let sample = BurnHistory.Sample(time: time, used: Double(index % 6) / 5,
                                               resetsAt: now.addingTimeInterval(resetOffset).timeIntervalSince1970)
                return .init(sample: sample)
            }
            source.history["main/session"] = source.history["main/session"]!.enumerated().filter { $0.offset % 12 < 6 }.map(\.element)
            inputs.append(.init(source: source, category: base.category, cadence: base.cadence))
        }
        let begin = Date()
        let result = model(inputs, grouping: .account)
        let elapsed = Date().timeIntervalSince(begin)
        let uniqueTimes = Set(result.layers.map(\.time))
        check(result.memberCount == 20, "Point budget cannot discard accounts")
        check(uniqueTimes.count <= 240 && result.inspections.count <= 240, "Hard bound survives disconnected staggered history")
        check(result.layers.count <= 21 * 240, "Actual layer allocation scales with groups and bounded point count")
        check(result.inspections.reduce(0) { $0 + $1.composition.count } <= 20 * 240, "Composition allocation is bounded independently of history fragments")
        check(elapsed < 3, "Target aggregation budget, not FPS")
        print(String(format: "Synthetic aggregation: 20 staggered fragmented accounts, %d timestamps, %d layer points, %.3f s", uniqueTimes.count, result.layers.count, elapsed))
        var source = input().source
        source.history["main/session"] = [
            .init(sample: .init(time: now.addingTimeInterval(-3_600), used: 10, resetsAt: now.addingTimeInterval(7_200).timeIntervalSince1970)),
            .init(sample: .init(time: now.addingTimeInterval(-1_800), used: 20, resetsAt: now.addingTimeInterval(7_200).timeIntervalSince1970))]
        let gaps = model([.init(source: source, category: .personal, cadence: [:])])
        check(gaps.layers.contains { $0.unknown && $0.time < now && $0.upper - $0.lower == 100 }, "Historical gaps remain explicit unknown")
    }

    @MainActor static func coalescingAndClock() async {
        let controller = AccountPlanningController()
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let lock = NSLock(); var computed: [UInt64] = []
        controller.beforeComputeForTests { revision in
            lock.lock(); computed.append(revision); lock.unlock()
            if revision == 1 { entered.signal(); release.wait() }
        }
        func submit(_ used: Double, final: Bool = false) {
            controller.submit(inputs: [input(category: final ? .work : .personal, entries: [entry(used: used)])],
                              now: now, scope: final ? .work : .all,
                              grouping: final ? .category : .provider, scenario: .idle, horizon: final ? 86_400 : 21_600)
        }
        submit(10)
        check(entered.wait(timeout: .now() + 2) == .success, "Worker begins first request")
        submit(20); submit(30); submit(40, final: true)
        release.signal()
        for _ in 0..<200 {
            if controller.result?.revision == 4 { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        check(controller.result?.revision == 4 && controller.result?.planning.knownHeadroom == 60, "Latest correction wins even with unchanged read time")
        check(controller.result?.planning.legend.first?.id == "work" && controller.result?.planning.range.upperBound == now.addingTimeInterval(86_400),
              "Coalesced category, scope and range changes publish the latest revision")
        let actual = lock.withLock { computed }
        check(actual == [1, 4], "Exactly one replaceable pending request")
        check(!controller.clockNeedsUpdate(now.addingTimeInterval(5)), "No render/second recomputation")
        check(controller.clockNeedsUpdate(now.addingTimeInterval(60)), "Minute triggers recomputation")
        let reset = now.addingTimeInterval(61)
        controller.submit(inputs: [input(entries: [.init(id: "main", bucketId: "main", bucketName: "Main",
            window: .init(usedPercent: 10, windowDurationMins: 300, resetsAt: reset.timeIntervalSince1970))])], now: now.addingTimeInterval(60),
            scope: .all, grouping: .provider, scenario: .idle, horizon: 21_600)
        check(controller.clockNeedsUpdate(reset), "Reset crossing within one minute recomputes")
        let read = now.addingTimeInterval(-580)
        let dated = input()
        controller.submit(inputs: [.init(source: .init(provider: .codex, report: dated.source.report,
            observedAt: read, source: .saved, healthy: true), category: .personal, cadence: [:])], now: now,
            scope: .all, grouping: .provider, scenario: .idle, horizon: 21_600)
        check(controller.clockNeedsUpdate(now.addingTimeInterval(21)), "Freshness crossing inside one minute recomputes")
        let future = now.addingTimeInterval(22)
        controller.submit(inputs: [.init(source: .init(provider: .codex, report: dated.source.report,
            observedAt: future, source: .saved, healthy: true), category: .personal, cadence: [:])], now: now.addingTimeInterval(21),
            scope: .all, grouping: .provider, scenario: .idle, horizon: 21_600)
        check(controller.clockNeedsUpdate(future), "Future reading becoming eligible inside one minute recomputes")
    }

    @MainActor static func literalLogoutIdleScenario() async {
        let suite = "AIMeter.AccountPlanning.Logout.\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let good = input(category: .work, age: 60, entries: [entry(used: 40, hours: 10, reset: 5)])
        let meter = ProviderMeter(provider: .codex, preferences: preferences, read: { good.source.report })
        meter.report = good.source.report; meter.updatedAt = good.source.observedAt
        meter.error = "Synthetic CLI signed out"
        let reportBefore = meter.report!, readBefore = meter.updatedAt, cadenceBefore = good.cadence
        let current = CapacityOverviewModel.Input(provider: meter.provider, report: meter.report!, observedAt: meter.updatedAt,
                                                   source: .current, healthy: meter.error == nil)
        let cached = CapacityOverviewModel.Input(provider: .codex, report: good.source.report, observedAt: good.source.observedAt,
                                                  source: .saved, healthy: true)
        let inputs = [current, cached].map { AccountPlanningModel.Input(source: $0, category: .work, cadence: good.cadence) }
        let selected = CapacityOverviewModel.deduplicated(inputs.map(\.source))
        check(selected.count == 1 && selected[0].source == .current && !selected[0].sourceHealthy,
              "Same-date cached reading cannot mask literal logout error on current account")
        let controller = AccountPlanningController()
        func submit(_ time: Date, _ scenario: AccountPlanningModel.Scenario) async {
            controller.submit(inputs: inputs, now: time, scope: .all, grouping: .provider, scenario: scenario, horizon: 21_600)
            for _ in 0..<200 {
                if controller.result?.planning.now == time && controller.result?.planning.scenario == scenario && !controller.computing { return }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            preconditionFailure("Synthetic logout planning did not complete")
        }
        await submit(now, .idle)
        let idle = controller.result!.planning
        let provider = idle.providerSummaries.first { $0.id == .codex }!
        check(idle.memberCount == 1 && idle.knownHeadroom == 60 && idle.conditionalCount == 1 && idle.headroomLabel.contains("conditional index"),
              "Explicit idle scenario retains one clearly conditional logout account contribution")
        check(idle.accounts[0].observedRemaining(at: now) == nil && idle.inspections.first { $0.time == now }?.heading == "Conditional scenario",
              "Conditional logout scenario never reports current observed quota")
        check(provider.count == 1 && provider.conditionalCount == 1 && provider.idlePace.covered == 1 && provider.idlePace.indexRate == 8,
              "Provider aggregate preserves idle-adjusting pace after literal logout")
        check(controller.result!.capacity.rows[0].remaining == nil && controller.result!.capacity.feasibleHours == nil,
              "Conditional logout scenario cannot revive strict observed capacity")
        await submit(now.addingTimeInterval(3_600), .idle)
        let later = controller.result!.planning
        check(later.idlePace.indexRate! < idle.idlePace.indexRate! && later.knownHeadroom == 60,
              "Held usage keeps its conditional headroom while idle-adjusted average pace decreases")
        check(later.providerSummaries.first { $0.id == .codex }!.idlePace.indexRate! < provider.idlePace.indexRate!,
              "Provider idle summary advances elapsed-window time after logout")
        check(later.accounts[0].main[0].historicRate == 10 && later.accounts[0].input.cadence == cadenceBefore,
              "Idle assumption cannot overwrite historic cadence")
        check(meter.report!.entries.map(\.window) == reportBefore.entries.map(\.window) && meter.updatedAt == readBefore && good.cadence == cadenceBefore,
              "Literal logout scenario leaves report, read time and raw cadence unchanged")
        await submit(now, .cadence)
        let strict = controller.result!.planning
        check(strict.unknownWeight == 100 && strict.headroomLabel == "Index unknown" && strict.accounts[0].main[0].forecast == nil,
              "Latest failed read still blocks the default cadence forward estimate")
        for read in [Optional<Date>.none, Date(timeIntervalSince1970: .nan), now.addingTimeInterval(60)] {
            let unsupported = CapacityOverviewModel.Input(provider: .codex, report: good.source.report, observedAt: read,
                                                          source: .current, healthy: false)
            check(model([.init(source: unsupported, category: .work, cadence: good.cadence)]).unknownWeight == 100,
                  "Idle scenario requires a finite successful reading at or before Now")
        }
        let missing = UsageEntry(id: "main/session", bucketId: "main", bucketName: "Main",
                                 window: .init(usedPercent: 40, windowDurationMins: 600, resetsAt: nil))
        check(model([input(entries: [missing], healthy: false)]).unknownWeight == 100, "Logout scenario cannot invent a missing reset")
        check(model([input(entries: [entry(used: nil)], healthy: false)]).unknownWeight == 100, "Logout scenario cannot invent unknown reported usage")
        check(model([inputs[0]], time: now.addingTimeInterval(6 * 3_600)).unknownWeight == 100,
              "Logout scenario cannot refill a crossed reset")
    }

    static func joinedSegmentsKeepGapsAndCorrections() {
        var source = input(entries: [entry(used: 50, hours: 168)]).source
        source.history["main/session"] = (0...288).map { tick in
            .init(sample: .init(time: now.addingTimeInterval(-Double(288 - tick) * 300), used: 10 + Double(tick) / 10,
                                resetsAt: now.addingTimeInterval(7_200).timeIntervalSince1970))
        }
        func chart(_ source: CapacityOverviewModel.Input) -> AccountPlanningModel {
            model([.init(source: source, category: .personal, cadence: [:])])
        }
        let joined = chart(source)
        check(joined.series.contains { $0.key == "codex" && $0.points.count > 4 }, "Compatible verified cells share a drawing series")
        let gapStart = now.addingTimeInterval(-18_000), gapEnd = now.addingTimeInterval(-15_000)
        var missing = source
        missing.history["main/session"] = source.history["main/session"]!.filter { $0.sample.time < gapStart || $0.sample.time > gapEnd }
        func crosses(_ result: AccountPlanningModel, from: Date, through: Date) -> Bool {
            result.series.filter { $0.key == "codex" }.contains { series in
                series.points.contains { $0.time < from && $0.upper > $0.lower } &&
                    series.points.contains { $0.time > through && $0.upper > $0.lower }
            }
        }
        check(!crosses(chart(missing), from: gapStart, through: gapEnd), "Joined drawings never bridge unknown intervals")
        let correction = now.addingTimeInterval(-7_200)
        var corrected = source
        corrected.history["main/session"] = source.history["main/session"]!.map { reading in
            let sample = reading.sample
            return .init(sample: .init(time: sample.time, used: sample.time < correction ? sample.used : sample.used - 10,
                                       resetsAt: sample.resetsAt))
        }
        check(!crosses(chart(corrected), from: correction, through: correction), "Quota correction starts a new verified drawing run")
        let week = entry("main/week", used: 80, hours: 168, reset: 48)
        var masked = CapacityOverviewModel.Input(provider: .codex,
            report: .init(entries: [source.report.entries[0], week], plan: source.report.plan, account: source.report.account),
            observedAt: now, source: .current, healthy: true, history: corrected.history)
        masked.history[week.id] = corrected.history["main/session"]!.map { reading in
            .init(sample: .init(time: reading.sample.time, used: 80, resetsAt: week.window.resetsAt))
        }
        check(!crosses(chart(masked), from: correction, through: correction),
              "A non-limiting main-window correction still starts a separate verified run")
        var reset = corrected
        reset.history["main/session"] = corrected.history["main/session"]!.map { reading in
            let sample = reading.sample
            return .init(sample: .init(time: sample.time, used: sample.used,
                resetsAt: sample.time < correction ? correction.timeIntervalSince1970 : sample.resetsAt))
        }
        check(!crosses(chart(reset), from: correction, through: correction), "Reported reset starts a separate drawing run")
    }

    @MainActor static func selectivePublisherPath() async {
        let domain = "AIMeter.AccountPlanning.Publisher.\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: domain)!
        defer { preferences.removePersistentDomain(forName: domain) }
        let meter = ProviderMeter(provider: .codex, preferences: preferences, read: { input().source.report })
        let controller = AccountPlanningController()
        var captures = 0, capturedWorkspace: String?
        let subscription = AccountPlanningController.sourceChanges([meter]).sink { _ in
            controller.captureAfterChange { captures += 1; capturedWorkspace = meter.report?.workspace }
        }
        try? await Task.sleep(nanoseconds: 20_000_000)
        let initial = captures
        for tick in 1...4 { meter.now = now.addingTimeInterval(Double(tick) * 15) }
        try? await Task.sleep(nanoseconds: 20_000_000)
        check(captures == initial, "Actual selective publisher path excludes ProviderMeter's fifteen-second clock updates")
        meter.updatedAt = now
        meter.report = input().source.report
        meter.report?.workspace = "Corrected workspace"
        meter.report?.plan = "Corrected plan"
        meter.report = input(entries: [entry(used: 55)]).source.report
        meter.report?.workspace = "Final workspace"
        try? await Task.sleep(nanoseconds: 20_000_000)
        check(captures == initial + 1 && capturedWorkspace == "Final workspace", "Same-time quota/plan/workspace replacements coalesce and capture post-publication values")
        meter.error = "Synthetic failure"
        try? await Task.sleep(nanoseconds: 20_000_000)
        check(captures == initial + 2, "Source failure changes trigger the actual publisher path")
        withExtendedLifetime(subscription) {}
    }

    @MainActor static func popupWorkerCancellation() async {
        var old: AccountPlanningController? = AccountPlanningController()
        weak var releasedController = old
        let oldEntered = DispatchSemaphore(value: 0), releaseOld = DispatchSemaphore(value: 0)
        let newEntered = DispatchSemaphore(value: 0)
        let lock = NSLock(); var oldComputations = 0
        old!.beforeComputeForTests { _ in
            lock.lock(); oldComputations += 1; lock.unlock()
            oldEntered.signal(); releaseOld.wait()
        }
        func submit(_ controller: AccountPlanningController) {
            controller.submit(inputs: [input()], now: now, scope: .all, grouping: .provider, scenario: .idle, horizon: 21_600)
        }
        submit(old!)
        check(oldEntered.wait(timeout: .now() + 2) == .success, "First popup worker starts")
        submit(old!)
        old = nil
        check(releasedController == nil, "Worker callbacks do not retain a dismissed popup controller")
        releasedController = nil
        let replacement = AccountPlanningController()
        replacement.beforeComputeForTests { _ in newEntered.signal() }
        submit(replacement)
        check(newEntered.wait(timeout: .now() + 0.05) == .timedOut, "Rapid popup recreation cannot start parallel workers")
        releaseOld.signal()
        for _ in 0..<200 {
            if replacement.result != nil { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        let count = lock.withLock { oldComputations }
        check(count == 1 && replacement.result != nil, "Dismissed popup discards its pending request and replacement completes")
    }
}
