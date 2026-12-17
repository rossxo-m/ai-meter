import Foundation

/// What the top dock shows (dock right-click menu or Options), as on Windows: Minimal one ring (a login
/// at its limit first, else the current reading with the least left), Standard every provider with the
/// credits badge, Detailed each provider's reset countdown, or when an at-limit login is back, and
/// usable Codex credits beside its ring.
enum DockStyle: String, CaseIterable, Identifiable {
    case minimal, standard, detailed
    var id: String { rawValue }
    var title: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }

    /// Minimal shows the provider with the most used (least left); without readings, the first.
    static func tightestIndex(_ used: [Double?]) -> Int? {
        guard !used.isEmpty else { return nil }
        var best: Int?
        for (index, value) in used.enumerated() {
            guard let value else { continue }
            if best.map({ value > (used[$0] ?? -1) }) ?? true { best = index }
        }
        return best ?? 0
    }

    /// Minimal shows what the menu bar most needs you to see: a login at its limit here first, then the
    /// current reading with the least left, and an older or relayed value only when nothing current is
    /// known; without readings, the first. `used` is the drawn window's percent used.
    static func glanceIndex(_ items: [(used: Double?, atLimit: Bool, current: Bool, relayed: Bool)]) -> Int? {
        guard !items.isEmpty else { return nil }
        func rank(_ item: (used: Double?, atLimit: Bool, current: Bool, relayed: Bool)) -> Double {
            guard let used = item.used else { return -1 }
            if item.atLimit && !item.relayed { return 300 + used }
            return item.current ? 150 + used : used
        }
        var best: Int?
        for (index, item) in items.enumerated() where rank(item) >= 0 {
            if best.map({ rank(item) > rank(items[$0]) }) ?? true { best = index }
        }
        return best ?? 0
    }

    /// The detailed dock's countdown: "2d 4h", "3h 12m" or "45m" until a future reset.
    static func shortCountdown(_ reset: Double?, now: Date) -> String? {
        guard let reset, reset.isFinite else { return nil }
        let minutes = Int(ceil((reset - now.timeIntervalSince1970) / 60))
        guard minutes > 0 else { return nil }
        if minutes >= 1440 { return "\(minutes / 1440)d \((minutes % 1440) / 60)h" }
        if minutes >= 60 { return "\(minutes / 60)h \(minutes % 60)m" }
        return "\(minutes)m"
    }

    /// The detailed dock's credit note ("125.5 cr", "∞ cr"), only while credits are usable now.
    static func creditNote(_ credits: CodexCredits?) -> String? {
        guard let credits, credits.actionable else { return nil }
        if credits.unlimited { return "∞ cr" }
        guard let balance = credits.balance,
              let amount = Decimal(string: balance, locale: Locale(identifier: "en_US_POSIX")) else { return nil }
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.minimumFractionDigits = 0
        formatter.maximumFractionDigits = 2
        return (formatter.string(from: NSDecimalNumber(decimal: amount)) ?? balance) + " cr"
    }
}
