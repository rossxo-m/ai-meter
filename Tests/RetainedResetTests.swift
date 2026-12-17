import Foundation

@main enum RetainedResetTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static func entry(_ id: String, used: Double?, minutes: Int?, reset: Double?, bucket: String = "main") -> UsageEntry {
        .init(id: id, bucketId: bucket, bucketName: bucket,
              window: .init(usedPercent: used, windowDurationMins: minutes, resetsAt: reset))
    }
    static func reading(_ window: RateLimitWindow, observedAt: Date? = now, healthy: Bool = true, clock: Date = now) -> RetainedResetPresentation {
        .init(window: window, observedAt: observedAt, sourceHealthy: healthy, now: clock)
    }
    static func main() throws {
        let five = entry("five", used: 65, minutes: 300, reset: now.addingTimeInterval(3_600).timeIntervalSince1970)
        let week = entry("week", used: 20, minutes: 10_080, reset: now.addingTimeInterval(86_400).timeIntervalSince1970)
        let model = entry("model", used: 75, minutes: 10_080, reset: now.addingTimeInterval(7_200).timeIntervalSince1970, bucket: "Synthetic model")
        let account = CachedAccount(email: "saved@example.test", plan: "Synthetic plan", entries: [five, week, model],
                                    availableResetCount: nil, updatedAt: now.addingTimeInterval(-3_600))
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let original = try encoder.encode(account)
        let future = reading(five.window, observedAt: account.updatedAt)
        precondition(future.state == .scheduled && future.status == "Resets in 1 h 0 min" && future.reportedDate != nil,
                     "Saved reset countdown and exact reported calendar date remain available without signing in")
        precondition(future.amount == "35% left at last read" && future.evidence.hasPrefix("Out of date"))
        let passed = reading(five.window, observedAt: account.updatedAt, clock: now.addingTimeInterval(3_601))
        precondition(passed.state == .unconfirmed && passed.status.contains("awaiting read") && passed.amount == "Unknown now · 35% left at last read")
        precondition(passed.reportedDate == future.reportedDate && account.windows(now: now.addingTimeInterval(3_601))[0].used == nil,
                     "Passed reset preserves the reported calendar date and never revives observed current quota")
        for healthy in [false, true] {
            let retained = reading(five.window, observedAt: account.updatedAt, healthy: healthy)
            precondition(retained.reportedDate == future.reportedDate && retained.status == future.status)
        }
        let failure = reading(five.window, healthy: false)
        precondition(failure.evidence.hasPrefix("Read unavailable") && failure.amount == "35% left at last read")
        let futureRead = reading(five.window, observedAt: now.addingTimeInterval(60))
        precondition(futureRead.evidence == "Read time unverified" && futureRead.amount == "35% left at last read")
        precondition(reading(five.window, observedAt: nil).evidence == "No successful read")
        let missing = reading(.init(usedPercent: 40, windowDurationMins: 300, resetsAt: nil))
        precondition(missing.state == .unavailable && missing.reportedDate == nil && missing.status == "Reset time unavailable")
        let unused = reading(.init(usedPercent: 0, windowDurationMins: 300, resetsAt: nil), healthy: false)
        precondition(unused.state == .notStarted && unused.status == "Not started at last read",
                     "A legitimately unused unstarted window stays distinct from a missing reset on a used window")
        for duration in [nil, 0, -300] as [Int?] {
            let untimed = reading(.init(usedPercent: 0, windowDurationMins: duration, resetsAt: nil), healthy: false)
            precondition(untimed.state == .unavailable && untimed.amount == "100% left at last read",
                         "Unknown or invalid allowance duration cannot imply a not-started timed window")
        }
        for resetTime in [nil, "not-a-timestamp"] as [String?] {
            var quota: [String: Any] = ["remainingFraction": 1]
            if let resetTime { quota["resetTime"] = resetTime }
            let data = try JSONSerialization.data(withJSONObject: ["userStatus": [
                "email": "full-allowance@example.test",
                "models": [["label": "Synthetic full allowance", "quotaInfo": quota]]]])
            let report = try AntigravityUsage.report(from: data)
            let window = report.entries[0].window
            let fullModel = reading(window, observedAt: now.addingTimeInterval(-3_600), healthy: false)
            precondition(window.usedPercent == 0 && window.windowDurationMins == nil && window.resetsAt == nil)
            precondition(fullModel.state == .unavailable && fullModel.status == "Reset time unavailable" &&
                         fullModel.reportedDate == nil && fullModel.amount == "100% left at last read" && fullModel.reportedUsed == 0,
                         "An actual Antigravity full model allowance without a valid reset keeps known quota and unavailable timing")
            precondition(resetSummary(window, now: now) == "Reset time unavailable")
        }
        precondition(resetSummary(.init(usedPercent: 0, windowDurationMins: 300, resetsAt: nil), now: now) == "Not started")
        for invalid in [Double.nan, .infinity, -.infinity] {
            precondition(reading(.init(usedPercent: 40, windowDurationMins: 300, resetsAt: invalid)).state == .unavailable)
            let invalidUnused = RetainedResetPresentation(usedPercent: 0, resetsAt: invalid, windowDurationMins: 300, observedAt: now,
                                                          sourceHealthy: true, now: now)
            precondition(invalidUnused.state == .unavailable && invalidUnused.reportedDate == nil &&
                         invalidUnused.status == "Reset time unavailable",
                         "An invalid reported reset is unavailable even for zero used; it never means not started")
            precondition(RetainedResetPresentation.calendarLabel(invalid) == nil)
            precondition(RetainedResetPresentation.countdown(invalid, now: now) == "Reset time unavailable")
        }
        for invalidUsage in [Double.nan, .infinity, -.infinity, -1, 101, Double.greatestFiniteMagnitude] {
            let invalid = RetainedResetPresentation(usedPercent: invalidUsage, resetsAt: five.window.resetsAt, windowDurationMins: 300,
                                                    observedAt: now, sourceHealthy: true, now: now)
            precondition(invalid.reportedUsed == nil && !invalid.currentUsageKnown && invalid.amount == "Usage unknown",
                         "Invalid percentages never enter usage-bar geometry or a percentage integer conversion")
        }
        let zero = RetainedResetPresentation(usedPercent: 0, resetsAt: five.window.resetsAt, windowDurationMins: 300, observedAt: now,
                                             sourceHealthy: true, now: now)
        precondition(zero.reportedUsed == 0 && zero.currentUsageKnown && zero.amount == "100% left")
        precondition(RetainedResetPresentation.countdown(Double.greatestFiniteMagnitude, now: now) == "Reset time unavailable")
        let independent = account.entries.map { reading($0.window, observedAt: account.updatedAt) }
        precondition(independent.map(\.status) == ["Resets in 1 h 0 min", "Resets in 1 d 0 h", "Resets in 2 h 0 min"])
        precondition(Set(independent.compactMap(\.reportedDate)).count == 3,
                     "Each main window and model allowance retains its own exact reset")
        let deadline = RetainedResetDeadlineSummary(entries: [week, five, model], modelOnly: false, now: now)
        precondition(deadline.reportedDate == future.reportedDate && deadline.status.hasPrefix("Next reported main reset in 1 h"))
        let afterFive = RetainedResetDeadlineSummary(entries: [week, five, model], modelOnly: false, now: now.addingTimeInterval(3_601))
        precondition(afterFive.unconfirmedCount == 1 && afterFive.reportedDate == reading(model.window).reportedDate,
                     "A past reset stays unconfirmed while the next independent reported deadline remains visible")
        let modelDeadline = RetainedResetDeadlineSummary(entries: [model], modelOnly: true, now: now)
        precondition(modelDeadline.status.hasPrefix("Next reported model reset"), "Model-only timing never claims an account reset")
        let allPassed = RetainedResetDeadlineSummary(entries: [five], modelOnly: false, now: now.addingTimeInterval(3_601))
        precondition(allPassed.status == "Reported main resets unconfirmed" && allPassed.reportedDate == future.reportedDate)
        let noDates = RetainedResetDeadlineSummary(entries: [], modelOnly: true, now: now)
        precondition(noDates.status == "Reset times unavailable" && noDates.reportedDate == nil)
        let duplicated = RetainedResetDeadlines(entries: [five, five, week])
        precondition(duplicated.dates.count == 3 && duplicated.passedCount(at: now.addingTimeInterval(3_601)) == 2,
                     "Duplicate window deadlines retain their individual unconfirmed counts")
        let many = (1...400).map { index in
            entry("model/\(index)", used: 25, minutes: nil, reset: now.addingTimeInterval(Double(index) * 60).timeIntervalSince1970, bucket: "model")
        }
        let prepared = RetainedResetDeadlines(entries: Array(many.reversed()))
        let baselineRequests = RetainedResetFormattingProbe.requests
        for minute in 0...400 {
            let clock = now.addingTimeInterval(Double(minute) * 60)
            let summary = RetainedResetDeadlineSummary(deadlines: prepared, modelOnly: true, now: clock)
            precondition(summary.unconfirmedCount == minute)
            let expected = min(minute + 1, 400)
            precondition(summary.reportedDate == RetainedResetPresentation.calendarLabel(now.addingTimeInterval(Double(expected) * 60).timeIntervalSince1970))
        }
        precondition(RetainedResetFormattingProbe.requests - baselineRequests == 802,
                     "Each tick formats the selected date once, plus the independent expected label; it never revalidates 400 entries")
        let invalidDeadlines = RetainedResetDeadlines(entries: [entry("missing", used: nil, minutes: nil, reset: nil),
            entry("invalid", used: nil, minutes: nil, reset: .nan), entry("infinite", used: nil, minutes: nil, reset: .infinity)])
        precondition(invalidDeadlines.dates.isEmpty)
        let ticked = reading(five.window, observedAt: account.updatedAt, clock: now.addingTimeInterval(61))
        precondition(ticked.status == "Resets in 59 min" && ticked.reportedDate == future.reportedDate)
        let afterTicks = try encoder.encode(account)
        precondition(afterTicks == original, "Clock presentation must never mutate quota, reset, or read time")
        print("Retained resets: future/passed/missing/invalid/unstarted, stale/source failure/future read, independent main/model deadlines and read-only ticking passed.")
    }
}
