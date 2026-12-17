#if DEBUG
import SwiftUI

/// DEBUG-only review mode: the production RootView backed by an isolated store and synthetic readings.
/// It never reads the Keychain, never touches the production cache or preferences, and never uses the network.
enum DemoMode: Equatable {
    case populated, empty

    /// `--demo` / `AI_METER_DEMO=1` seeds three synthetic devices; `--demo-empty` / `AI_METER_DEMO=empty`
    /// starts unpaired with a synthetic Connect flow.
    static func requested(arguments: [String] = ProcessInfo.processInfo.arguments,
                          environment: [String: String] = ProcessInfo.processInfo.environment) -> DemoMode? {
        if arguments.contains("--demo-empty") || environment["AI_METER_DEMO"] == "empty" { return .empty }
        if arguments.contains("--demo") || environment["AI_METER_DEMO"] == "1" { return .populated }
        return nil
    }
}

/// In-memory stand-in for the Keychain sync token.
final class DemoSecret {
    var token: String?
    init(token: String?) { self.token = token }
}

enum DemoData {
    /// Synthetic 64-hex token accepted by the demo transport; it authorizes nothing real.
    static let token = String(repeating: "d", count: 64)
    static let mac = "studio-mac.demo-tailnet.ts.net"
    static let pc = "workstation-pc.demo-tailnet.ts.net"
    static let laptop = "travel-laptop.demo-tailnet.ts.net"
    static let suite = "AIMeterPhone.demo"
    static let laptopAge: TimeInterval = 3 * 3_600

    @MainActor
    static func makeStore(_ mode: DemoMode, anchor: Date = Date(), suite: String = suite,
                          directory: URL = FileManager.default.temporaryDirectory
                              .appendingPathComponent("AIMeterDemo", isDirectory: true),
                          latency: Duration = .milliseconds(700),
                          clock: @escaping () -> Date = { Date() }) -> PeerStore {
        // Each launch starts from the same synthetic state.
        let preferences = UserDefaults(suiteName: suite)!
        preferences.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
        let cache = directory.appendingPathComponent("last-readings.json")
        let secret = DemoSecret(token: mode == .populated ? token : nil)
        if mode == .populated {
            let peers = seededPeers(anchor: anchor)
            // A failed seed leaves the store visibly empty rather than half-populated.
            if (try? PeerCache.write(JSONEncoder().encode(peers), to: cache)) != nil {
                preferences.set(peers.map(\.host), forKey: "ai-meter-phone-peers")
            }
        }
        return PeerStore(preferences: preferences, cacheURL: cache,
                         fetchSnapshot: { host, token in
                             try await Task.sleep(for: latency)
                             return try snapshot(host: host, token: token, anchor: anchor, readAt: clock())
                         },
                         readToken: { secret.token }, saveToken: { secret.token = $0 },
                         deleteToken: { secret.token = nil }, clock: clock)
    }

    /// Synthetic transport: the Mac and PC answer, the laptop is offline, and any other token is rejected.
    static func snapshot(host: String, token: String, anchor: Date, readAt: Date) throws -> MeterSnapshot {
        guard token == self.token else { throw PeerFailure.unauthorized }
        switch host {
        case mac: return macSnapshot(anchor: anchor, readAt: readAt)
        case pc: return pcSnapshot(anchor: anchor, readAt: readAt)
        default: throw PeerFailure.unavailable
        }
    }

    static func seededPeers(anchor: Date) -> [SavedPeer] {
        let laptopRead = anchor.addingTimeInterval(-laptopAge)
        return [SavedPeer(host: mac, fetchedAt: anchor, snapshot: macSnapshot(anchor: anchor, readAt: anchor)),
                SavedPeer(host: pc, fetchedAt: anchor, snapshot: pcSnapshot(anchor: anchor, readAt: anchor)),
                SavedPeer(host: laptop, fetchedAt: laptopRead, snapshot: laptopSnapshot(anchor: anchor))]
    }

    // MARK: Devices

    static func macSnapshot(anchor: Date, readAt: Date) -> MeterSnapshot {
        let read = iso(readAt)
        let calendar = recordingCalendar()
        let codex = [window("codex/5h", "5 hours", used: 38, minutes: 300, in: 2 * 3_600 + 600, anchor),
                     window("codex/week", "Week", used: 61, minutes: 10_080, in: 3 * 86_400 + 4 * 3_600, anchor)]
        let codexCapacity = capacity(1.8, "ready", observed: 12, days: 5, until: 2 * 3_600 + 600, anchor)
        let north = [window("claude/5h", "5 hours", used: 30, minutes: 300, in: 3 * 3_600 + 1_200, anchor),
                     window("claude/week", "Week", used: 45, minutes: 10_080, in: 4 * 86_400, anchor),
                     window("claude/fable-week", "Fable · Week", used: 88, minutes: 10_080, in: 4 * 86_400, anchor)]
        let northCapacity = capacity(2.5, "ready", observed: 9, days: 4, until: 3 * 3_600 + 1_200, anchor)
        let south = [window("claude/5h", "5 hours", used: 100, minutes: 300, in: 3_600 + 1_200, anchor),
                     window("claude/week", "Week", used: 72, minutes: 10_080, in: 4 * 86_400, anchor)]
        let southCapacity = capacity(0, "ready", observed: 6, days: 3, until: 3_600 + 1_200, anchor)
        return MeterSnapshot(
            schema: "ai-meter.snapshot/1", generatedAt: read,
            device: .init(id: "demo-mac", name: "Demo Studio Mac", platform: "macos"),
            providers: [
                provider("codex", read, account: "dev@example.com", plan: "Pro", type: "personal", workspace: nil,
                         windows: codex, capacity: codexCapacity),
                provider("claude", read, account: "artist@example.com", plan: "Team", type: "team",
                         workspace: "North Studio", windows: north, capacity: northCapacity, organization: "demo-north"),
                provider("cursor", read, account: nil, plan: "Pro", type: nil, workspace: nil,
                         windows: [window("cursor/billing", "Billing cycle", used: 42, minutes: 43_200, in: nil, anchor)],
                         capacity: nil),
            ],
            codexAccounts: [account("dev@example.com", "Pro", "personal", nil, read, codex, codexCapacity)],
            claudeAccounts: [
                account("artist@example.com", "Team", "team", "North Studio", read, north, northCapacity, organization: "demo-north"),
                account("artist@example.com", "Team", "team", "South Studio · Night Shift Review Workspace",
                        read, south, southCapacity, organization: "demo-south"),
            ],
            activity: activity(anchor: anchor, readAt: readAt, calendar: calendar, days: 90, seed: 1,
                               providers: ["codex": codexModels, "claude": claudeModels],
                               coverage: ["codex": complete(anchor, readAt, calendar: calendar), "claude": complete(anchor, readAt, calendar: calendar)]))
    }

    static func pcSnapshot(anchor: Date, readAt: Date) -> MeterSnapshot {
        let read = iso(readAt)
        let calendar = recordingCalendar()
        let codex = [window("codex/5h", "5 hours", used: 97, minutes: 300, in: 44 * 60, anchor),
                     window("codex/week", "Week", used: 100, minutes: 10_080, in: 86_400 + 6 * 3_600, anchor)]
        let codexCapacity = capacity(0.4, "early", observed: 3.5, days: 2, until: 44 * 60, anchor)
        let personal = [window("claude/5h", "5 hours", used: 12, minutes: 300, in: 4 * 3_600 + 300, anchor),
                        window("claude/week", "Week", used: 20, minutes: 10_080, in: nil, anchor),
                        window("claude/opus-week", "Opus · Week", used: nil, minutes: 10_080, in: 5 * 86_400, anchor)]
        let since = calendar.date(byAdding: .day, value: -20, to: calendar.startOfDay(for: anchor))!
        let rotated = "Logs before \(since.formatted(date: .abbreviated, time: .omitted)) were rotated"
        // An older relay of the Mac's account must not outrank the Mac's direct reading.
        let relayed = MeterSnapshot.SavedAccount(email: "artist@example.com", device: "Demo Studio Mac", plan: "Team",
                                                 accountType: "team", workspace: "North Studio",
                                                 updatedAt: iso(anchor.addingTimeInterval(-40 * 60)),
                                                 windows: [], workCapacity: nil,
                                                 accountUuid: "demo-artist@example.com", organizationUuid: "demo-north")
        return MeterSnapshot(
            schema: "ai-meter.snapshot/1", generatedAt: read,
            device: .init(id: "demo-pc", name: "Demo Workstation PC", platform: "windows"),
            providers: [
                provider("codex", read, account: "studio@example.com", plan: "Plus", type: "personal", workspace: nil,
                         windows: codex, capacity: codexCapacity),
                provider("claude", read, account: "personal@example.com", plan: "Max", type: "personal",
                         workspace: nil, windows: personal, capacity: nil, organization: "demo-personal"),
            ],
            codexAccounts: [account("studio@example.com", "Plus", "personal", nil, read, codex, codexCapacity)],
            claudeAccounts: [account("personal@example.com", "Max", "personal", nil, read, personal, nil, organization: "demo-personal"), relayed],
            activity: activity(anchor: anchor, readAt: readAt, calendar: calendar, days: 21, seed: 2,
                               providers: ["codex": codexModels, "claude": claudeModels],
                               coverage: ["codex": .init(status: "partial", reason: rotated, daily: interval(since, readAt),
                                                         hourly: nil, fine: nil),
                                          "claude": .init(status: "complete", reason: nil, daily: interval(since, readAt),
                                                          hourly: nil, fine: nil)]))
    }

    /// Offline for three hours with a sign-in error; its last reading includes an already-passed reset.
    static func laptopSnapshot(anchor: Date) -> MeterSnapshot {
        let readAt = anchor.addingTimeInterval(-laptopAge)
        let read = iso(readAt)
        let calendar = recordingCalendar()
        let windows = [window("claude/5h", "5 hours", used: 55, minutes: 300, in: -3_600, anchor),
                       window("claude/week", "Week", used: 40, minutes: 10_080, in: 2 * 86_400, anchor)]
        var reading = provider("claude", read, account: "contractor@example.net", plan: "Pro", type: "personal",
                               workspace: nil, windows: windows, capacity: nil, status: "error", organization: "demo-contractor")
        reading.error = "Claude sign-in expired on this device"
        var saved = account("contractor@example.net", "Pro", "personal", nil, read, windows, nil, organization: "demo-contractor")
        saved.sourceUnavailable = true
        return MeterSnapshot(
            schema: "ai-meter.snapshot/1", generatedAt: read,
            device: .init(id: "demo-laptop", name: "Demo Travel Laptop", platform: "macos"),
            providers: [reading], codexAccounts: [], claudeAccounts: [saved],
            activity: activity(anchor: readAt, readAt: readAt, calendar: calendar, days: 14, seed: 3, providers: ["claude": claudeModels],
                               coverage: ["claude": complete(readAt, readAt, calendar: calendar)]))
    }

    // MARK: Builders

    private static let codexModels = ["gpt-5.5-codex": 1.0, "gpt-5.5-codex-mini": 0.35]
    private static let claudeModels = ["claude-opus-5-5": 1.0, "claude-sonnet-5-5": 0.6, "claude-haiku-5-5": 0.15]
    private static let projects = ["ai-meter": 0.42, "studio-site": 0.24, "notes": 0.06,
                                   "client-portal-migration-with-a-very-long-folder-name": 0.18, "scratch": 0.1]

    private static func iso(_ date: Date) -> String { ISO8601DateFormatter().string(from: date) }

    private static func window(_ id: String, _ label: String, used: Double?, minutes: Int?, in offset: TimeInterval?,
                               _ anchor: Date) -> MeterSnapshot.LimitWindow {
        .init(id: id, label: label, usedPercent: used, durationMinutes: minutes,
              resetsAt: offset.map { iso(anchor.addingTimeInterval($0)) })
    }

    private static func capacity(_ hours: Double, _ quality: String, observed: Double, days: Int,
                                 until offset: TimeInterval, _ anchor: Date) -> MeterSnapshot.WorkCapacity {
        .init(hours: hours, quality: quality, observedHours: observed, observedDays: days,
              through: iso(anchor.addingTimeInterval(offset)))
    }

    private static func provider(_ id: String, _ read: String, account: String?, plan: String?, type: String?,
                                 workspace: String?, windows: [MeterSnapshot.LimitWindow],
                                 capacity: MeterSnapshot.WorkCapacity?, status: String = "ok",
                                 organization: String? = nil) -> MeterSnapshot.ProviderReading {
        .init(provider: id, status: status, updatedAt: read, plan: plan, account: account, accountType: type,
              workspace: workspace, windows: windows, runway: nil, workCapacity: capacity,
              accountUuid: organization.flatMap { _ in account.map { "demo-" + $0 } }, organizationUuid: organization)
    }

    private static func account(_ email: String, _ plan: String, _ type: String, _ workspace: String?, _ read: String,
                                _ windows: [MeterSnapshot.LimitWindow],
                                _ capacity: MeterSnapshot.WorkCapacity?, organization: String? = nil) -> MeterSnapshot.SavedAccount {
        .init(email: email, device: nil, plan: plan, accountType: type, workspace: workspace, updatedAt: read,
              windows: windows, workCapacity: capacity, sourceUnavailable: false,
              accountUuid: organization.map { _ in "demo-" + email }, organizationUuid: organization)
    }

    private static func interval(_ since: Date, _ through: Date) -> MeterSnapshot.CoverageInterval {
        .init(since: iso(since), through: iso(through))
    }

    private static func recordingCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar
    }

    private static func complete(_ anchor: Date, _ readAt: Date, calendar: Calendar) -> MeterSnapshot.DeviceCoverage {
        let since = calendar.date(byAdding: .day, value: -120, to: calendar.startOfDay(for: anchor))!
        return .init(status: "complete", reason: nil, daily: interval(since, readAt), hourly: nil, fine: nil)
    }

    /// Owned synthetic observations capture one Gregorian timezone for labels and bounds.
    /// Every seventh-ish day is omitted deliberately and certified idle by scan coverage.
    private static func activity(anchor: Date, readAt: Date, calendar: Calendar, days: Int, seed: Int,
                                 providers: [String: [String: Double]],
                                 coverage: [String: MeterSnapshot.DeviceCoverage]) -> MeterSnapshot.Activity {
        let today = calendar.startOfDay(for: anchor)
        let context = MeterSnapshot.DayContext(timeZone: calendar.timeZone.identifier, reconstruction: false)
        var histories: [String: MeterSnapshot.DayHistory] = [:]
        for (provider, models) in providers {
            var counts: [String: [String: MeterSnapshot.RetainedCounts]] = [:]
            var folders: [String: [String: Int64]] = [:]
            var buckets: [String: MeterSnapshot.DayBucket] = [:]
            for offset in 0..<days where (offset + seed * 3) % 9 != 4 {
                guard let date = calendar.date(byAdding: .day, value: -offset, to: today),
                      let interval = calendar.dateInterval(of: .day, for: date) else { continue }
                let parts = calendar.dateComponents([.year, .month, .day], from: interval.start)
                let label = String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
                let retained = syntheticCounts(provider: provider, models: models, offset: offset, seed: seed)
                let total = retained.values.reduce(Int64(0)) { $0 + $1.input + $1.output + $1.cacheRead + $1.cacheWrite }
                let names = syntheticProjects(total: total)
                let bucket = MeterSnapshot.DayBucket(context: context, label: label,
                    start: interval.start.timeIntervalSince1970, end: interval.end.timeIntervalSince1970,
                    models: retained, projects: names)
                counts[label] = retained
                folders[label] = names
                buckets[bucket.id] = bucket
            }
            histories[provider] = .init(syntheticDays: counts, projects: folders, buckets: buckets)
        }
        return .init(device: [:], deviceCoverage: nil, deviceProjects: [:], dayHistoryVersion: 1,
                     deviceDayHistory: histories, deviceDayCoverage: coverage)
    }

    private static func syntheticCounts(provider: String, models: [String: Double], offset: Int,
                                        seed: Int) -> [String: MeterSnapshot.RetainedCounts] {
        let wave = 1 + 0.55 * sin(Double(offset * (seed + 2)) * 0.61) + (offset % 7 < 5 ? 0.35 : -0.25)
        let base = (provider == "claude" ? 3_400_000.0 : 2_100_000.0) * Double(seed == 1 ? 1 : 0.55) * max(0.1, wave)
        return models.mapValues { share in
            let total = Int64(base * share)
            return .init(input: total / 5, output: total / 20, cacheRead: total * 7 / 10,
                         cacheWrite: total / 20, requests: 0, cents: 0)
        }
    }

    /// Allocate the rounding remainder so model and project totals conserve the same counts.
    private static func syntheticProjects(total: Int64) -> [String: Int64] {
        let names = projects.keys.sorted()
        var remaining = total
        var values: [String: Int64] = [:]
        for (index, name) in names.enumerated() {
            let count = index == names.count - 1 ? remaining : Int64(Double(total) * projects[name]!)
            values[name] = count
            remaining -= count
        }
        return values
    }
}

private extension MeterSnapshot.DayHistory {
    init(syntheticDays: [String: [String: MeterSnapshot.RetainedCounts]], projects: [String: [String: Int64]],
         buckets: [String: MeterSnapshot.DayBucket]) {
        daySchema = 1
        legacyDayLabels = []
        days = syntheticDays
        self.projects = projects
        dailyTotalsOnly = [:]
        dayBuckets = buckets
        unresolvedDays = [:]
        unresolvedProjects = [:]
        unresolvedTotals = [:]
        overlappingDayBuckets = nil
        overlappingLegacyDays = nil
        overlappingLegacyProjects = nil
        overlappingLegacyTotals = nil
        priorPublisherDays = nil
        priorPublisherProjects = nil
        priorPublisherTotals = nil
    }
}

/// Wraps the unmodified RootView with an unmistakable synthetic-data label and isolated view preferences.
struct DemoRoot: View {
    let store: PeerStore
    let mode: DemoMode

    var body: some View {
        // Stacked above the TabView so it can never cover toolbar controls.
        VStack(spacing: 4) {
            Label(mode == .populated ? "Demo data · synthetic readings" : "Demo data · synthetic pairing",
                  systemImage: "theatermasks")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 10).padding(.vertical, 3)
                .background(Color.purple, in: Capsule())
                .accessibilityLabel("Demo data. These readings are synthetic.")
            RootView(store: store)
        }
        .background(Palette.background)
        .defaultAppStorage(UserDefaults(suiteName: DemoData.suite)!)
    }
}
#endif
