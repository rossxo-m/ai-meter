import Combine
import Foundation

struct GuidanceTip: Equatable, Identifiable {
    let id: String
    let title: String
    let suggestion: String
    let evidence: String
    let tradeoff: String
}

/// Tips use an explicit work type, qualified routing seats, and optional aggregate token metadata only.
enum GuidanceEngine {
    static func suggest(work: WorkType, pick: Recommendation?, counts: TokenCounts?,
                        historyLabel: String) -> GuidanceTip? {
        if [.coding, .agentic, .frontend_ui].contains(work), let counts, counts.total >= 1_000_000 {
            let share = Double(counts.cacheRead) / Double(counts.total)
            if share >= 0.5 {
                let percent = Int((share * 100).rounded())
                return GuidanceTip(id: "cache-\(work.rawValue)-\(historyLabel)", title: "Reuse stable context",
                    suggestion: "For repeated \(work.title.lowercased()) tasks, reuse reference material when your tool supports caching.",
                    evidence: "Over the last 7 days, \(percent)% of \(tokenAmount(counts.total)) recorded tokens from \(historyLabel) were cache reads. This is token mix, not a savings estimate.",
                    tradeoff: "Start fresh when the task changes or the retained context is stale. No prompt text was read.")
            }
        }
        guard let pick, pick.seat.remaining.isFinite, pick.score.isFinite else { return nil }
        let switchNote = pick.seat.live ? "" : pick.seat.ownerLabel.map { " Switch to the saved login for \($0)." }
            ?? " It requires switching to that saved login."
        let reading = pick.seat.stale
            ? "at the last successful reading, which is stale. Refresh before relying on this headroom"
            : "at the latest fresh reading"
        return GuidanceTip(id: "route-\(work.rawValue)-\(pick.model)-\(pick.seat.provider.rawValue)",
            title: "A seat for \(work.title.lowercased())",
            suggestion: "Consider \(pick.display) for the next \(work.title.lowercased()) task.\(switchNote)",
            evidence: "It ranks highest for this selected work type in the installed capability table (score \(Int(pick.score.rounded()))/100) and had \(Int(pick.seat.remaining.rounded()))% limit headroom \(reading).",
            tradeoff: "The score is a broad work-type guide; tool access, task details, and login changes can matter more. No prompt text was read.")
    }
}

@MainActor
final class GuidanceSettings: ObservableObject {
    @Published var enabled: Bool {
        didSet { preferences.set(enabled, forKey: "guidanceEnabled") }
    }
    @Published var useHistory: Bool {
        didSet { preferences.set(useHistory, forKey: "guidanceUseHistory") }
    }
    private let preferences: UserDefaults

    init(preferences: UserDefaults = .standard) {
        self.preferences = preferences
        enabled = preferences.bool(forKey: "guidanceEnabled")
        useHistory = preferences.bool(forKey: "guidanceUseHistory")
    }

    func canShow(_ tip: GuidanceTip, now: Date) -> Bool {
        guard enabled else { return false }
        if let dismissed = preferences.object(forKey: "guidanceDismissedAt.\(tip.id)") as? Date,
           now.timeIntervalSince(dismissed) >= 0, now.timeIntervalSince(dismissed) < 7 * 86_400 { return false }
        if let shown = preferences.object(forKey: "guidanceShownAt") as? Date,
           now.timeIntervalSince(shown) >= 0, now.timeIntervalSince(shown) < 24 * 3_600 { return false }
        return true
    }

    func markShown(_ tip: GuidanceTip, now: Date) {
        preferences.set(tip.id, forKey: "guidanceShownID")
        preferences.set(now, forKey: "guidanceShownAt")
    }

    func dismiss(_ tip: GuidanceTip, now: Date) {
        preferences.set(now, forKey: "guidanceDismissedAt.\(tip.id)")
    }
}
