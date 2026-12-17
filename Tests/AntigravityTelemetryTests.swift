import Foundation

/// Synthetic, in-memory local RPC fixtures. Never reads an installed app or real account.
@main enum AntigravityTelemetryTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let since = now.addingTimeInterval(-300)
    static func check(_ condition: @autoclosure () -> Bool, _ message: String) { precondition(condition(), message) }
    static func json(_ value: Any) throws -> Data { try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) }
    static func time(_ offset: Double) -> String { ISO8601DateFormatter().string(from: now.addingTimeInterval(offset)) }
    static func status(account: String = "synthetic@example.test", plan: String = "Synthetic Pro", ambiguous: Bool = false, fraction: Double = 0.7) throws -> Data {
        var models: [[String: Any]] = [["label": "Synthetic Model (High)", "modelId": "opaque-id",
            "modelOrAlias": ["model": "MODEL_SYNTHETIC"], "quotaInfo": ["remainingFraction": fraction]]]
        if ambiguous { models.append(["label": "Synthetic Model (Low)", "modelOrAlias": ["model": "MODEL_SYNTHETIC"], "quotaInfo": [:]]) }
        return try json(["userStatus": ["email": account, "planStatus": ["planInfo": ["planName": plan]],
                                        "cascadeModelConfigData": ["clientModelConfigs": models]]])
    }
    static func summary(active: Bool = false, modified: Double = -10) -> [String: Any] {
        ["trajectoryId": "synthetic-trajectory", "stepCount": 3, "createdTime": time(-1_000),
         "lastModifiedTime": time(modified), "notFullyIdle": active, "summary": "SENSITIVE SUMMARY MUST NOT BE RETAINED"]
    }
    static func index(_ value: [String: Any]? = nil) throws -> Data {
        try json(["trajectorySummaries": ["synthetic-trajectory": value ?? summary()]])
    }
    static func generator(id: String = "synthetic-message", input: Any? = "50", output: Any? = "20", timestamp: String? = nil,
                          model: String = "MODEL_SYNTHETIC") -> [String: Any] {
        var usage: [String: Any] = ["messageId": id, "thinkingOutputTokens": "900", "responseOutputTokens": "800", "cacheReadTokens": "700"]
        usage["inputTokens"] = input; usage["outputTokens"] = output
        return ["chatModel": ["model": model, "modelDisplayName": "Synthetic Model (High)",
                "chatStartMetadata": ["createdAt": timestamp ?? time(-60)], "usage": usage,
                "promptDebugStr": "SENSITIVE PROMPT MUST NOT BE RETAINED", "messagePrompts": ["private content"]]]
    }

    final class RPC {
        var pages: [[String: Any]]
        var firstIndex: Data
        var finalIndex: Data
        var lastStatus: Data
        var listCalls = 0
        var offsets: [Int] = []
        var failMetadata = false
        var steps: Data?
        var stepCalls = 0
        init(pages: [[String: Any]], firstIndex: Data? = nil, finalIndex: Data? = nil, status: Data? = nil) throws {
            self.pages = pages
            self.firstIndex = try firstIndex ?? AntigravityTelemetryTests.index()
            self.finalIndex = finalIndex ?? self.firstIndex
            self.lastStatus = try status ?? AntigravityTelemetryTests.status()
        }
        func fetch(_ path: String, _ body: [String: Any]) async throws -> Data {
            if path == AntigravityClient.path { return lastStatus }
            if path == AntigravityTelemetry.stepsPath {
                check(body["stepOffset"] as? Int == 0 && body["disableRehydration"] as? Bool == true &&
                      body["verbosity"] as? Int == 2 && body["trajectoryVerbosity"] as? Int == 2,
                      "Step fallback uses the verified bounded read-only request")
                stepCalls += 1
                guard let steps else { throw AntigravityClientError.unreachable }
                return steps
            }
            if path == AntigravityTelemetry.listPath {
                check(body["excludeSubtrajectories"] as? Bool == false, "Subtrajectories must be included")
                listCalls += 1
                return listCalls == 1 ? firstIndex : finalIndex
            }
            check(path == AntigravityTelemetry.metadataPath && body["includeMessages"] as? Bool == false,
                  "Only allowlisted read-only RPCs without messages")
            check(body["cascadeId"] as? String != nil, "Trajectory ID required")
            if failMetadata { throw AntigravityClientError.unreachable }
            let offset = body["generatorMetadataOffset"] as! Int
            offsets.append(offset)
            let position = min(offsets.count - 1, pages.count - 1)
            return try json(pages[position])
        }
    }
    static func missingStart(id: String = "synthetic-message", index: UInt32 = 0) -> [String: Any] {
        var entry = generator(id: id)
        var model = entry["chatModel"] as! [String: Any]
        model.removeValue(forKey: "chatStartMetadata")
        entry["chatModel"] = model; entry["executionId"] = "synthetic-execution"; entry["stepIndices"] = [index]
        return entry
    }
    static func step(execution: String = "synthetic-execution", finished: String? = nil) -> [String: Any] {
        ["metadata": ["executionId": execution, "finishedGeneratingAt": finished ?? time(-40)],
         "userInput": ["text": "Sensitive step content must never be retained"]]
    }

    static func read(_ rpc: RPC, status supplied: Data? = nil) async throws -> AntigravityCalibrationRead {
        try await AntigravityClient.calibration(since: since, firstStatus: supplied ?? status(), through: now, fetch: rpc.fetch)
    }
    static func incomplete(_ rpc: RPC, status: Data? = nil) async throws {
        let result = try await read(rpc, status: status)
        check(!result.coverageComplete && result.samples.isEmpty, "Ambiguous intervals cannot retain usable samples")
        check(result.report.account != nil, "Telemetry failures keep the current quota report")
    }

    static func main() async throws {
        let rpc = try RPC(pages: [["generatorMetadata": [generator()]], ["generatorMetadata": [generator(id: "second")]], [:]])
        let result = try await read(rpc)
        check(result.coverageComplete && result.samples.count == 2 && rpc.offsets == [0, 1, 2], "Pages end only at an empty terminal offset")
        check(result.samples.allSatisfy { $0.tokens == 70 && $0.modelID == AntigravityUsage.modelID("Synthetic Model (High)") },
              "Token basis is input plus output and mapping preserves the exact quota variant")
        check(result.samples.allSatisfy { $0.messageID.count == 64 && !$0.messageID.contains("synthetic") }, "Only hashed IDs survive")
        check(result.sampledAt == now, "Calibration cutoff is tied to the first status observation")
        check(rpc.listCalls == 2, "Trajectory index is bracketed around pagination")

        var different = summary(); different["trajectoryId"] = "distinct-trajectory-id"
        let fallback = try RPC(pages: [["generatorMetadata": [missingStart()]], [:]], firstIndex: index(different))
        fallback.steps = try json(["steps": [step()]])
        let fallbackResult = try await read(fallback)
        check(fallbackResult.coverageComplete && fallbackResult.samples.first?.timestamp == now.addingTimeInterval(-40)
              && fallback.stepCalls == 1, "Distinct cascade ID and exact joined completion timestamp support live metadata shape")
        let badJoin = try RPC(pages: [["generatorMetadata": [missingStart()]], [:]])
        badJoin.steps = try json(["steps": [step(execution: "other-execution")]])
        try await incomplete(badJoin)
        let outOfBounds = try RPC(pages: [["generatorMetadata": [missingStart(index: 1)]], [:]])
        outOfBounds.steps = try json(["steps": [step()]])
        try await incomplete(outOfBounds)
        let missingFinish = try RPC(pages: [["generatorMetadata": [missingStart()]], [:]])
        missingFinish.steps = try json(["steps": [["metadata": ["executionId": "synthetic-execution", "createdAt": time(-40)]]]])
        try await incomplete(missingFinish)
        let futureFinish = try RPC(pages: [["generatorMetadata": [missingStart()]], [:]])
        futureFinish.steps = try json(["steps": [step(finished: time(10))]])
        try await incomplete(futureFinish)
        let oversizeSteps = try RPC(pages: [["generatorMetadata": [missingStart()]], [:]])
        oversizeSteps.steps = Data(repeating: 32, count: AntigravityTelemetry.maximumBytes + 1)
        try await incomplete(oversizeSteps)
        let capped = try RPC(pages: (0..<AntigravityTelemetry.maximumMetadataRequests).map {
            ["generatorMetadata": [missingStart(id: "synthetic-\($0)")]]
        } + [[:]])
        capped.steps = try json(["steps": [step()]])
        try await incomplete(capped)
        check(capped.offsets.count + capped.stepCalls == AntigravityTelemetry.maximumMetadataRequests,
              "Step and metadata RPCs share the same hard request cap")

        let duplicate = try RPC(pages: [["generatorMetadata": [generator(), generator()]], [:]])
        let duplicateResult = try await read(duplicate)
        check(duplicateResult.samples.count == 1, "Repeated message metadata is deduplicated")
        try await incomplete(RPC(pages: [["generatorMetadata": [generator()]]]))
        try await incomplete(RPC(pages: [["generatorMetadata": [generator(input: nil)]], [:]]))
        try await incomplete(RPC(pages: [["generatorMetadata": [generator(output: true)]], [:]]))
        try await incomplete(RPC(pages: [["generatorMetadata": [generator(input: "-1")]], [:]]))
        try await incomplete(RPC(pages: [["generatorMetadata": [generator(input: "9007199254740992")]], [:]]))
        try await incomplete(RPC(pages: [["generatorMetadata": [generator(id: "")]], [:]]))
        try await incomplete(RPC(pages: [["generatorMetadata": [generator(timestamp: "invalid")]], [:]]))
        try await incomplete(RPC(pages: [["generatorMetadata": [generator(model: "SYNTHETIC_UNKNOWN")]], [:]]))
        try await incomplete(RPC(pages: [["generatorMetadata": [generator()]], [:]]), status: status(ambiguous: true))
        try await incomplete(RPC(pages: [[:]], firstIndex: index(summary(active: true))))
        try await incomplete(RPC(pages: [[:]], firstIndex: index(summary(active: true, modified: -500))))
        try await incomplete(RPC(pages: [["generatorMetadata": [generator()]], [:]], finalIndex: index(summary(modified: -5))))
        try await incomplete(RPC(pages: [["generatorMetadata": [generator()]], [:]], status: status(account: "other@example.test")))
        try await incomplete(RPC(pages: [["generatorMetadata": [generator()]], [:]], status: status(plan: "Another Plan")))
        try await incomplete(RPC(pages: [["generatorMetadata": [generator()]], [:]], status: status(fraction: 0.6)))
        var changed = try JSONSerialization.jsonObject(with: status()) as! [String: Any]
        var changedUser = changed["userStatus"] as! [String: Any]
        var changedConfig = changedUser["cascadeModelConfigData"] as! [String: Any]
        var changedModels = changedConfig["clientModelConfigs"] as! [[String: Any]]
        changedModels[0]["modelOrAlias"] = ["model": "CHANGED_ENUM"]
        changedConfig["clientModelConfigs"] = changedModels; changedUser["cascadeModelConfigData"] = changedConfig; changed["userStatus"] = changedUser
        try await incomplete(RPC(pages: [["generatorMetadata": [generator()]], [:]], status: json(changed)))
        let originalReport = try AntigravityUsage.report(from: status())
        let remappedReport = try AntigravityUsage.report(from: json(changed))
        check(originalReport.antigravityMappingFingerprint?.count == 64 &&
              originalReport.antigravityMappingFingerprint != remappedReport.antigravityMappingFingerprint,
              "Changing an exact enum mapping changes its opaque scope fingerprint")
        let ambiguousReport = try AntigravityUsage.report(from: status(ambiguous: true))
        check(ambiguousReport.antigravityMappingFingerprint == nil,
              "A shared ambiguous enum cannot certify a mapping fingerprint")
        changedModels.append(["label": "Other Synthetic Model", "modelOrAlias": ["model": "SECOND_ENUM"], "quotaInfo": [:]])
        changedConfig["clientModelConfigs"] = changedModels; changedUser["cascadeModelConfigData"] = changedConfig; changed["userStatus"] = changedUser
        let firstOrder = try AntigravityUsage.report(from: json(changed)).antigravityMappingFingerprint
        changedConfig["clientModelConfigs"] = Array(changedModels.reversed()); changedUser["cascadeModelConfigData"] = changedConfig; changed["userStatus"] = changedUser
        let secondOrder = try AntigravityUsage.report(from: json(changed)).antigravityMappingFingerprint
        check(firstOrder != nil && firstOrder == secondOrder, "Mapping fingerprint is stable under response ordering")
        try await incomplete(RPC(pages: [["error": "unrecognized"]]))
        let failure = try RPC(pages: [[:]]); failure.failMetadata = true
        try await incomplete(failure)

        // Optional confirmation failures retain the first quota at its original cutoff,
        // but can never retain calibration samples or suppress task cancellation.
        for failure in ["transport", "malformed", "oversized", "cancelled"] {
            do {
                let fallback = try await AntigravityClient.calibration(since: since, firstStatus: status(), through: now) { path, _ in
                    guard path == AntigravityClient.path else { throw AntigravityClientError.unreachable }
                    switch failure {
                    case "transport": throw AntigravityClientError.unreachable
                    case "malformed": return Data("{}".utf8)
                    case "oversized": return Data(repeating: 32, count: AntigravityTelemetry.maximumBytes + 1)
                    default: throw CancellationError()
                    }
                }
                check(failure != "cancelled", "Explicit cancellation must propagate")
                check(fallback.report.entries == originalReport.entries && fallback.report.account == originalReport.account,
                      "Confirmation failure preserves identified first quota")
                check(fallback.sampledAt == now && fallback.samples.isEmpty && !fallback.coverageComplete,
                      "Unconfirmed telemetry retains no samples and does not advance the first read time")
            } catch is CancellationError { check(failure == "cancelled", "Only cancellation should propagate") }
        }

        let old = try RPC(pages: [["generatorMetadata": [generator(timestamp: time(-500), model: "UNKNOWN")]], [:]])
        let oldResult = try await read(old)
        check(oldResult.coverageComplete && oldResult.samples.isEmpty, "Usage before the prospective boundary is not attributed")
        let empty = try RPC(pages: [[:]], firstIndex: json([:]))
        let emptyResult = try await read(empty)
        check(emptyResult.coverageComplete && empty.offsets.isEmpty, "A valid empty protobuf map confirms no local trajectories")
        var many: [String: Any] = [:]
        for number in 0...AntigravityTelemetry.maximumTrajectories {
            var entry = summary(); entry["trajectoryId"] = "synthetic-\(number)"; many["synthetic-\(number)"] = entry
        }
        try await incomplete(RPC(pages: [[:]], firstIndex: json(["trajectorySummaries": many])))
        let oversize = try RPC(pages: [[:]], firstIndex: Data(repeating: 32, count: AntigravityTelemetry.maximumBytes + 1))
        try await incomplete(oversize)
        print("Antigravity telemetry passed: bounded pagination, settled coverage, account/plan binding, exact mapping, strict token basis, hashed deduplication, and unknown failure states.")
    }
}
