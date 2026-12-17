import Foundation

enum TypedPeerQuotaFixtures {
    static let stamp = "2026-10-07T11:59:00Z"
    static let generation = "2026-10-07T12:00:00Z"
    static let now = ISO8601DateFormatter().date(from: generation)!
    static let observed = now.addingTimeInterval(-59.625)
    static let failedSubject = "Issuer|same-user"
    static let otherSubject = "issuer|same-user"
    static let models = ["Gemini Flash (Fast)", "Gemini Flash (Thinking)"]

    static func row(_ provider: String, _ subject: String, _ windows: [[String: Any]],
                    extra: [String: Any] = [:]) -> [String: Any] {
        ["account_identity": ["provider": provider,
                              "kind": provider == "cursor" ? "cursor_jwt_subject" : "antigravity_user_status_email",
                              "value": subject],
         "updated_at": stamp, "observed_at": observed.timeIntervalSince1970,
         "windows": windows, "plan": "Synthetic", "source_unavailable": false].merging(extra) { _, new in new }
    }

    static var cursorWindow: [String: Any] {
        ["id": "cursor/plan", "bucket": "cursor", "label": "Billing cycle",
         "used_pct": 25.5, "duration_min": 43_200, "resets_at": "2026-10-07T17:00:00Z"]
    }

    static func document(id: String = "synthetic-origin") -> [String: Any] {
        let cached = row("cursor", failedSubject, [cursorWindow])
        let failed = cached.merging(["provider": "cursor", "status": "error", "account": "wrong-lane@example.test",
            "work_capacity": ["hours": 2, "quality": "ready", "observed_hours": 3, "observed_days": 2,
                              "through": "2026-10-07T17:00:00Z"]]) { _, new in new }
        let other = row("cursor", otherSubject, [cursorWindow])
        var oldCursor = row("cursor", "legacy-no-exact-time", [cursorWindow])
        oldCursor.removeValue(forKey: "observed_at")
        let resetCursor = row("cursor", "reset-marker", [cursorWindow.merging(["used_pct": NSNull()]) { _, new in new }],
            extra: ["provider": "cursor", "status": "reset_unconfirmed", "reset_unconfirmed": true,
                    "reported_windows": [cursorWindow]])
        let expired = ["id": "antigravity/model-v2/\(models[0])", "bucket": "antigravity",
                       "label": models[0], "period_name": models[0], "used_pct": 65,
                       "resets_at": "2026-10-07T12:00:00Z"] as [String: Any]
        let open = ["id": "antigravity/model-v2/\(models[1])", "bucket": "antigravity",
                    "label": models[1], "period_name": models[1], "used_pct": 10] as [String: Any]
        let codex = ["provider": "codex", "status": "ok", "account": "synthetic@example.test", "updated_at": stamp,
                     "windows": [["id": "codex/week", "label": "Week", "used_pct": 20]]] as [String: Any]
        let malformedDirect = row("antigravity", "malformed@example.test", [open.merging(["id": 4]) { _, new in new }],
                                  extra: ["provider": "antigravity", "status": "ok"])
        let untypedAG = ["provider": "antigravity", "status": "ok", "account": "legacy@example.test",
                         "updated_at": stamp, "windows": [open]] as [String: Any]
        return ["schema": "ai-meter.snapshot/1", "generated_at": generation,
                "device": ["id": id, "name": "Same name", "platform": "macos"],
                "activity": ["device": [String: Any]()],
                "providers": [codex, failed, malformedDirect, untypedAG, resetCursor],
                "cursor_accounts": ["malformed", cached, other, oldCursor,
                    row("cursor", "bad|", [cursorWindow]),
                    row("cursor", "wrong-bool", [cursorWindow], extra: ["source_unavailable": 1]),
                    row("cursor", "future", [cursorWindow], extra: ["updated_at": generation,
                        "observed_at": now.addingTimeInterval(0.5).timeIntervalSince1970]),
                    row("cursor", "relayed", [cursorWindow], extra: ["source_device": "elsewhere"]),
                    row("cursor", "bad-date", [cursorWindow], extra: ["updated_at": stamp + " trailing"]),
                    row("cursor", "bad-reset", [cursorWindow.merging(["resets_at": "2026-02-30T12:00:00Z"]) { _, new in new }])],
                "antigravity_accounts": [row("antigravity", "MODELS@Example.Test", [expired, open]),
                    row("antigravity", "bad-email", [open]),
                    row("antigravity", "relay@example.test", [open], extra: ["device": "elsewhere"]),
                    row("antigravity", "wrong-model@example.test", [open.merging(["period_name": models[0]]) { _, new in new }])]]
    }

    static func assertReadings(_ readings: [PeerQuotaReading]) {
        precondition(readings.count == 5, "Only typed valid rows from this publisher survive")
        let resetMarker = readings.first { $0.identity.value == "reset-marker" }!
        precondition(resetMarker.sourceUnavailable && resetMarker.windows[0].usedPercent == 25.5,
                     "A reset marker keeps the original reported value unavailable as current")
        let oldCursor = readings.first { $0.identity.value == "legacy-no-exact-time" }!
        precondition(oldCursor.observedAt == observed.addingTimeInterval(-0.375),
                     "An older typed producer can omit the fractional epoch field")
        let failed = readings.first { $0.identity.value == failedSubject }!
        let other = readings.first { $0.identity.value == otherSubject }!
        let antigravity = readings.first { $0.identity.provider == .antigravity }!
        precondition(failed.observedAt == observed && failed.sourceUnavailable && !other.sourceUnavailable,
                     "An equally recent direct failure wins without aliasing exact Cursor subjects")
        precondition(other.currentRemaining(other.windows[0], transportCurrent: true, at: now) == 74.5)
        precondition(other.currentRemaining(other.windows[0], transportCurrent: false, at: now) == nil)
        precondition(other.currentRemaining(other.windows[0], transportCurrent: true, at: observed.addingTimeInterval(600)) == 74.5)
        precondition(other.currentRemaining(other.windows[0], transportCurrent: true, at: observed.addingTimeInterval(600.001)) == nil)
        precondition(antigravity.identity.value == "models@example.test" && antigravity.windows.map(\.title) == models)
        let expired = antigravity.windows[0]
        precondition(antigravity.currentRemaining(expired, transportCurrent: true, at: now) == nil && expired.usedPercent == 65)
        precondition(antigravity.currentRemaining(antigravity.windows[1], transportCurrent: true, at: now) == 90)
    }
}
