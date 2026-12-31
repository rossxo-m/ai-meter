import Foundation

@main
enum UsageSnapshotTests {
    static func main() throws {
        func read(_ json: String) throws -> UsageSnapshot { try UsageSnapshot(data: Data(json.utf8)) }
        func check(_ condition: @autoclosure () -> Bool, _ message: String) {
            precondition(condition(), message)
        }
        func rejects(_ json: String) {
            do { _ = try read(json); fatalError("Accepted malformed payload: \(json)") } catch {}
        }

        let mapped = try read(#"{"result":{"rateLimits":{"primary":{"usedPercent":99}},"rateLimitsByLimitId":{"codex":{"primary":{"usedPercent":12,"windowDurationMins":10080}}}}}"#)
        check(mapped.windows.count == 1, "Map must not duplicate legacy usage")
        check(mapped.preferredEntry?.window.usedPercent == 12, "Map must override legacy")
        check(mapped.preferredEntry?.window.label == "Week", "Primary can be weekly")
        let empty = try read(#"{"rateLimitsByLimitId":{},"rateLimits":{"primary":{"usedPercent":99}}}"#)
        check(empty.windows.isEmpty, "Empty map is authoritative")
        let divergent = try read(#"{"rateLimitsByLimitId":{"codex":{"primary":{"usedPercent":8}}},"rateLimits":"obsolete"}"#)
        check(divergent.preferredEntry?.window.usedPercent == 8, "Ignore malformed obsolete legacy when map exists")

        for prefix in ["", #""rateLimitsByLimitId":null,"#] {
            let legacy = try read("{" + prefix + #""rateLimits":{"primary":{"usedPercent":70,"windowDurationMins":300},"secondary":{"usedPercent":15,"windowDurationMins":10080}}}"#)
            check(legacy.windows.count == 2, "Legacy should expose both windows")
            check(legacy.windows[0].window.label == "5 hours", "Five-hour label")
            check(legacy.preferredEntry?.id == "codex/secondary", "The week is the headline, not the busier five-hour window")
        }
        let unknown = try read(#"{"rateLimits":{"primary":{"resetsAt":1800000000},"secondary":{"usedPercent":0}}}"#)
        check(unknown.windows[0].window.usedPercent == nil, "Missing consumption is not zero")
        check(unknown.windows[1].window.usedPercent == 0, "Explicit zero remains known")
        check(unknown.preferredEntry?.id == "codex/secondary", "Known zero beats unknown")
        check(unknown.windows[0].window.label == "Unspecified period", "Never infer missing duration")
        let clamped = try read(#"{"rateLimits":{"primary":{"usedPercent":-4},"secondary":{"usedPercent":123}}}"#)
        check(clamped.windows[0].window.usedPercent == nil, "Negative usage is unknown, never 100% left")
        check(clamped.windows[1].window.usedPercent == 100, "Clamp excessive usage")
        check(RateLimitWindow(usedPercent: .infinity, windowDurationMins: 60, resetsAt: nil).usedPercent == nil, "Nonfinite usage is unknown")
        check(RateLimitWindow(usedPercent: .nan, windowDurationMins: 90, resetsAt: nil).label == "90 minutes", "Report actual duration")

        let additional = try read(#"{"rateLimitsByLimitId":{"zeta":{"primary":{"usedPercent":100}},"codex":{"limitId":"wrong","limitName":"Codex","primary":{"usedPercent":5},"secondary":{"usedPercent":5}},"alpha":{"primary":{"usedPercent":80}}}}"#)
        check(additional.buckets.map(\.limitId) == ["codex", "alpha", "zeta"], "Stable bucket order, keys authoritative")
        check(additional.windows.count == 4, "Preserve additional buckets")
        check(Set(additional.windows.map(\.id)).count == 4, "Stable unique window IDs")
        check(additional.preferredEntry?.id == "codex/primary", "Codex first; primary wins ties")
        let other = try read(#"{"rateLimitsByLimitId":{"zeta":{"primary":{"usedPercent":100}},"alpha":{"primary":{"usedPercent":20},"secondary":{"usedPercent":80}}}}"#)
        check(other.preferredEntry?.id == "codex/main" && other.preferredEntry?.window.usedPercent == nil,
              "Without Codex's own limit the main limit is unknown, never another bucket's")
        let emptyCodex = try read(#"{"rateLimitsByLimitId":{"codex":{"primary":null,"secondary":null},"alpha":{},"zeta":{"primary":{"usedPercent":30},"secondary":{"usedPercent":80}}}}"#)
        check(emptyCodex.preferredEntry?.id == "codex/main" && emptyCodex.windows.map(\.id) == ["codex/main", "zeta/primary", "zeta/secondary"],
              "A main bucket without windows is unknown; the other limits remain accessible")
        let unavailable = try read(#"{"rateLimits":null}"#)
        check(unavailable.preferredEntry == nil, "No usage yields no preferred entry")

        for json in ["not json", "[]", "{}", #"{"result":null}"#, #"{"error":{"message":"Unauthorized"}}"#,
                     #"{"rateLimitsByLimitId":[]}"#, #"{"rateLimits":{"primary":{"usedPercent":"12"}}}"#] {
            rejects(json)
        }
        for details in ["", #", "credits":null"#, #", "credits":[]"#, #", "credits":[{"id":"synthetic"}]"#] {
            let snapshot = try read(#"{"result":{"rateLimits":null,"rateLimitResetCredits":{"availableCount":3"# + details + "}}}")
            check(snapshot.availableResetCount == 3, "Count is authoritative with absent or partial details")
            check(snapshot.windows.isEmpty, "Reset count does not require a quota window")
        }
        let zero = try read(#"{"rateLimitsByLimitId":{},"rateLimitResetCredits":{"availableCount":0}}"#)
        check(zero.availableResetCount == 0, "Confirmed zero remains known")
        check(mapped.availableResetCount == nil, "Legacy response has unknown reset availability")
        for metadata in ["null", "[]", "false", "{}", #"{"availableCount":-1}"#,
                         #"{"availableCount":1.5}"#, #"{"availableCount":"2"}"#,
                         #"{"availableCount":true}"#, #"{"availableCount":null}"#,
                         #"{"availableCount":999999999999999999999999}"#] {
            let snapshot = try read(#"{"rateLimits":{"primary":{"usedPercent":12}},"rateLimitResetCredits": "# + metadata + "}")
            check(snapshot.availableResetCount == nil, "Invalid reset metadata stays unavailable")
            check(snapshot.preferredEntry?.window.usedPercent == 12, "Invalid reset metadata preserves quota")
        }
        print("UsageSnapshot tests passed")
    }
}
