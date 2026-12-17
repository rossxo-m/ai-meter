import Foundation

extension ForecastAuditTests {
    @MainActor static func capacityCoverageJoinChecks() throws {
        typealias Hour = BurnHistory.CadenceHour
        let starts = [49, 25, 1].map { now.addingTimeInterval(-Double($0) * 3_600) }
        let active = starts.map { Hour(start: $0, points: 2, coveredSeconds: 3_600) }
        let coarse = starts.map { Hour(start: $0, points: 0.5, coveredSeconds: 3_600) }
        try checkCapacityArchive(active: active, coarse: coarse, observed: 3)

        let duplicated = active + [Hour(start: starts[0], points: 1, coveredSeconds: 1_800)]
        let duplicateCoarse = coarse + [Hour(start: starts[0], points: 0.25, coveredSeconds: 1_800)]
        try checkCapacityArchive(active: duplicated, coarse: duplicateCoarse, observed: 3.5)
        try checkCapacityArchive(active: Array(duplicated.reversed()),
                                 coarse: Array(duplicateCoarse.reversed()), observed: 3.5)

        var shortCoarse = coarse
        shortCoarse[0].coveredSeconds = 1_800
        try checkCapacityArchive(active: active, coarse: shortCoarse, observed: nil)
        try checkCapacityArchive(active: active, coarse: Array(coarse.dropLast()), observed: nil)
        var differentHour = coarse
        differentHour[0] = Hour(start: starts[0].addingTimeInterval(3_600), points: 0.5, coveredSeconds: 3_600)
        try checkCapacityArchive(active: active, coarse: differentHour, observed: nil)

        // The exact 35-day boundary is excluded, leaving 839 completed active hours.
        let retainedStarts = (1...840).map { now.addingTimeInterval(-Double($0) * 3_600) }
        try checkCapacityArchive(
            active: retainedStarts.map { Hour(start: $0, points: 2, coveredSeconds: 3_600) },
            coarse: retainedStarts.map { Hour(start: $0, points: 0.5, coveredSeconds: 3_600) }, observed: 839)
    }

    @MainActor private static func checkCapacityArchive(active: [BurnHistory.CadenceHour],
                                                        coarse: [BurnHistory.CadenceHour], observed: Double?) throws {
        let current = report([
            entry("main/session", used: 20, minutes: 300, reset: now.addingTimeInterval(5 * 3_600)),
            entry("main/week", used: 98, reset: now.addingTimeInterval(24 * 3_600))
        ])
        let identity = CachedAccount.identity(email: current.account!, accountType: current.accountType,
                                              workspace: current.workspace)
        let archive = ["account-v2/claude/\(identity)/4:team": [
            "main/session/minutes:300": active, "main/week/minutes:10080": coarse
        ]]
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("capacity-join-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let cadenceURL = directory.appendingPathComponent("burn-cadence.plist")
        try PropertyListEncoder().encode(archive).write(to: cadenceURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cadenceURL.path)
        let history = BurnHistory(url: directory.appendingPathComponent("burn-history.plist"), now: now)
        check(history.samples.isEmpty && history.cadence == archive, "Synthetic archive must load unchanged")
        let capacity = history.workCapacity(.claude, report: current, updatedAt: now, now: now)
        guard let observed else {
            check(capacity == nil, "Missing or inadequately covered hours must remain unknown")
            return
        }
        check(capacity != nil, "Complete retained coverage must produce a capacity estimate")
        check(abs(capacity!.hours - 4) < 1e-9, "All windows preserve their own observed rates")
        check(abs(capacity!.observedHours - observed) < 1e-9, "Duplicate and boundary hours retain their exact observed total")
        check(capacity!.through == now.addingTimeInterval(5 * 3_600), "Earliest reset still bounds modeled work")
    }
}
