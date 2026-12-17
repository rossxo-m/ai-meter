import Foundation
#if !METER_TESTS
import UserNotifications
#endif

/// A notification to send once, identified by `key`.
struct MeterAlert: Equatable {
    enum Kind: String, CaseIterable, Identifiable {
        case runway, resets, promotions, signIn
        var id: String { rawValue }
        var title: String {
            switch self {
            case .runway: return "Running Out"
            case .resets: return "Limit Resets"
            case .promotions: return "Credits and Resets to Claim"
            case .signIn: return "Sign-in Problems"
            }
        }
    }
    let key: String
    let kind: Kind
    let title: String
    let body: String
}

/// What the alert rules look at: one entry per provider window, plus promotions.
struct AlertInput {
    struct Window {
        let provider: Provider
        let id: String
        let label: String
        let used: Double
        let resetsAt: Double?
        let runway: Runway?
        /// Past its plan but still served (Cursor bonus): never "used up".
        let bonus: Bool
        /// Explicitly scoped observed evidence; elapsed-window arithmetic alone never warns.
        var observedForecast: CadenceForecast? = nil
        var accountIdentity: String? = nil
    }
    var windows: [Window] = []
    var promotions: [Promotion] = []
    /// Resets announced for everyone, for visible providers.
    var universalResets: [UniversalReset] = []
    var claudeSignInNeeded = false
}

/// Decides which alerts to send. Pure: remembers what it has seen and sent, so each alert fires once;
/// the first evaluation only learns the current state.
struct AlertEngine {
    var sent: [String: Date] = [:]
    var knownPromotions: Set<String> = []
    var lastWindows: [String: (resetsAt: Double?, used: Double)] = [:]
    var primed = false

    mutating func evaluate(_ input: AlertInput, now: Date,
                           enabled: Set<MeterAlert.Kind> = Set(MeterAlert.Kind.allCases)) -> [MeterAlert] {
        var alerts: [MeterAlert] = []
        func fire(_ alert: MeterAlert) {
            guard enabled.contains(alert.kind), sent[alert.key] == nil else { return }
            sent[alert.key] = now
            alerts.append(alert)
        }
        for window in input.windows {
            let owner = window.accountIdentity.map { "|\($0)" } ?? ""
            let instance = "\(window.provider.rawValue)\(owner)|\(window.id)|\(window.resetsAt.map { String($0) } ?? "unknown")"
            let name = "\(window.provider.name) · \(window.label)"
            if let runway = window.runway {
                if let forecast = window.observedForecast, forecast.quality == .ready,
                   let exhausts = forecast.exhausts, let reset = window.resetsAt,
                   exhausts > now, exhausts.timeIntervalSince1970 < reset,
                   exhausts.timeIntervalSince(now) < 24 * 3_600 {
                    fire(MeterAlert(key: "tight|\(instance)", kind: .runway, title: "\(name) may run out",
                                    body: "If observed cadence repeats, empties in \(Runway.hours(exhausts.timeIntervalSince(now) / 3_600)) — resets in \(Runway.hours(runway.hoursToReset))."))
                }
                if runway.state == .exhausted, !window.bonus {
                    fire(MeterAlert(key: "exhausted|\(instance)", kind: .runway, title: "\(name) is used up",
                                    body: "Resets in \(Runway.hours(runway.hoursToReset))."))
                }
            }
            // A new reset time after substantial use means the window refilled.
            let key = "\(window.provider.rawValue)\(owner)|\(window.id)"
            if let previous = lastWindows[key], primed, let before = previous.resetsAt, let after = window.resetsAt,
               after > before + 60, previous.used >= 50, window.used < previous.used {
                fire(MeterAlert(key: "reset|\(instance)", kind: .resets, title: "\(name) reset",
                                body: "\(Int((100 - window.used).rounded()))% available again."))
            }
            lastWindows[key] = (window.resetsAt, window.used)
        }
        for promotion in input.promotions where promotion.actionable {
            if primed, !knownPromotions.contains(promotion.id) {
                let until = promotion.expires.map { " · until \(shortDay(dayKey($0)))" } ?? ""
                fire(MeterAlert(key: "promo|\(promotion.id)", kind: .promotions,
                                title: "\(promotion.provider.name): \(promotion.title)", body: promotion.value + until))
            }
            if let expires = promotion.expires, expires > now, expires.timeIntervalSince(now) < 48 * 3_600 {
                fire(MeterAlert(key: "expiring|\(promotion.id)", kind: .promotions,
                                title: "\(promotion.provider.name): \(promotion.title) expires soon",
                                body: "\(promotion.value) — expires in \(Runway.hours(expires.timeIntervalSince(now) / 3_600))."))
            }
            knownPromotions.insert(promotion.id)
        }
        // Sent alerts persist, so a reset announced while the app was closed still notifies once.
        for reset in input.universalResets where now.timeIntervalSince(reset.date) < 6 * 3_600 {
            fire(MeterAlert(key: "universal|\(reset.provider.rawValue)|\(reset.id)", kind: .resets,
                            title: "\(reset.provider.name) limits reset for everyone",
                            body: reset.note.isEmpty ? "Meters show the reset until AI Meter reads usage again." : reset.note))
        }
        if input.claudeSignInNeeded {
            fire(MeterAlert(key: "signin|claude|\(dayKey(now))", kind: .signIn, title: "Claude Code sign-in needed",
                            body: "Open Sign In to Claude Code from AI Meter, or run `claude auth login`."))
        }
        sent = sent.filter { now.timeIntervalSince($0.value) < 30 * 86_400 }
        primed = true
        return alerts
    }
}

/// Sends alerts as macOS notifications, with per-kind switches in Options.
@MainActor
final class AlertCenter: ObservableObject {
    @Published var enabled: Set<MeterAlert.Kind> {
        didSet {
            preferences.set(enabled.map(\.rawValue), forKey: "alertKinds")
            if !enabled.isEmpty { requestPermission() }
        }
    }
    private var engine = AlertEngine()
    private let preferences: UserDefaults
    private var lastEvaluation: Date?

    init(preferences: UserDefaults = .standard) {
        self.preferences = preferences
        let saved = (preferences.array(forKey: "alertKinds") as? [String])?.compactMap(MeterAlert.Kind.init(rawValue:))
        enabled = Set(saved ?? MeterAlert.Kind.allCases)
        engine.sent = (preferences.dictionary(forKey: "alertsSent") as? [String: Date]) ?? [:]
        engine.knownPromotions = Set(preferences.stringArray(forKey: "alertsKnownPromotions") ?? [])
    }

    func toggle(_ kind: MeterAlert.Kind) {
        if enabled.contains(kind) { enabled.remove(kind) } else { enabled.insert(kind) }
    }

    /// At most every 20 seconds; sends new alerts of enabled kinds and remembers them.
    func evaluate(_ input: AlertInput, now: Date = Date()) {
        guard lastEvaluation.map({ now.timeIntervalSince($0) >= 20 }) ?? true else { return }
        lastEvaluation = now
        let alerts = engine.evaluate(input, now: now, enabled: enabled)
        preferences.set(engine.sent, forKey: "alertsSent")
        preferences.set(Array(engine.knownPromotions), forKey: "alertsKnownPromotions")
        alerts.forEach(deliver)
    }

    func requestPermission() {
        #if !METER_TESTS
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        #endif
    }

    private func deliver(_ alert: MeterAlert) {
        #if !METER_TESTS
        let content = UNMutableNotificationContent()
        content.title = alert.title
        content.body = alert.body
        content.threadIdentifier = alert.kind.rawValue
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: alert.key, content: content, trigger: nil))
        #endif
    }
}
