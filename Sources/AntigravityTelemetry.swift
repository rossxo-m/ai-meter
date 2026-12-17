import Foundation
import CryptoKit

/// A single account-bound quota read with prospective, local usage metadata only.
struct AntigravityCalibrationRead {
    let report: UsageReport
    let samples: [AntigravityCalibrationSample]
    let coverageComplete: Bool
    var sampledAt: Date? = nil
}

/// All decoding below is an allowlist. Prompt bodies, summaries, workspaces and tool data are
/// never decoded into a retained value. The HTTP body is discarded at the end of each read.
enum AntigravityTelemetry {
    static let maximumBytes = 4_194_304
    static let maximumTrajectories = 10
    static let maximumMetadata = 10_000
    static let maximumMetadataRequests = 10
    static let listPath = "/exa.language_server_pb.LanguageServerService/GetAllCascadeTrajectories"
    static let metadataPath = "/exa.language_server_pb.LanguageServerService/GetCascadeTrajectoryGeneratorMetadata"
    static let stepsPath = "/exa.language_server_pb.LanguageServerService/GetCascadeTrajectorySteps"
    typealias Fetch = (_ path: String, _ body: [String: Any]) async throws -> Data

    struct Batch {
        let samples: [AntigravityCalibrationSample]
        let coverageComplete: Bool
    }

    private struct Index: Decodable { let trajectorySummaries: [String: Summary]? }
    private struct Summary: Decodable, Equatable {
        let stepCount: UInt32?
        let trajectoryId: String?
        let lastModifiedTime: String?
        let createdTime: String?
        let hasActiveChildren: Bool?
        let notFullyIdle: Bool?
        let cloud: Bool?
    }
    private struct Metadata: Decodable { let generatorMetadata: [Generator]? }
    private struct Generator: Decodable {
        let chatModel: ChatModel?
        let executionId: String?
        let stepIndices: [UInt32]?
    }
    private struct Steps: Decodable { let steps: [Step]? }
    private struct Step: Decodable { let metadata: StepMetadata? }
    private struct StepMetadata: Decodable {
        let executionId: String?
        let finishedGeneratingAt: String?
    }
    private struct ChatModel: Decodable {
        let model: String?
        let chatStartMetadata: Start?
        let usage: Usage?
    }
    private struct Start: Decodable { let createdAt: String? }
    private struct Usage: Decodable {
        let inputTokens: Count?
        let outputTokens: Count?
        let messageId: String?
    }
    private struct Count: Decodable {
        let value: Double
        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let text = try? container.decode(String.self),
               text.range(of: #"^[0-9]+$"#, options: .regularExpression) != nil,
               let number = Double(text) { value = number }
            else { value = try container.decode(Double.self) }
            guard value.isFinite, value >= 0, value.rounded(.towardZero) == value,
                  value <= 9_007_199_254_740_991 else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid usage count")
            }
        }
    }

    /// Successful unpaged summary maps plus an empty terminal metadata offset establish bounded
    /// local coverage, not usage from other devices or a provider-certified full allowance.
    static func collect(since: Date, through: Date, status: Data, report: UsageReport,
                        fetch: Fetch) async -> Batch {
        do {
            let mapping = try ModelMapping(status: status, report: report)
            let before = try await index(fetch: fetch, since: since, through: through)
            guard before.count <= maximumTrajectories else { return incomplete() }
            var samples: [String: AntigravityCalibrationSample] = [:]
            var requests = 0
            for id in before.keys.sorted() {
                var offset = 0
                var steps: [Step]?
                var seenPages: Set<Data> = []
                while true {
                    guard requests < maximumMetadataRequests else { return incomplete() }
                    requests += 1
                    let body: [String: Any] = ["cascadeId": id, "generatorMetadataOffset": offset, "includeMessages": false]
                    let data = try await fetch(metadataPath, body)
                    guard data.count <= maximumBytes else { return incomplete() }
                    let metadata = try JSONDecoder().decode(Metadata.self, from: data)
                    let generators = metadata.generatorMetadata ?? []
                    guard metadata.generatorMetadata != nil || isEmptyObject(data) else { return incomplete() }
                    if generators.isEmpty { break }
                    guard offset + generators.count <= maximumMetadata else { return incomplete() }
                    // A server ignoring offset must not silently count the same page forever.
                    let fingerprint = Data(SHA256.hash(data: data))
                    guard seenPages.insert(fingerprint).inserted else { return incomplete() }
                    for generator in generators {
                        guard let model = generator.chatModel else { continue }
                        let observed: Date
                        if let direct = timestamp(model.chatStartMetadata?.createdAt) { observed = direct }
                        else {
                            if steps == nil {
                                guard requests < maximumMetadataRequests else { return incomplete() }
                                requests += 1
                                let stepBody: [String: Any] = ["cascadeId": id, "stepOffset": 0,
                                    "verbosity": 2, "trajectoryVerbosity": 2, "disableRehydration": true]
                                let data = try await fetch(stepsPath, stepBody)
                                guard data.count <= maximumBytes else { return incomplete() }
                                let response = try JSONDecoder().decode(Steps.self, from: data)
                                guard let metadataSteps = response.steps else { return incomplete() }
                                steps = metadataSteps
                            }
                            guard let completion = completed(generator, steps: steps ?? []) else { return incomplete() }
                            observed = completion
                        }
                        guard observed > since else { continue }
                        guard observed <= through, let sample = sample(model, timestamp: observed, mapping: mapping) else {
                            return incomplete()
                        }
                        if let previous = samples[sample.messageID] {
                            guard previous.modelID == sample.modelID, previous.timestamp == sample.timestamp,
                                  previous.tokens == sample.tokens else { return incomplete() }
                        } else { samples[sample.messageID] = sample }
                    }
                    offset += generators.count
                }
            }
            let after = try await index(fetch: fetch, since: since, through: through)
            guard before == after else { return incomplete() }
            return Batch(samples: samples.values.sorted { $0.timestamp < $1.timestamp }, coverageComplete: true)
        } catch { return incomplete() }
    }

    private static func index(fetch: Fetch, since: Date, through: Date) async throws -> [String: Summary] {
        let bytes = try await fetch(listPath, ["excludeSubtrajectories": false])
        guard bytes.count <= maximumBytes else { throw Invalid.telemetry }
        let index = try JSONDecoder().decode(Index.self, from: bytes)
        guard index.trajectorySummaries != nil || isEmptyObject(bytes) else { throw Invalid.telemetry }
        return try recent(index.trajectorySummaries ?? [:], since: since, through: through)
    }

    private static func isEmptyObject(_ data: Data) -> Bool {
        (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?.isEmpty == true
    }

    private static func incomplete() -> Batch { Batch(samples: [], coverageComplete: false) }

    private static func recent(_ summaries: [String: Summary], since: Date, through: Date) throws -> [String: Summary] {
        var result: [String: Summary] = [:]
        for (id, summary) in summaries {
            guard !id.isEmpty, id.utf8.count <= 512, (summary.trajectoryId?.utf8.count ?? 0) <= 512,
                  let modified = timestamp(summary.lastModifiedTime), let created = timestamp(summary.createdTime),
                  created <= modified, modified <= through else { throw Invalid.telemetry }
            // A baseline must not form during an invocation that started before `since`.
            guard summary.hasActiveChildren != true, summary.notFullyIdle != true else { throw Invalid.telemetry }
            guard modified > since else { continue }
            // Cloud histories cannot demonstrate complete local usage coverage.
            guard summary.cloud != true else { throw Invalid.telemetry }
            result[id] = summary
        }
        return result
    }

    /// Generator indices and exact execution identity establish provenance; timestamps come from
    /// finalized step metadata, never the trajectory summary or a fabricated observation time.
    private static func completed(_ generator: Generator, steps: [Step]) -> Date? {
        guard let execution = generator.executionId, !execution.isEmpty, execution.utf8.count <= 512,
              let indices = generator.stepIndices, !indices.isEmpty, indices.count <= maximumMetadata,
              Set(indices).count == indices.count else { return nil }
        var latest: Date?
        for index in indices {
            guard Int(index) < steps.count, let metadata = steps[Int(index)].metadata,
                  metadata.executionId == execution, let finished = timestamp(metadata.finishedGeneratingAt) else { return nil }
            latest = max(latest ?? finished, finished)
        }
        return latest
    }

    private static func sample(_ model: ChatModel, timestamp: Date, mapping: ModelMapping) -> AntigravityCalibrationSample? {
        guard let usage = model.usage, let input = usage.inputTokens?.value, let output = usage.outputTokens?.value,
              input + output > 0, input + output <= 9_007_199_254_740_991,
              let modelID = mapping.resolve(model.model) else { return nil }
        // messageId is the provider's stable deduplication key. A responseId fallback has not been
        // demonstrated stable across retries, so missing message IDs keep coverage unknown.
        guard let message = usage.messageId, !message.isEmpty, message.utf8.count <= 512 else { return nil }
        let hash = SHA256.hash(data: Data(("antigravity/message/" + message).utf8))
            .map { String(format: "%02x", $0) }.joined()
        // Thinking, response-output and cache fields may overlap; input + output is the sole basis.
        return AntigravityCalibrationSample(modelID: modelID, timestamp: timestamp, tokens: input + output, messageID: hash)
    }

    private static func timestamp(_ text: String?) -> Date? {
        guard let text, text.utf8.count <= 64, text.contains("T"), let seconds = parseTimestamp(text), seconds.isFinite else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    static func mappingFingerprint(_ status: Data, report: UsageReport) -> String? {
        guard let mapping = try? ModelMapping(status: status, report: report),
              mapping.ids.values.allSatisfy({ $0.count == 1 }),
              Set(mapping.labels.keys) == Set(report.entries.map(\.id)),
              let canonical = try? JSONSerialization.data(withJSONObject: mapping.labels.mapValues { $0.sorted() }, options: [.sortedKeys]) else {
            return nil
        }
        return SHA256.hash(data: canonical).map { String(format: "%02x", $0) }.joined()
    }

    static func mappingMatches(_ before: Data, _ after: Data, report: UsageReport) -> Bool {
        guard let first = try? ModelMapping(status: before, report: report),
              let second = try? ModelMapping(status: after, report: report) else { return false }
        return first == second
    }

    private struct ModelMapping: Equatable {
        var ids: [String: Set<String>] = [:]
        var labels: [String: Set<String>] = [:]
        init(status: Data, report: UsageReport) throws {
            guard status.count <= maximumBytes,
                  let root = try JSONSerialization.jsonObject(with: status) as? [String: Any],
                  let user = root["userStatus"] as? [String: Any],
                  let configuration = user["cascadeModelConfigData"] as? [String: Any],
                  let models = configuration["clientModelConfigs"] as? [[String: Any]] else { throw Invalid.telemetry }
            let allowed = Set(report.entries.map(\.id))
            for model in models {
                guard model["quotaInfo"] is [String: Any], let label = model["label"] as? String,
                      allowed.contains(AntigravityUsage.modelID(label)) else { continue }
                let source = model["modelOrAlias"] as? [String: Any]
                let aliases = [source?["model"] as? String].compactMap { $0 }
                for alias in aliases where !alias.isEmpty && alias.utf8.count <= 512 {
                    ids[alias, default: []].insert(AntigravityUsage.modelID(label))
                    labels[AntigravityUsage.modelID(label), default: []].insert(alias)
                }
            }
            guard !ids.isEmpty else { throw Invalid.telemetry }
        }
        func resolve(_ model: String?) -> String? {
            guard let model, model.utf8.count <= 512, let candidates = ids[model], candidates.count == 1 else { return nil }
            return candidates.first
        }
    }
    private enum Invalid: Error { case telemetry }
}
