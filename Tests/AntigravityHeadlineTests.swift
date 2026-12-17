import AppKit
import SwiftUI

@main enum AntigravityHeadlineTests {
    @MainActor static func main() throws {
        let currentFlash = try flashVersionSelection()
        _ = try calibratedHeadline()
        if CommandLine.arguments.contains("--versions-only") { return }
        try legacySelectionCompatibility()
        let suite = "AIMeter.Antigravity.Synthetic.\(UUID().uuidString)", preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let report = try AntigravityUsage.report(from: Data(#"""
        {"models":[
          {"label":"Claude Opus (Thinking)","quotaInfo":{}},
          {"label":"Gemini Pro","quotaInfo":{"remainingFraction":0.72}},
          {"label":"Gemini Flash (High)","quotaInfo":{"remainingFraction":0.72}},
          {"label":"Gemini Flash (Low)","quotaInfo":{"remainingFraction":0.9}}
        ]}
        """#.utf8))
        precondition(report.preferredEntry?.window.label == "Gemini Flash (Low)", "Exhausted Opus cannot hide remaining Flash")
        precondition(report.entries.count == 4, "Model and effort labels retain separate reported allowances")
        precondition(report.entries.first?.window.usedPercent == 100, "Absent protobuf zero remains known exhaustion")
        precondition(abs(report.preferredEntry!.window.usedPercent! - 10) < 0.0001)
        precondition(AntigravityUsage.compactModelLabel("Gemini 3.8 Flash") == "3.8 Flash")
        precondition(AntigravityUsage.compactModelLabel("Claude Opus 5.5") == "Opus 5.5")
        precondition(AntigravityUsage.compactModelLabel("GPT-OSS 120B") == "GPT-OSS 120B")
        let malformed = try AntigravityUsage.report(from: Data(#"""
        {"models":[
          {"label":"Null","quotaInfo":{"remainingFraction":null}},
          {"label":"Boolean","quotaInfo":{"remainingFraction":true}},
          {"label":"String","quotaInfo":{"remainingFraction":"0.9"}},
          {"label":"Negative","quotaInfo":{"remainingFraction":-0.01}},
          {"label":"Above one","quotaInfo":{"remainingFraction":1.001}}
        ]}
        """#.utf8))
        precondition(malformed.entries.count == 5 && malformed.entries.allSatisfy { $0.window.usedPercent == nil }, "Malformed supplied fractions remain unknown, never false zero/full capacity")
        precondition(malformed.preferredEntry?.window.usedPercent == nil)
        let unknownVariant = try AntigravityUsage.report(from: Data(#"""
        {"models":[{"label":"Gemini Flash (High)","quotaInfo":{"remainingFraction":null}},
                   {"label":"Gemini Flash (Low)","quotaInfo":{"remainingFraction":0.4}}]}
        """#.utf8))
        precondition(unknownVariant.entries.count == 2 && unknownVariant.preferredEntry?.window.usedPercent == 60, "Unknown effort variant cannot overwrite a separate reported allowance")
        let knownThenUnknown = try AntigravityUsage.report(from: Data(#"""
        {"models":[{"label":"Gemini Flash (High)","quotaInfo":{"remainingFraction":0.4}},
                   {"label":"Gemini Flash (Low)","quotaInfo":{"remainingFraction":null}},
                   {"label":"Empty","quotaInfo":{"remainingFraction":0}},
                   {"label":"Full","quotaInfo":{"remainingFraction":1}}]}
        """#.utf8))
        precondition(knownThenUnknown.entries.first { $0.window.label == "Gemini Flash (High)" }?.window.usedPercent == 60)
        precondition(knownThenUnknown.entries.first { $0.window.label == "Gemini Flash (Low)" }?.window.usedPercent == nil)
        precondition(knownThenUnknown.entries.first { $0.window.label == "Empty" }?.window.usedPercent == 100)
        precondition(knownThenUnknown.preferredEntry?.window.label == "Full" && knownThenUnknown.preferredEntry?.window.usedPercent == 0)
        func entry(_ id: String, used: Double?, bucket: String = "antigravity", minutes: Int? = nil) -> UsageEntry {
            UsageEntry(id: id, bucketId: bucket, bucketName: bucket,
                window: RateLimitWindow(usedPercent: used, windowDurationMins: minutes, resetsAt: nil, periodName: id))
        }
        let unknown = entry("unknown", used: nil)
        for used in [0.0, 100.0] {
            let known = entry("known", used: used)
            precondition(UsageReport(entries: [unknown, known]).preferredEntry?.id == "known")
        }
        precondition(UsageReport(entries: []).preferredEntry == nil)
        let tied = [entry("First", used: 20), entry("Second", used: 20)]
        precondition(UsageReport(entries: tied).preferredEntry?.id == "First", "Other ties retain provider order")
        precondition(UsageReport(entries: [entry("Gemini Pro", used: 28), entry("Gemini Flash", used: 28)]).preferredEntry?.id == "Gemini Flash", "Flash wins equal headroom even when it follows Pro")
        let shared = [entry("Session", used: 90, bucket: "main", minutes: 300), entry("Week", used: 30, bucket: "main", minutes: 10080)]
        precondition(UsageReport(entries: shared).preferredEntry?.id == "Week", "Shared account windows still use the longest limit")
        precondition(mainLimitEntry(report.entries)?.window.label == "Claude Opus (Thinking)", "Generic constrained-limit policy is unchanged")
        let meter = ProviderMeter(provider: .antigravity, preferences: preferences, read: { throw URLError(.notConnectedToInternet) })
        meter.report = report; meter.updatedAt = now; meter.now = now
        precondition(meter.entry?.window.label == "Gemini Flash (Low)")
        let summary = DockHoverSummary(meter).lines.map(\.text).joined(separator: " · ")
        precondition(summary.contains("Gemini Flash") && summary.contains("calibration unavailable") && summary.contains("Claude Opus"))
        meter.selectedID = report.entries.first!.id
        precondition(meter.entry?.window.label == "Claude Opus (Thinking)", "Explicit model selection overrides automatic availability")
        meter.report = report
        precondition(meter.entry?.window.label == "Claude Opus (Thinking)", "Refresh preserves manual selection")
        meter.selectedID = "missing"
        precondition(meter.entry?.window.label == "Gemini Flash (Low)", "Removed model falls back to reported availability")
        precondition(meter.modelAllowanceContext.contains("calibration unavailable"), "Missing selection describes the actual automatic fallback")
        meter.selectedID = nil
        meter.report = malformed
        precondition(meter.modelAllowanceContext.contains("calibration unavailable"))
        meter.report = report
        var checksum = 0
        let start = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<10_000 { checksum += currentFlash.preferredEntry?.id.count ?? 0 }
        print("Antigravity headline: 10000 selections \(Double(DispatchTime.now().uptimeNanoseconds - start)/1e6) ms; checksum \(checksum)")
        if CommandLine.arguments.contains("--render") {
            let meter = try calibratedHeadline()
            _ = NSApplication.shared
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                let fixtures: [(String, CGFloat, AnyView)] = [
                    ("116", 116, AnyView(DockGauge(meter: meter, showPercentage: true))),
                    ("180", 180, AnyView(DockGauge(meter: meter, showPercentage: true))),
                    ("panel-236", 236, AnyView(ProviderColumn(meter: meter, width: 224)))
                ]
                for (name, width, root) in fixtures {
                    let dark = appearance == .darkAqua
                    let view = NSHostingView(rootView: root.padding(6).frame(width: width)
                        .background(dark ? Color.black : Color.white).environment(\.colorScheme, dark ? .dark : .light))
                    view.appearance = NSAppearance(named: appearance)
                    let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: width, height: 40), styleMask: .borderless, backing: .buffered, defer: false)
                    window.isReleasedWhenClosed = false; window.contentView = view; window.orderFrontRegardless()
                    for _ in 0..<5 {
                        view.layoutSubtreeIfNeeded()
                        window.setContentSize(view.fittingSize)
                        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
                    }
                    guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { fatalError("Native dock renders") }
                    view.cacheDisplay(in: view.bounds, to: bitmap)
                    try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: ".build/antigravity-\(appearance.rawValue)-\(name).png"))
                    window.close()
                }
            }
        }
        print("Antigravity: independent allowances, malformed data, stable selection, manual override and native model context passed")
    }

    @MainActor static func calibratedHeadline() throws -> ProviderMeter {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let labels = ["Gemini Flash", "Gemini 4 Argon", "Claude"]
        let capacities = [1000.0, 200.0, 100.0]
        func report(_ used: [Double]) -> UsageReport {
            UsageReport(entries: zip(labels, used).map { label, used in
                UsageEntry(id: AntigravityUsage.modelID(label), bucketId: "antigravity", bucketName: "Antigravity",
                    window: RateLimitWindow(usedPercent: used, windowDurationMins: nil,
                        resetsAt: now.timeIntervalSince1970 + 3600, periodName: label))
            }, plan: "Synthetic Plan", account: "calibration@example.test")
        }
        var state = AntigravityCalibrationState()
        state.observe(report: report([0, 0, 0]), samples: [], at: now.addingTimeInterval(-400), coverageComplete: true)
        for interval in 1...3 {
            let date = now.addingTimeInterval(Double(interval * 100 - 400))
            let samples = labels.enumerated().map { index, label in
                AntigravityCalibrationSample(modelID: AntigravityUsage.modelID(label), timestamp: date.addingTimeInterval(-1),
                    tokens: capacities[index] * 0.04, messageID: String(format: "%064x", interval * 10 + index))
            }
            state.observe(report: report(Array(repeating: Double(interval * 4), count: 3)), samples: samples,
                          at: date, coverageComplete: true)
        }
        let suite = "AIMeter.Antigravity.Calibrated.\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        preferences.set(try JSONEncoder().encode(state), forKey: "antigravityCalibration.v1")
        let meter = ProviderMeter(provider: .antigravity, preferences: preferences, read: { throw URLError(.notConnectedToInternet) })
        meter.report = report([0, 70, 100]); meter.now = now; meter.updatedAt = now
        precondition(meter.showsAggregate && meter.headlineEntry?.id == AntigravityAggregate.entryID)
        precondition(abs(meter.aggregate.remainingPercent! - 1060.0 / 1300 * 100) < 0.000001)
        let glance = StripState(meter)
        precondition(glance.headline?.id == AntigravityAggregate.entryID && glance.label == "Combined estimate")
        precondition(abs(glance.left! - meter.aggregate.remainingPercent!) < 0.000001)
        precondition(glance.modelCount == 3 && glance.caps.count == 1)
        precondition(glance.accessibilityText.contains("Combined estimate") && glance.accessibilityText.contains("82%"))
        var relayedReport = report([0, 70, 100])
        relayedReport.sourceDevice = "Studio"
        meter.report = relayedReport
        precondition(StripState(meter).left == nil && StripState(meter).mark == .relayed,
                     "A relayed report cannot reuse this device's calibration")
        meter.report = report([0, 70, 100])
        precondition(meter.entry?.window.label == "Gemini Flash", "Source model selection remains separate from the derived display")
        let summary = DockHoverSummary(meter).lines.map(\.text).joined(separator: " · ")
        precondition(summary.contains("Combined estimate") && summary.contains("82%") && summary.contains("Gemini 4 Argon") && summary.contains("Claude"))
        meter.selectedID = AntigravityUsage.modelID("Gemini 4 Argon")
        precondition(!meter.showsAggregate && meter.headlineEntry?.window.usedPercent == 70, "Manual model headline remains available")
        precondition(StripState(meter).left == 30 && StripState(meter).headline?.id == meter.headlineEntry?.id)
        meter.selectedID = nil
        meter.error = "Synthetic offline"
        precondition(meter.headlineEntry?.window.label == "Gemini Flash" && meter.headlineUncertain,
                     "A failed read falls back to a saved individual model rather than a current aggregate")
        precondition(StripState(meter).left == 100 && StripState(meter).lastKnown && !StripState(meter).current)
        meter.error = nil
        meter.now = now.addingTimeInterval(3_601)
        precondition(StripState(meter).left == nil, "A reset-pending model makes the aggregate unknown")
        meter.now = now
        meter.calibrationEnabled = false
        precondition(meter.aggregate.remainingPercent != nil, "Pausing learning retains valid historical weights")
        meter.calibrationEnabled = true
        print("Antigravity calibrated display: learned weighted example, persisted metadata, model override, unknown and pause states passed")
        return meter
    }

    @MainActor static func legacySelectionCompatibility() throws {
        let report = try AntigravityUsage.report(from: Data(#"""
        {"models":[
          {"label":"Claude Opus 5.5 (Thinking)","quotaInfo":{"remainingFraction":0.2}},
          {"label":"Claude Opus 5.5 (Fast)","quotaInfo":{"remainingFraction":0.4}},
          {"label":"Claude Opus 5.5 (Unknown)","quotaInfo":{"remainingFraction":null}},
          {"label":"Claude Opus 5.5 (Unreported)","quotaInfo":{"remainingFraction":null}},
          {"label":"Claude Opus 5.6 (Thinking)","quotaInfo":{"remainingFraction":0.8}},
          {"label":"Gemini 3.8 Flash (High)","quotaInfo":{"remainingFraction":0.9}}
        ]}
        """#.utf8))
        let suite = "AIMeter.Antigravity.LegacySelection.\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let legacyID = "antigravity/Claude Opus 5.5"
        let saved = [Provider.antigravity.rawValue: legacyID, Provider.codex.rawValue: "codex/secondary"]
        preferences.set(saved, forKey: "selectedWindows")
        let meter = ProviderMeter(provider: .antigravity, preferences: preferences, read: { throw URLError(.notConnectedToInternet) })
        meter.report = report
        precondition(report.preferredEntry?.window.label == "Gemini 3.8 Flash (High)")
        precondition(meter.entry?.window.label == "Claude Opus 5.5 (Fast)", "A saved family cannot silently become an unrelated automatic headline or a newer family")
        precondition(meter.entry?.window.usedPercent == 60, "The headline uses one exact variant's allowance, without pooling the family")
        precondition(meter.selectedEntry?.id == AntigravityUsage.modelID("Claude Opus 5.5 (Fast)"), "Menu checkmarks use the same resolved selection")
        precondition(meter.modelAllowanceContext.hasPrefix("Selected model allowance"))
        precondition(DockHoverSummary(meter).lines.contains { $0.text.contains("Claude Opus 5.5 (Fast)") }, "The selected exact variant remains visible")
        precondition(meter.selectedID == legacyID && (preferences.dictionary(forKey: "selectedWindows") as? [String: String]) == saved, "Resolving a preference never rewrites saved settings")
        meter.report = UsageReport(entries: Array(report.entries.reversed()))
        precondition(meter.entry?.window.label == "Claude Opus 5.5 (Fast)", "Provider order cannot change a known family choice")

        let unknowns = report.entries.filter { AntigravityUsage.modelFamily($0.window.label) == "Claude Opus 5.5" && $0.window.usedPercent == nil }
        precondition(unknowns.count == 2)
        let unrelated = report.entries.filter { AntigravityUsage.modelFamily($0.window.label) != "Claude Opus 5.5" }
        meter.report = UsageReport(entries: unrelated + unknowns)
        precondition(meter.entry?.window.label == "Claude Opus 5.5 (Unknown)" && meter.entry?.window.usedPercent == nil, "An unknown selected family stays unknown instead of switching to another family")
        precondition(meter.selectedEntry?.id == unknowns.first?.id && meter.modelAllowanceContext.hasPrefix("Model allowance unknown"))
        meter.report = UsageReport(entries: unrelated)
        precondition(meter.selectedEntry == nil && meter.entry?.window.label == "Gemini 3.8 Flash (High)", "An absent family uses the reported automatic fallback")
        precondition(meter.modelAllowanceContext.contains("calibration unavailable"))
        precondition(meter.selectedID == legacyID && (preferences.dictionary(forKey: "selectedWindows") as? [String: String]) == saved, "An absent family remains saved for a later read")
        meter.report = report
        precondition(meter.selectedEntry?.window.label == "Claude Opus 5.5 (Fast)", "A returning family resumes its saved selection")

        for label in ["Claude Opus 5.5 (Thinking)", "Claude Opus 5.5 (Unknown)"] {
            meter.selectedID = AntigravityUsage.modelID(label)
            precondition(meter.selectedEntry?.window.label == label && meter.entry?.window.label == label, "Current exact variant selections never widen to the family")
        }
        for missing in ["antigravity/model-v2/Claude Opus 5.5 (Missing)", "antigravity/Claude Opus", "antigravity/", "antigravity", "", "claude/Claude Opus 5.5"] {
            meter.selectedID = missing
            precondition(meter.selectedEntry == nil && meter.entry?.id == report.preferredEntry?.id, "Malformed, absent or unknown exact preferences cannot match another family")
            precondition(meter.modelAllowanceContext.contains("calibration unavailable"))
            precondition((preferences.dictionary(forKey: "selectedWindows") as? [String: String])?[Provider.antigravity.rawValue] == missing)
        }
        meter.selectedID = nil
        precondition(meter.selectedEntry == nil && meter.entry?.id == report.preferredEntry?.id)
        let other = ProviderMeter(provider: .codex, preferences: preferences, read: { throw URLError(.notConnectedToInternet) })
        other.selectedID = legacyID; other.report = report
        precondition(other.selectedEntry == nil, "Legacy Antigravity compatibility is scoped to its provider")
        print("Antigravity saved selection: exact family, separate variants, unknowns, fallback, menu context and unchanged settings passed")
    }

    @MainActor static func flashVersionSelection() throws -> UsageReport {
        let report = try AntigravityUsage.report(from: Data(#"""
        {"models":[
          {"label":"Claude Opus 5.5 (Thinking)","quotaInfo":{"remainingFraction":0}},
          {"label":"Gemini 3.1 Pro (High)","quotaInfo":{"remainingFraction":0.6}},
          {"label":"Gemini 3.6 Flash (High)","quotaInfo":{"remainingFraction":0.6}},
          {"label":"Gemini 3.7 Flash (High)","quotaInfo":{"remainingFraction":0.6}},
          {"label":"Gemini 3.8 Flash (High)","quotaInfo":{"remainingFraction":0.6}}
        ]}
        """#.utf8))
        precondition(report.preferredEntry?.window.label == "Gemini 3.8 Flash (High)",
                     "Equal Flash allowances prefer the newer reported version, not alphabetical provider order")
        precondition(report.entries.contains { $0.window.label == "Gemini 3.6 Flash (High)" }, "Older quota identity remains intact")
        for entries in [report.entries, Array(report.entries.reversed()), Array(report.entries.dropFirst())] {
            precondition(mostAvailableModelEntry(entries)?.window.label == "Gemini 3.8 Flash (High)")
        }
        func entry(_ label: String, _ used: Double?) -> UsageEntry {
            .init(id: label, bucketId: "antigravity", bucketName: "Antigravity",
                  window: RateLimitWindow(usedPercent: used, windowDurationMins: nil, resetsAt: nil, periodName: label))
        }
        let earlier = entry("Gemini 3.6 Flash", 10), later = entry("Gemini 3.8 Flash", 30)
        precondition(mostAvailableModelEntry([later, earlier])?.id == earlier.id, "More available quota still takes precedence over version")
        precondition(mostAvailableModelEntry([earlier, entry("Gemini 3.8 Flash", nil)])?.id == earlier.id, "Unreported newer quotas remain unknown")
        precondition(mostAvailableModelEntry([entry("Gemini 3.8 Flash", 10), entry("Gemini 3.10 Flash", 10)])?.id == "Gemini 3.10 Flash",
                     "Version ordering compares numeric components")
        precondition(mostAvailableModelEntry([entry("Gemini Flash", 10), entry("Other Flash", 10)])?.id == "Gemini Flash",
                     "Unversioned Flash ties retain provider order")
        let suite = "AIMeter.FlashVersions.\(UUID().uuidString)", preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let meter = ProviderMeter(provider: .antigravity, preferences: preferences, read: { throw URLError(.notConnectedToInternet) })
        meter.report = report
        precondition(meter.entry?.window.label == "Gemini 3.8 Flash (High)")
        meter.selectedID = report.entries.first { $0.window.label == "Gemini 3.6 Flash (High)" }!.id
        meter.report = report
        precondition(meter.entry?.window.label == "Gemini 3.6 Flash (High)", "An explicit older-model selection survives refresh")
        meter.selectedID = nil
        precondition(DockHoverSummary(meter).lines.contains { $0.text.contains("Gemini 3.8 Flash") }, "Dock details name the automatically selected version")
        print("Antigravity version ties: current reported Flash, numeric ordering, unknowns and manual selection passed")
        return report
    }
}
