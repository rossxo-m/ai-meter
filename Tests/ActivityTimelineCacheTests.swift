import Foundation

/// Compare the retained production preparation with the previous uncached row algorithm.
/// Every fixture is synthetic; no provider clients, persisted histories or desktop are required.
@main enum ActivityTimelineCacheTests {
    @MainActor final class Fixture {
        let preferences: UserDefaults
        let suite = "AIMeter.ActivityTimelineCache.\(UUID().uuidString)"
        let store: ActivityStore
        let cache = ActivityTimelineCache()
        init() {
            preferences = UserDefaults(suiteName: suite)!
            store = ActivityStore(accounts: AccountCache(preferences: preferences),
                                  preferences: preferences, cacheDirectory: nil)
            store.deviceScope = "local"
        }
        func close() { preferences.removePersistentDomain(forName: suite) }
        func load(_ ledger: ActivityLedger, runs: [ActivityCoverageInterval], at now: Date) {
            store.load(local: [.claude: ledger], cursor: ActivityLedger(), at: now,
                       coverage: [.claude: ActivityCoverage(status: "partial", dailyIntervals: runs,
                                                           hourlyIntervals: runs, fineIntervals: runs)])
        }
        @discardableResult func verify(since: Date, now: Date, minutes: Int = 60,
                                       fine: Bool = false, split: ActivitySplit = .models,
                                       enabled: Set<Provider> = [.claude],
                                       calendar: Calendar = .current) -> [ActivityBarData.Day] {
            let actual = cache.rows(activity: store, enabled: enabled, since: since, now: now,
                                    minutes: minutes, split: split, fineDetail: fine, calendar: calendar)
            let expected = ActivityTimelineCacheTests.uncached(store, enabled: enabled, since: since, now: now,
                                                              minutes: minutes, fine: fine, split: split, calendar: calendar)
            precondition(actual == expected, "Cache must preserve every ID, timestamp, dictionary and known flag")
            return actual
        }
    }

    @MainActor static func uncached(_ store: ActivityStore, enabled: Set<Provider>, since: Date, now: Date,
                                    minutes: Int, fine: Bool, split: ActivitySplit,
                                    calendar: Calendar) -> [ActivityBarData.Day] {
        let start = burnBucketStart(since, minutes: minutes, calendar: calendar)
        let detail = store.timedBreakdown(enabled: enabled, since: since, bucketMinutes: minutes,
                                          split: split, fineDetail: fine)
        let coverage = store.coverage(enabled: enabled, since: start, through: now,
                                       bucketMinutes: fine ? 5 : minutes, now: now)
        var result: [ActivityBarData.Day] = []
        var cursor = start
        while cursor < now {
            let end = min(now, cursor.addingTimeInterval(Double(minutes * 60)))
            result.append(.init(id: fineKey(cursor), values: detail[cursor] ?? [:],
                                known: cursor >= since && coverage.contains(since: cursor, through: end), start: cursor))
            cursor = cursor.addingTimeInterval(Double(minutes * 60))
        }
        return result
    }

    static func sharesStorage(_ lhs: [ActivityBarData.Day], _ rhs: [ActivityBarData.Day]) -> Bool {
        lhs.withUnsafeBufferPointer { left in rhs.withUnsafeBufferPointer { right in left.baseAddress == right.baseAddress } }
    }

    @MainActor static func denseRows() {
        let f = Fixture(); defer { f.close() }
        let start = burnBucketStart(Date(timeIntervalSince1970: 1_800_000_000), minutes: 60)
        let now = start.addingTimeInterval(2159.5 * 3600)
        var ledger = ActivityLedger()
        for index in 0..<2160 {
            let key = hourKey(start.addingTimeInterval(Double(index) * 3600))
            let values = Dictionary(uniqueKeysWithValues: (0..<12).map { ("Synthetic \($0)", Int64(index + $0 + 1)) })
            ledger.hourModels[key] = values
            ledger.hours[key] = values.values.reduce(0, +)
        }
        f.load(ledger, runs: [.init(since: start, through: now.addingTimeInterval(-60))], at: now)
        let first = f.verify(since: start, now: now)
        precondition(first.count == 2160 && first.allSatisfy { $0.values.count == 12 })
        let plotCache = ActivityPlotCache()
        let plot = plotCache.model(breakdown: [:], now: now, days: 90, knownDays: [], timelineRows: first, namedSeriesLimit: nil)
        for tick in 1...20 {
            let date = now.addingTimeInterval(Double(tick))
            let rows = f.verify(since: start, now: date)
            precondition(sharesStorage(first, rows), "Unchanged ticks retain the original COW array")
            precondition(plot === plotCache.model(breakdown: [:], now: date, days: 90, knownDays: [],
                                                  timelineRows: rows, namedSeriesLimit: nil), "Rows must preserve plot preparation identity")
        }
        precondition(f.cache.constructionCount == 1 && f.cache.formattedIDCount == 2160,
                     "Clock hits must neither rebuild rows nor format per-row IDs")
        f.verify(since: start, now: start.addingTimeInterval(2160 * 3600))
        precondition(f.cache.constructionCount == 1, "An exact end boundary adds no empty row")
        f.verify(since: start, now: start.addingTimeInterval(2160 * 3600 + 0.001))
        precondition(f.cache.constructionCount == 2, "A newly started bucket invalidates geometry")
    }

    @MainActor static func clockAndCoverage() {
        let f = Fixture(); defer { f.close() }
        let start = burnBucketStart(Date(timeIntervalSince1970: 1_800_000_000), minutes: 60)
        let receipt = start.addingTimeInterval(2.5 * 3600)
        f.load(ActivityLedger(), runs: [.init(since: start, through: receipt)], at: receipt)
        let complete = f.verify(since: start, now: receipt)
        precondition(complete.allSatisfy(\.known) && complete.allSatisfy { $0.total == 0 })
        let later = f.verify(since: start, now: receipt.addingTimeInterval(1))
        precondition(later.dropLast().allSatisfy(\.known) && later.last?.known == false)
        precondition(complete.last?.known == true && f.cache.constructionCount == 1,
                     "Only the trailing flag changes; previous arrays remain immutable")
        let earlier = f.verify(since: start, now: receipt.addingTimeInterval(-1))
        precondition(earlier.allSatisfy { !$0.known }, "A clock reversal makes future evidence unusable everywhere")
        precondition(f.verify(since: start, now: receipt).allSatisfy(\.known), "Future evidence becomes usable at its endpoint")
        // Rolling starts can invalidate the leading bucket without crossing a display bucket.
        let shifted = f.verify(since: start.addingTimeInterval(1), now: receipt)
        precondition(shifted.first?.known == false && shifted.dropFirst().allSatisfy(\.known))
        precondition(f.verify(since: start, now: receipt).first?.known == true)
        let gapRuns: [ActivityCoverageInterval] = [.init(since: start, through: start.addingTimeInterval(3600)),
                                                  .init(since: start.addingTimeInterval(7200), through: receipt)]
        f.load(ActivityLedger(), runs: gapRuns, at: receipt)
        let gaps = f.verify(since: start, now: receipt)
        precondition(gaps.map(\.known) == [true, false, true], "A source correction retains an interior unknown gap")
        // A future interval suppresses *all* runs, including an otherwise complete old interval.
        f.load(ActivityLedger(), runs: gapRuns + [.init(since: receipt.addingTimeInterval(100), through: receipt.addingTimeInterval(200))], at: receipt)
        precondition(f.verify(since: start, now: receipt).allSatisfy { !$0.known })
        precondition(f.verify(since: start, now: receipt.addingTimeInterval(200)).first?.known == true)
        for offset in [-1.0, 0, 0.001, 50, 3599, 3600, 3600.001] {
            f.verify(since: start, now: start.addingTimeInterval(offset))
        }
        // A single row has one moving first/last flag and no interior coverage signature.
        f.load(ActivityLedger(), runs: [.init(since: start, through: start.addingTimeInterval(50))], at: receipt)
        precondition(f.verify(since: start, now: start.addingTimeInterval(50)).first?.known == true)
        precondition(f.verify(since: start, now: start.addingTimeInterval(51)).first?.known == false)
        precondition(f.verify(since: start, now: start.addingTimeInterval(49)).first?.known == false)
    }

    @MainActor static func trailingRanges() {
        let f = Fixture(); defer { f.close() }
        let start = burnBucketStart(Date(timeIntervalSince1970: 1_800_000_000), minutes: 60)
        var ledger = ActivityLedger()
        let end = start.addingTimeInterval(25 * 3600)
        for index in 0..<300 {
            ledger.add(start.addingTimeInterval(Double(index) * 300), model: "Synthetic", TokenCounts(input: Int64(index + 1)),
                       now: end, project: "Synthetic project")
        }
        f.load(ledger, runs: [.init(since: start, through: start.addingTimeInterval(3600))], at: end)
        for hours in [6, 24] {
            for minutes in [5, 15, 60] {
                let since = start.addingTimeInterval(300)
                let now = since.addingTimeInterval(Double(hours) * 3600)
                let first = f.verify(since: since, now: now, minutes: minutes, fine: true)
                let shifted = f.verify(since: since.addingTimeInterval(1), now: now.addingTimeInterval(1), minutes: minutes, fine: true)
                precondition(first.reduce(0) { $0 + $1.total } != shifted.reduce(0) { $0 + $1.total },
                             "Moving past an exact five-minute source cutoff changes retained detail")
                for offset in [2.0, 299, 300, 301, 899, 900, -1] {
                    f.verify(since: since.addingTimeInterval(offset), now: now.addingTimeInterval(offset), minutes: minutes, fine: true)
                }
            }
        }
    }

    @MainActor static func invalidation() {
        let f = Fixture(); defer { f.close() }
        let start = burnBucketStart(Date(timeIntervalSince1970: 1_800_000_000), minutes: 60)
        let now = start.addingTimeInterval(7200)
        var ledger = ActivityLedger()
        ledger.add(start, model: "Synthetic", TokenCounts(input: 9), now: now, project: "Synthetic project")
        let runs = [ActivityCoverageInterval(since: start, through: now)]
        f.load(ledger, runs: runs, at: now)
        f.verify(since: start, now: now)
        func changed(_ mutate: () -> Void) {
            let generation = f.store.preparationRevision, builds = f.cache.constructionCount
            mutate()
            precondition(f.store.preparationRevision != generation, "Every published source/scope mutation invalidates preparation")
            f.verify(since: start, now: now)
            precondition(f.cache.constructionCount == builds + 1)
        }
        changed { f.store.scope = .codex }
        changed { f.store.scope = nil }
        changed { f.store.codexAccount = "synthetic@example.test" }
        changed { f.store.codexAccount = nil }
        changed { f.store.deviceScope = "all" }
        changed { f.store.syncProblems = ["Synthetic missing source"] }
        changed { f.store.syncProblems = [] }
        let peer = PeerDevice(id: "synthetic-peer", name: "Synthetic", platform: "test", generatedAt: now, fetchedAt: now,
                              ledgers: [.claude: ledger], coverage: [.claude: ActivityCoverage(status: "complete", hourly: runs[0])])
        changed { f.store.peers = [peer] }
        changed { f.store.deviceScope = "peer:synthetic-peer" }
        changed { f.store.peers = [] }
        changed { f.store.deviceScope = "local" }
        changed { f.store.rangeDays = 90 }
        changed {
            var usage = CodexTokenUsage(); usage.daily = [dayKey(now): 11]
            f.store.accounts.recordTokenUsage(usage, account: "synthetic@example.test", at: now)
        }
        changed {
            ledger.hours[hourKey(start)] = 99
            f.load(ledger, runs: runs, at: now)
        }
        for split in ActivitySplit.allCases { f.verify(since: start, now: now, split: split) }
        let providerSelections: [Set<Provider>] = [[], [.claude], [.codex], [.claude, .codex]]
        for providers in providerSelections {
            f.verify(since: start, now: now, enabled: providers)
        }
        for minutes in [5, 15, 60] { f.verify(since: start, now: now, minutes: minutes) }
        for zone in ["UTC", "America/New_York", "Australia/Lord_Howe", "Asia/Kathmandu"] {
            var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(identifier: zone)!
            for components in [DateComponents(year: 2026, month: 3, day: 8), DateComponents(year: 2026, month: 11, day: 1)] {
                let day = calendar.date(from: components)!
                for offset in [-1.0, 0, 1, 86400] {
                    let date = day.addingTimeInterval(offset)
                    let since = calendar.startOfDay(for: daysAgo(89, from: date, calendar: calendar))
                    f.verify(since: since, now: date, calendar: calendar)
                }
            }
        }
        let second = Fixture(); defer { second.close() }
        second.load(ActivityLedger(), runs: runs, at: now)
        let other = f.cache.rows(activity: second.store, enabled: [.claude], since: start, now: now,
                                 minutes: 60, split: .models, fineDetail: false)
        precondition(other.allSatisfy { $0.values.isEmpty }, "Replacing the store cannot reuse the previous store's rows")
    }

    @MainActor static func main() {
        denseRows()
        clockAndCoverage()
        trailingRanges()
        invalidation()
        print("Activity timeline cache tests passed: exact rows, COW reuse, plot identity and clock/source invalidation.")
    }
}
