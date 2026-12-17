import Foundation

/// Anonymous synthetic histories only. This suite neither reads provider state nor
/// validates prediction accuracy on real accounts. It reports held-out error explicitly.
@main
enum ForecastAuditTests {
    static let now = ISO8601DateFormatter().date(from: "2026-09-28T00:00:00Z")!
    static var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }
    static func check(_ value: @autoclosure () -> Bool, _ message: String) {
        precondition(value(), message)
    }
    static func entry(_ id: String = "main/week", used: Double?, minutes: Int = 10_080,
                      reset: Date? = now.addingTimeInterval(7 * 86_400), bucket: String = "main",
                      name: String = "Main") -> UsageEntry {
        UsageEntry(id: id, bucketId: bucket, bucketName: name,
                   window: RateLimitWindow(usedPercent: used, windowDurationMins: minutes,
                                           resetsAt: reset?.timeIntervalSince1970))
    }
    static func report(_ entries: [UsageEntry], login: String? = "a@example.test",
                       workspace: String = "North", plan: String = "Team") -> UsageReport {
        UsageReport(entries: entries, plan: plan, accountType: "team", workspace: workspace, account: login)
    }

    @MainActor static func main() throws {
        try historyChecks()
        capacityChecks()
        try capacityCoverageJoinChecks()
        forecastChecks()
        try routingChecks()
        alertChecks()
        try promotionChecks()
        heldOutBacktest()
        print("Forecast audit regressions passed; no real-account calibration claimed.")
    }

    @MainActor static func historyChecks() throws {
        let history = BurnHistory(url: nil)
        let a0 = report([entry(used: 10)])
        let b0 = report([entry(used: 70)], login: "b@example.test")
        let a1 = report([entry(used: 12)])
        let b1 = report([entry(used: 74)], login: "b@example.test")
        history.record(.claude, report: a0, at: now)
        history.record(.claude, report: b0, at: now.addingTimeInterval(60))
        history.record(.claude, report: a1, at: now.addingTimeInterval(1_800))
        history.record(.claude, report: b1, at: now.addingTimeInterval(1_860))
        let ah = history.cadenceHours(.claude, window: a1.entries[0], report: a1)
        let bh = history.cadenceHours(.claude, window: b1.entries[0], report: b1)
        check(abs(ah.reduce(0) { $0 + $1.points } - 2) < 1e-9, "A does not absorb B's usage")
        check(abs(bh.reduce(0) { $0 + $1.points } - 4) < 1e-9, "B does not absorb A's usage")
        check(history.current(.claude, window: a1.entries[0], report: a1).map(\.used) == [10, 12], "Current samples are identity scoped")
        check(history.current(.claude, window: a1.entries[0]).isEmpty, "Known-account history is never provider-wide history")
        let anonymous = report([entry(used: 10)], login: nil)
        history.record(.claude, report: anonymous, at: now)
        history.record(.claude, report: report([entry(used: 20)], login: nil), at: now.addingTimeInterval(1_800))
        check(history.cadenceHours(.claude, window: anonymous.entries[0], report: anonymous).isEmpty,
              "An unidentified current report cannot use quarantine cadence as account evidence")
        for changed in [report(a1.entries, workspace: "South"), report(a1.entries, plan: "Pro")] {
            check(history.cadenceHours(.claude, window: changed.entries[0], report: changed).isEmpty,
                  "Workspace and plan changes do not inherit old rates")
        }
        let resized = entry(used: 12, minutes: 300)
        check(history.cadenceHours(.claude, window: resized, report: a1).isEmpty, "Duration changes do not inherit a rate")
        let drifted = entry(used: 12, reset: now.addingTimeInterval(7 * 86_400 + 1))
        check(history.current(.claude, window: drifted, report: a1).map(\.used) == [10, 12], "One-second reset rounding preserves the same window readings")
        let isolated = BurnHistory(url: nil)
        isolated.record(.claude, report: a0, at: now)
        isolated.record(.claude, report: report([entry(used: 50)]), at: now.addingTimeInterval(3_601))
        check(isolated.cadenceHours(.claude, window: a0.entries[0], report: a0).isEmpty, "Unread gaps do not manufacture rates")
        isolated.record(.claude, report: report([entry(used: 1)]), at: now.addingTimeInterval(4_000))
        check(isolated.cadenceHours(.claude, window: a0.entries[0], report: a0).isEmpty, "Downward corrections are not consumption")
        let nextInstance = entry(used: 12, reset: now.addingTimeInterval(7 * 86_400 + 300))
        isolated.record(.claude, report: report([nextInstance]), at: now.addingTimeInterval(4_100))
        check(isolated.cadenceHours(.claude, window: drifted, report: a0).isEmpty, "Changed resets split evidence")
        let expired = BurnHistory(url: nil)
        let exp0 = report([entry(used: 10, reset: now.addingTimeInterval(60))])
        let exp1 = report([entry(used: 20, reset: now.addingTimeInterval(60))])
        expired.record(.claude, report: exp0, at: now)
        expired.record(.claude, report: exp1, at: now.addingTimeInterval(120))
        check(expired.cadenceHours(.claude, window: exp0.entries[0], report: exp0).isEmpty, "Intervals crossing a passed reset are invalid")

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("burn-history.plist")
        let stored = BurnHistory(url: url, now: now)
        defer { stored.flush() }
        stored.record(.claude, report: a0, at: now)
        stored.record(.claude, report: a1, at: now.addingTimeInterval(1_800))
        stored.flush()
        let encoder = PropertyListEncoder()
        try encoder.encode([String: [String: [BurnHistory.CadenceHour]]]()).write(to: directory.appendingPathComponent("burn-cadence.plist"))
        let recovered = BurnHistory(url: url, now: now.addingTimeInterval(3_600))
        defer { recovered.flush() }
        recovered.flush()
        check(recovered.cadenceHours(.claude, window: a1.entries[0], report: a1) == ah,
              "Missing cadence recovers even when a cadence file already exists")
        let restarted = BurnHistory(url: url, now: now.addingTimeInterval(3_600))
        defer { restarted.flush() }
        check(restarted.cadence == recovered.cadence, "Repeated migration does not add duplicate consumption")
        let legacy: [String: [String: [BurnHistory.Sample]]] = ["claude": ["main/week": [
            .init(time: now, used: 10, resetsAt: a0.entries[0].window.resetsAt),
            .init(time: now.addingTimeInterval(1_800), used: 80, resetsAt: a0.entries[0].window.resetsAt)]]]
        try encoder.encode(legacy).write(to: url)
        let unidentified = BurnHistory(url: url, now: now.addingTimeInterval(3_600))
        defer { unidentified.flush() }
        check(unidentified.samples["claude"] != nil && unidentified.current(.claude, window: a0.entries[0], report: a0).isEmpty,
              "Legacy unidentified snapshots stay preserved and cannot be reassigned by reset coincidence")
    }

    @MainActor static func capacityChecks() {
        let history = BurnHistory(url: nil)
        let weeklyReset = now.addingTimeInterval(86_400)
        // Five active days, every 3 minutes. The weekly quota is rounded to whole points,
        // so many fully covered hours have a zero point change at a true 0.5 points/hour.
        for day in stride(from: 5, through: 1, by: -1) {
            let start = now.addingTimeInterval(Double(-day * 86_400 + 9 * 3_600))
            for minute in stride(from: 0, through: 8 * 60, by: 3) {
                let elapsed = Double(minute) / 60
                let time = start.addingTimeInterval(Double(minute) * 60)
                let sessionIndex = minute / 240
                let sessionReset = start.addingTimeInterval(Double(sessionIndex * 4 + 5) * 3_600)
                let sessionUsed = elapsed.truncatingRemainder(dividingBy: 4) * 10
                let weekUsed = floor(20 + Double(5 - day) * 4 + elapsed * 0.5)
                history.record(.claude, report: report([
                    entry("main/session", used: sessionUsed, minutes: 300, reset: sessionReset),
                    entry(used: weekUsed, reset: weeklyReset)]), at: time)
            }
        }
        let current = report([
            entry("main/session", used: 0, minutes: 300, reset: now.addingTimeInterval(5 * 3_600)),
            entry(used: 98, reset: weeklyReset)])
        let capacity = history.workCapacity(.claude, report: current, updatedAt: now, now: now)
        check(capacity != nil, "Quantized weekly evidence is usable when the active short window covers it")
        check(abs((capacity?.hours ?? 0) - 4) < 0.8, "Zero-change weekly hours are included; implied rate remains within 20 percent of 0.5")
        check((capacity?.observedHours ?? 0) > 30 && capacity?.observedDays == 5, "Observed work coverage is reported")
        var missingCap = current
        missingCap = report(current.entries + [entry("main/month", used: 90, minutes: 43_200)])
        check(history.workCapacity(.claude, report: missingCap, updatedAt: now, now: now) == nil, "Missing monthly evidence never becomes zero consumption")
        check(history.workCapacity(.claude, report: current, updatedAt: now.addingTimeInterval(-601), now: now) == nil, "Stale readings suppress capacity")
    }

    static func pattern(at cutoff: Date, days: Int = 28, fullCoverage: Bool) -> [BurnHistory.CadenceHour] {
        (1...days).flatMap { day in
            (0..<24).compactMap { hour in
                if !fullCoverage && !(9...17).contains(hour) { return nil }
                return .init(start: cutoff.addingTimeInterval(Double(-day * 86_400 + hour * 3_600)),
                             points: (9...17).contains(hour) ? 1 : 0, coveredSeconds: 3_600)
            }
        }
    }

    static func forecastChecks() {
        let window = entry(used: 60, reset: now.addingTimeInterval(86_400)).window
        let incomplete = CadenceForecast.make(window: window, hours: pattern(at: now, fullCoverage: false), now: now, calendar: utc)
        check(incomplete.quality == .lowConfidence && incomplete.uncoveredFutureHours == 15 && incomplete.observedClockHours == 9,
              "Awake-only history explicitly reports unobserved future hours")
        check(incomplete.points.isEmpty && incomplete.atReset == nil && incomplete.exhausts == nil,
              "Unobserved hours become neither invented idle time nor the observed mean")
        let complete = CadenceForecast.make(window: window, hours: pattern(at: now, fullCoverage: true), now: now, calendar: utc)
        check(abs((complete.atReset ?? 0) - 69) < 0.001, "Observed zero hours remain zero; work hours are not diluted")
        let polluted = pattern(at: now, fullCoverage: true) + (0..<24).map {
            BurnHistory.CadenceHour(start: now.addingTimeInterval(Double($0) * 3_600), points: 100, coveredSeconds: 3_600)
        }
        let leaked = CadenceForecast.make(window: window, hours: polluted, now: now, calendar: utc)
        check(leaked.points == complete.points, "Future full and partially open hours cannot leak into a cutoff forecast")
        check(CadenceForecast.make(window: window, hours: [], now: now).atReset == nil, "No evidence does not predict zero")
        check(CadenceForecast.make(window: window, hours: polluted, now: now, fresh: false).quality == .unavailable, "Stale state is unavailable")
    }

    static func routingChecks() throws {
        let table = try JSONDecoder().decode(ModelCapabilities.self, from: Data(#"""
        {"version":1,"as_of":"synthetic","work_types":["coding"],"models":[
          {"id":"model-a","provider":"claude","display":"Model A","scores":{"coding":90}},
          {"id":"model-b","provider":"claude","display":"Model B","scores":{"coding":85}}]}
        """#.utf8))
        let exhausted = report([entry("main/session", used: 30, minutes: 300), entry(used: 100)])
        let seat = Router.liveSeat(.claude, report: exhausted, now: now)!
        check(seat.remaining == 0 && seat.state == .exhausted, "Exhausted week binds even when the session is display-pinned")
        check(Router.recommend(.coding, table: table, seats: [.claude: [seat]]).isEmpty, "Exhausted account has no recommendation")
        check(Router.liveSeat(.claude, report: report([entry(used: nil)]), now: now) == nil, "Unknown main cap is excluded")
        let scoped = report([entry(used: 20), entry("a/week", used: nil, bucket: "a", name: "Model A"),
                             entry("b/week", used: 99, bucket: "b", name: "Model B")])
        let scopedSeat = Router.liveSeat(.claude, report: scoped, now: now, live: false)!
        let picks = Router.recommend(.coding, table: table, seats: [.claude: [scopedSeat]])
        check(picks.count == 1 && picks[0].model == "model-b" && picks[0].seat.remaining == 1,
              "Cached account model caps bind; unknown model A does not hide model B")
        let weeklyBurst = report([entry(used: 5, reset: now.addingTimeInterval(167 * 3_600))])
        check(Runway(window: weeklyBurst.entries[0].window, now: now)?.state == .tight,
              "A burst still has mathematically correct elapsed-window arithmetic")
        check(Router.liveSeat(.claude, report: weeklyBurst, now: now)?.state == .ok,
              "Elapsed-window arithmetic alone cannot penalize routing")
        let caps = Router.modelLimits(table: table, reports: [.claude: scoped], now: now)
        check(caps["model-a"]?.quotaKnown == false, "Unknown model-cap state is explicit")
    }

    static func alertChecks() {
        let window = entry(used: 5, reset: now.addingTimeInterval(167 * 3_600)).window
        var engine = AlertEngine()
        let input = AlertInput(windows: [.init(provider: .claude, id: "week", label: "Week", used: 5,
            resetsAt: window.resetsAt, runway: Runway(window: window, now: now), bonus: false)])
        check(engine.evaluate(input, now: now).isEmpty, "A one-hour weekly burst does not emit a depletion warning")
        let empty = entry(used: 100).window
        let exhausted = AlertInput(windows: [.init(provider: .claude, id: "week", label: "Week", used: 100,
            resetsAt: empty.resetsAt, runway: Runway(window: empty, now: now), bonus: false)])
        check(engine.evaluate(exhausted, now: now).contains { $0.kind == .runway }, "Actual exhaustion still alerts")
        let modeledWindow = entry(used: 95, reset: now.addingTimeInterval(86_400)).window
        let measured = CadenceForecast.make(window: modeledWindow, hours: pattern(at: now, fullCoverage: true), now: now, calendar: utc)
        let conditional = AlertInput(windows: [.init(provider: .claude, id: "observed", label: "Week", used: 95,
            resetsAt: modeledWindow.resetsAt, runway: Runway(window: modeledWindow, now: now), bonus: false,
            observedForecast: measured, accountIdentity: "synthetic-owner")])
        check(engine.evaluate(conditional, now: now).first?.body.hasPrefix("If observed cadence repeats") == true,
              "Observed evidence warnings state their conditional assumption")
    }

    @MainActor static func promotionChecks() throws {
        let feed = Data(#"{"providers":{"claude":{"events":[{"id":"public-reset","date":"2026-09-27T12:00:00Z","resetType":"banked"}]}}}"#.utf8)
        let promotions = try PromoFeed.parse(feed, now: now)
        check(promotions.count == 1 && !promotions[0].actionable,
              "A public banked-reset announcement never establishes this account's eligibility")
    }

    static func heldOutBacktest() {
        let start = now.addingTimeInterval(-42 * 86_400)
        let all: [BurnHistory.CadenceHour] = (0..<(42 * 24)).map { index in
            let day = index / 24, hour = index % 24
            // Held-out days include a gradual increase plus deterministic short bursts.
            let rate = (9...17).contains(hour) ? 0.8 + Double(day) * 0.006 + (day % 5 == 0 ? 0.15 : 0) : 0
            return .init(start: start.addingTimeInterval(Double(index) * 3_600), points: rate, coveredSeconds: 3_600)
        }
        var errors: [Double] = [], falseWarnings = 0, missedWarnings = 0
        for day in 28..<42 {
            let cutoff = start.addingTimeInterval(Double(day) * 86_400)
            let used = day % 2 == 0 ? 92.0 : 75.0
            let window = entry(used: used, reset: cutoff.addingTimeInterval(86_400)).window
            let forecast = CadenceForecast.make(window: window, hours: all, now: cutoff, calendar: utc)
            let trainingOnly = all.filter { $0.start.addingTimeInterval(3_600) <= cutoff }
            let withoutFuture = CadenceForecast.make(window: window, hours: trainingOnly, now: cutoff, calendar: utc)
            check(forecast.points == withoutFuture.points, "Each held-out forecast is identical after deleting the future")
            let actual = min(100, used + all.filter { $0.start >= cutoff && $0.start < cutoff.addingTimeInterval(86_400) }
                .reduce(0) { $0 + $1.points })
            guard let predicted = forecast.atReset else { preconditionFailure("Fully covered fixture must yield a forecast") }
            errors.append(abs(predicted - actual))
            if forecast.exhausts != nil && actual < 100 { falseWarnings += 1 }
            if forecast.exhausts == nil && actual >= 100 { missedWarnings += 1 }
        }
        let mae = errors.reduce(0, +) / Double(errors.count)
        check(errors.count == 14 && mae < 2, "Held-out synthetic fixture has bounded percentage-point error")
        print(String(format: "Synthetic held-out backtest: n=%d daily cutoffs, MAE=%.3f quota points, max=%.3f, false exhaustion=%d, missed exhaustion=%d.",
                     errors.count, mae, errors.max() ?? 0, falseWarnings, missedWarnings))
        print("Limitations: one constructed account pattern, overlapping training histories, no real-account error estimate or calibrated confidence.")
    }
}
