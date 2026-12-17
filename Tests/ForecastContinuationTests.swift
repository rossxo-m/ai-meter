import Foundation

/// Synthetic, account-scoped cadence only. No provider reads or application cache access.
@main
enum ForecastContinuationTests {
    static let now = ISO8601DateFormatter().date(from: "2026-09-28T09:00:00Z")!
    static var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    static func check(_ value: @autoclosure () -> Bool, _ message: String) {
        precondition(value(), message)
    }

    static func close(_ actual: Double?, _ expected: Double, _ message: String) {
        check(actual.map { abs($0 - expected) < 1e-9 } == true, message)
    }

    static func history(days: Int = 14, hours: [Int], rate: (Int) -> Double = { _ in 10 }) -> [BurnHistory.CadenceHour] {
        let midnight = utc.startOfDay(for: now)
        return (1...days).flatMap { day in
            hours.map { hour in
                .init(start: midnight.addingTimeInterval(Double(-day * 86_400 + hour * 3_600)),
                      points: rate(hour), coveredSeconds: 3_600)
            }
        }
    }

    static func window(used: Double? = 95, reset: Date = now.addingTimeInterval(86_400)) -> RateLimitWindow {
        RateLimitWindow(usedPercent: used, windowDurationMins: 10_080, resetsAt: reset.timeIntervalSince1970)
    }

    static func forecast(_ hours: [BurnHistory.CadenceHour], used: Double = 95,
                         at: Date = now, reset: Date = now.addingTimeInterval(86_400)) -> CadenceForecast {
        CadenceForecast.make(window: window(used: used, reset: reset), hours: hours, now: at, calendar: utc)
    }

    static func alerts(_ forecast: CadenceForecast, used: Double = 95) -> [MeterAlert] {
        let cap = window(used: used)
        var engine = AlertEngine()
        return engine.evaluate(AlertInput(windows: [.init(
            provider: .claude, id: "week", label: "Week", used: used,
            resetsAt: cap.resetsAt, runway: Runway(window: cap, now: now), bonus: false,
            observedForecast: forecast, accountIdentity: "synthetic-owner")]), now: now)
    }

    static func main() {
        laterGapRetainsExhaustion()
        earlierGapSuppressesExhaustion()
        immediateGapHasNoForecast()
        fractionalHourStopsAtGap()
        fullCoverageIsUnchanged()
        observedIdleDiffersFromMissing()
        evidenceAndAlertThresholdsRemain()
        invalidAndStaleInputsStayUnavailable()
        invalidEvidenceCannotExtendCoverage()
        longPrefixesIncludeTheirEndpoint()
        print("Forecast continuation regressions passed; synthetic coverage and alert gates only.")
    }

    static func laterGapRetainsExhaustion() {
        let value = forecast(history(hours: Array(9...13)))
        check(value.coveredHours == 70 && value.observedDays == 14, "Regression fixture has 70 measured hours on 14 days")
        check(value.quality == .ready, "Supported prefix retains the sufficient-evidence tier")
        close(value.exhausts?.timeIntervalSince(now), 1_800, "A later gap cannot erase supported 30-minute exhaustion")
        check(value.points.count == 6 && value.supportedThrough == now.addingTimeInterval(5 * 3_600),
              "Forecast stops at the first unsupported clock hour")
        check(value.atReset == nil && value.uncoveredFutureHours == 19, "Later missing hours leave reset usage unknown, even after exhaustion")
        check(alerts(value).first?.body.hasPrefix("If observed cadence repeats") == true,
              "A ready supported exhaustion still permits the conditional alert")
    }

    static func earlierGapSuppressesExhaustion() {
        let value = forecast(history(hours: [9, 11, 12, 13, 14]), used: 85)
        check(value.points.count == 2 && value.supportedThrough == now.addingTimeInterval(3_600),
              "Known hours after a gap do not resume the forecast")
        close(value.points.last?.used, 95, "Only the first covered hour contributes consumption")
        check(value.exhausts == nil && value.atReset == nil, "Exhaustion beyond the supported prefix remains unknown")
        check(alerts(value, used: 85).isEmpty, "No exhaustion alert crosses a coverage gap")
        let boundary = forecast(history(hours: [9, 11, 12, 13, 14]), used: 90)
        close(boundary.exhausts?.timeIntervalSince(now), 3_600, "Exhaustion exactly at the supported endpoint remains supported")
        check(boundary.atReset == nil, "Exhaustion at the supported boundary still does not establish reset coverage")
    }

    static func immediateGapHasNoForecast() {
        let value = forecast(history(hours: Array(10...14)))
        check(value.quality == .lowConfidence && value.points.isEmpty && value.supportedThrough == nil,
              "An unsupported next interval does not emit a forecast point")
        check(value.exhausts == nil && value.atReset == nil && value.uncoveredFutureHours == 19,
              "A later supported interval cannot invent an initial path")
    }

    static func fractionalHourStopsAtGap() {
        let start = now.addingTimeInterval(45 * 60)
        let value = forecast(history(hours: Array(9...13).filter { $0 != 10 }), used: 98, at: start,
                             reset: now.addingTimeInterval(2.5 * 3_600))
        close(value.exhausts?.timeIntervalSince(start), 12 * 60, "The remaining covered quarter hour supports a 12-minute estimate")
        check(value.points.count == 2 && value.supportedThrough == now.addingTimeInterval(3_600),
              "A partial first hour ends precisely at its boundary")
        check(value.atReset == nil && value.uncoveredFutureHours == 1, "A later covered partial reset hour cannot bridge the missing hour")
    }

    static func fullCoverageIsUnchanged() {
        let start = now.addingTimeInterval(15 * 60)
        let end = now.addingTimeInterval(3.5 * 3_600)
        let rates: [Int: Double] = [9: 8, 10: 4, 11: 0, 12: 2]
        let value = forecast(history(hours: Array(0..<24), rate: { rates[$0] ?? 1 }), used: 10, at: start, reset: end)
        let expected: [(Date, Double)] = [(start, 10), (now.addingTimeInterval(3_600), 16),
            (now.addingTimeInterval(2 * 3_600), 20), (now.addingTimeInterval(3 * 3_600), 20), (end, 21)]
        check(value.points.count == expected.count, "Full coverage keeps each original hourly point")
        for (point, pair) in zip(value.points, expected) {
            check(point.time == pair.0, "Full coverage point timestamps remain unchanged")
            close(point.used, pair.1, "Full coverage integrates the same observed rates")
        }
        check(value.quality == .ready && value.uncoveredFutureHours == 0 && value.observedClockHours == 24,
              "Full coverage retains its evidence and coverage state")
        check(value.supportedThrough == end && value.exhausts == nil, "A fully supported path reaches reset")
        close(value.atReset, 21, "Full coverage retains its reset estimate")
    }

    static func observedIdleDiffersFromMissing() {
        let rates: (Int) -> Double = { $0 == 11 ? 50 : 0 }
        let end = now.addingTimeInterval(3 * 3_600)
        let gap = forecast(history(hours: [9, 11, 12, 13], rate: rates), reset: end)
        check(gap.points.count == 2 && gap.points.allSatisfy { $0.used == 95 }, "Observed idle is a supported flat segment")
        check(gap.supportedThrough == now.addingTimeInterval(3_600) && gap.exhausts == nil && gap.atReset == nil,
              "An absent hour is never silently treated as idle")
        let idle = forecast(history(hours: [9, 10, 11, 12, 13], rate: rates), reset: end)
        close(idle.exhausts?.timeIntervalSince(now), 2.1 * 3_600, "An actually observed zero rate permits later covered consumption")
        close(idle.atReset, 100, "A fully supported observed-idle path can reach reset")
    }

    static func evidenceAndAlertThresholdsRemain() {
        let learning = forecast(history(days: 2, hours: Array(9...13)))
        check(learning.quality == .learning && learning.points.isEmpty, "Continuation does not lower the base 12-hour and 3-day gate")
        let underTwelveHours = forecast(history(days: 3, hours: Array(9...11)))
        check(underTwelveHours.quality == .learning && underTwelveHours.points.isEmpty,
              "Three observed days still require at least twelve covered hours")
        let sparse = forecast(history(days: 3, hours: Array(9...13)))
        check(sparse.quality == .lowConfidence && sparse.exhausts != nil, "A modeled prefix can have low evidence volume")
        check(alerts(sparse).isEmpty, "Low-confidence prefix exhaustion does not alert")
        let fewDays = forecast(history(days: 3, hours: Array(0..<24)))
        check(fewDays.coveredHours >= 48 && fewDays.quality == .lowConfidence && alerts(fewDays).isEmpty,
              "Many hours on fewer than seven days do not pass the alert confidence gate")
        let fewHours = forecast(history(hours: Array(9...11)))
        check(fewHours.observedDays == 14 && fewHours.quality == .lowConfidence && alerts(fewHours).isEmpty,
              "Many days with fewer than 48 hours do not pass the alert confidence gate")
        let insufficientRepeats = forecast(history(hours: Array(10...14)) + history(days: 2, hours: [9]))
        check(insufficientRepeats.points.isEmpty, "Each forecast hour still needs at least three distinct observed days")
    }

    static func invalidAndStaleInputsStayUnavailable() {
        let hours = history(hours: Array(9...13))
        let windows = [window(used: nil), window(used: .nan), window(used: .infinity), window(used: -.infinity),
            window(reset: now), window(reset: now.addingTimeInterval(-1)),
            window(reset: now.addingTimeInterval(36 * 86_400)),
            RateLimitWindow(usedPercent: 95, windowDurationMins: 10_080, resetsAt: nil),
            RateLimitWindow(usedPercent: 95, windowDurationMins: 10_080, resetsAt: .infinity)]
        for cap in windows {
            let value = CadenceForecast.make(window: cap, hours: hours, now: now, calendar: utc)
            check(value.quality == .unavailable && value.points.isEmpty && value.exhausts == nil && value.atReset == nil,
                  "Invalid or expired windows remain unavailable")
        }
        let stale = CadenceForecast.make(window: window(), hours: hours, now: now, calendar: utc, fresh: false)
        check(stale.quality == .unavailable && stale.points.isEmpty && alerts(stale).isEmpty,
              "Stale readings never produce a continuation or conditional alert")
        let empty = forecast([])
        check(empty.quality == .learning && empty.atReset == nil && empty.points.isEmpty, "No observations do not imply idle")
    }

    static func invalidEvidenceCannotExtendCoverage() {
        let valid = history(hours: [9, 11, 12, 13, 14])
        let gapHours = history(hours: [10])
        let pollutants: [[BurnHistory.CadenceHour]] = [
            gapHours.map { .init(start: $0.start, points: .nan, coveredSeconds: 3_600) },
            gapHours.map { .init(start: $0.start, points: -1, coveredSeconds: 3_600) },
            gapHours.map { .init(start: $0.start, points: 101, coveredSeconds: 3_600) },
            gapHours.map { .init(start: $0.start, points: 1, coveredSeconds: 899) },
            gapHours.map { .init(start: $0.start, points: 1, coveredSeconds: 3_601) },
            gapHours.map { .init(start: $0.start, points: 1, coveredSeconds: .nan) },
            gapHours.map { .init(start: $0.start.addingTimeInterval(-35 * 86_400), points: 1, coveredSeconds: 3_600) },
            (0..<4).map { .init(start: now.addingTimeInterval(Double($0) * 3_600), points: 10, coveredSeconds: 3_600) },
            [.init(start: now.addingTimeInterval(-30 * 60), points: 10, coveredSeconds: 1_800)]
        ]
        let baseline = forecast(valid, used: 85)
        for invalid in pollutants {
            let value = forecast(valid + invalid, used: 85)
            check(value.points == baseline.points && value.supportedThrough == baseline.supportedThrough && value.atReset == nil,
                  "Invalid, old, future, and still-open hours cannot extend a supported prefix")
        }
    }

    static func longPrefixesIncludeTheirEndpoint() {
        // A complete long horizon exercises the existing 240-step downsampling limit.
        let end = now.addingTimeInterval(14 * 86_400 + 30 * 60)
        let value = forecast(history(hours: Array(0..<24), rate: { _ in 0.01 }), used: 10, reset: end)
        check(value.points.count <= 241 && value.points.last?.time == end && value.supportedThrough == end,
              "Downsampling includes the final supported endpoint")
        close(value.atReset, 13.365, "Long fully supported integration remains unchanged")
    }
}
