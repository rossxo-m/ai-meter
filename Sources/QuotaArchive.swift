import Foundation
import Combine
import CryptoKit

/// Display-only history. Nothing in this archive is consumed by quota, cadence, routing or sync.
struct QuotaArchiveState: Codable, Equatable {
    var version = 1
    var samples: [String: [String: [BurnHistory.Sample]]] = [:]
    var recovered: [QuotaRecoveredSeries] = []
    static let maximumBytes = 64 * 1_024 * 1_024
    static let maximumPoints = 250_000

    mutating func merge(_ incoming: [String: [String: [BurnHistory.Sample]]], now: Date) {
        for (owner, windows) in samples {
            for (window, points) in windows {
                samples[owner]?[window] = points.filter { Self.valid($0, now: now) }
            }
        }
        for (owner, windows) in incoming {
            for (window, additions) in windows {
                let existing = samples[owner]?[window] ?? []
                var unique = Dictionary(existing.map { ($0.time, $0) }, uniquingKeysWith: { _, last in last })
                for sample in additions where Self.valid(sample, now: now) { unique[sample.time] = sample }
                samples[owner, default: [:]][window] = unique.values.filter { Self.valid($0, now: now) }.sorted { $0.time < $1.time }
            }
        }
    }

    static func valid(_ sample: BurnHistory.Sample, now: Date) -> Bool {
        sample.time.timeIntervalSince1970.isFinite && sample.time <= now && now.timeIntervalSince(sample.time) < 400 * 86_400 &&
        sample.used.isFinite && (0...100).contains(sample.used) && (sample.resetsAt?.isFinite ?? true)
    }

    mutating func pruneRecovered(now: Date) {
        for index in recovered.indices {
            recovered[index].points = recovered[index].points.filter {
                Self.valid(.init(time: $0.date, used: $0.used, resetsAt: $0.reset), now: now)
            }
            recovered[index].estimatedPoints = recovered[index].estimatedPoints.filter {
                Self.valid(.init(time: $0.date, used: $0.used, resetsAt: nil), now: now)
            }
        }
        recovered.removeAll { $0.points.isEmpty }
    }

    var estimateCount: Int { recovered.reduce(0) { $0 + $1.estimatedPoints.count } }
    var pointCount: Int {
        samples.values.reduce(0) { $0 + $1.values.reduce(0) { $0 + $1.count } } +
        recovered.reduce(0) { $0 + $1.points.count + $1.estimatedPoints.count }
    }

    mutating func mergeRecovery(_ result: QuotaRecoveryResult) {
        var byID = Dictionary(recovered.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        for row in result.series {
            guard let old = byID[row.id] else { byID[row.id] = row; continue }
            var merged = row
            merged.points = Array(Set(old.points + row.points)).sorted { ($0.date, $0.used, $0.reset ?? -1) < ($1.date, $1.used, $1.reset ?? -1) }
            merged.estimatedPoints = Array(Set(old.estimatedPoints + row.estimatedPoints)).sorted { ($0.date, $0.segment, $0.used) < ($1.date, $1.segment, $1.used) }
            byID[row.id] = merged
        }
        recovered = byID.values.sorted { $0.id < $1.id }
    }
}

struct QuotaArchiveSeries: Identifiable {
    let id: String
    let provider: Provider
    let title: String
    let provenance: String
    let minutes: Int?
    let samples: [BurnHistory.Sample]
    var estimates: [QuotaEstimatedPoint] = []

    /// Separate the plan suffix before labeling an identity or fitting a reference.
    /// Plan changes must not change the displayed identity of the same account.
    static func accountPlan(_ owner: String) -> (identity: String, plan: String)? {
        let parts = owner.split(separator: "/", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, ["account-v2", "cursor-account-v1"].contains(String(parts[0])) else { return nil }
        var body = String(parts[2]), fields = 3
        if body.hasPrefix("claude-owner-v1/") { body.removeFirst("claude-owner-v1/".count); fields = 2 }
        else if body.hasPrefix("cursor-subject-v1/") { body.removeFirst("cursor-subject-v1/".count); fields = 1 }
        var bytes = ArraySlice(body.utf8)
        func consumeField() -> String? {
            guard let colon = bytes.firstIndex(of: 58), colon > bytes.startIndex,
                  let count = Int(String(decoding: bytes[..<colon], as: UTF8.self)), count >= 0,
                  count <= bytes.distance(from: colon + 1, to: bytes.endIndex) else { return nil }
            let end = colon + 1 + count
            guard let value = String(bytes: bytes[(colon + 1)..<end], encoding: .utf8) else { return nil }
            bytes = bytes[end...]
            return value
        }
        for _ in 0..<fields { guard consumeField() != nil else { return nil } }
        guard bytes.first == 47 else { return nil }
        let identityLength = owner.utf8.count - bytes.count
        bytes = bytes.dropFirst()
        guard let plan = consumeField(), bytes.isEmpty else { return nil }
        return (String(decoding: owner.utf8.prefix(identityLength), as: UTF8.self), plan)
    }

    static func rows(_ state: QuotaArchiveState) -> [Self] {
        var rows: [Self] = []
        for (owner, windows) in state.samples {
            let parts = owner.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            let provider = parts.first.flatMap(Provider.init(rawValue:)) ?? parts.dropFirst().first.flatMap(Provider.init(rawValue:))
            guard let provider else { continue }
            let identified = (owner.hasPrefix("account-v2/") && (provider != .claude || owner.hasPrefix("account-v2/claude/claude-owner-v1/"))) || owner.hasPrefix("cursor-account-v1/")
            let knownPlan = accountPlan(owner)?.plan.isEmpty == false
            let legacy = owner.hasPrefix("account/")
            let ownerLabel = label(owner, provider: provider)
            for (window, samples) in windows where !samples.isEmpty {
                let components = window.components(separatedBy: "/minutes:")
                let minutes = components.count == 2 ? Int(components[1]) : nil
                let period = RateLimitWindow(usedPercent: nil, windowDurationMins: minutes, resetsAt: nil).label
                let name = components[0].replacingOccurrences(of: "/", with: " · ")
                rows.append(Self(id: owner + "|" + window, provider: provider,
                    title: ownerLabel + " · " + name + " · " + period,
                    provenance: identified ? (knownPlan ? "Saved quota readings · original account and plan series" : "Saved quota readings · original account · plan unknown") :
                        legacy ? "Earlier account readings · plan and organization unverified" : "Earlier provider readings · account unverified",
                    minutes: minutes, samples: samples))
            }
        }
        for row in state.recovered {
            guard let provider = Provider(rawValue: row.provider.rawValue) else { continue }
            rows.append(Self(id: "recovered/" + row.id, provider: provider, title: row.title,
                provenance: "Recovered local readings · account unverified · receipt times, not live quota",
                minutes: row.windowMinutes, samples: row.points.map { .init(time: $0.date, used: $0.used, resetsAt: $0.reset) },
                estimates: row.estimatedPoints))
        }
        return rows.sorted {
            let a = $0.samples.last?.time ?? .distantPast, b = $1.samples.last?.time ?? .distantPast
            return a == b ? $0.id < $1.id : a > b
        }
    }

    /// Length-prefixed identity fields are decoded for local display only; never infer ownership.
    private static func label(_ owner: String, provider: Provider) -> String {
        let prefix = owner.components(separatedBy: "/")
        guard prefix.count >= 3 else { return provider.name + " · account unverified" }
        var identity = Array(prefix[2].utf8), labels: [String] = []
        while let colon = identity.firstIndex(of: 58), colon > 0,
              let count = Int(String(decoding: identity[..<colon], as: UTF8.self)), count >= 0, count <= 512,
              identity.count >= colon + 1 + count {
            let start = colon + 1
            let text = String(decoding: identity[start..<(start + count)], as: UTF8.self)
            if !text.isEmpty { labels.append(text) }
            identity.removeFirst(start + count)
        }
        if labels.isEmpty {
            let stableIdentity = accountPlan(owner)?.identity ?? owner
            let shortID = SHA256.hash(data: Data(stableIdentity.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
            labels = [provider.name, prefix[2].hasPrefix("claude") ? "organization " + shortID : "saved identity " + shortID]
        }
        if let plan = accountPlan(owner)?.plan, !plan.isEmpty, prefix.count >= 4 {
            labels.append(plan)
        }
        return labels.joined(separator: " · ")
    }
}

@MainActor final class QuotaArchiveStore: ObservableObject {
    @Published private(set) var series: [QuotaArchiveSeries] = []
    @Published private(set) var status = "Loading saved quota archive…"
    @Published private(set) var recovering = false
    @Published private(set) var recoveryStatus: String?
    private let worker: Worker
    private var lastPublication: UInt64 = 0
    var publicationRevision: UInt64 { lastPublication }

    init(url: URL?) {
        worker = Worker(url: url)
        capture([:])
    }

    func capture(_ samples: [String: [String: [BurnHistory.Sample]]], now: Date = Date()) {
        worker.submit(samples, now: now) { [weak self] update in
            Task { @MainActor in self?.publish(update) }
        }
    }

    func recover(home: URL = FileManager.default.homeDirectoryForCurrentUser, maximumBytes: Int = 64 * 1_024 * 1_024) {
        guard !recovering else { return }
        recovering = true
        recoveryStatus = "Reading local quota metadata…"
        worker.recover(home: home, maximumBytes: maximumBytes) { [weak self] update in
            Task { @MainActor in
                guard let self else { return }
                self.recovering = false
                self.publish(update)
                self.recoveryStatus = update.recovery
            }
        }
    }

    func flush() { worker.flush() }
    private func publish(_ update: Publication) {
        guard update.revision >= lastPublication else { return }
        lastPublication = update.revision
        series = update.rows
        status = update.issue ?? "\(update.observed.formatted()) saved readings · \(update.estimates.formatted()) estimates · up to 400 days · local only"
    }

    private struct Publication {
        let revision: UInt64
        let rows: [QuotaArchiveSeries]
        let observed: Int
        let estimates: Int
        let issue: String?
        var recovery: String? = nil
    }

    private final class Worker: @unchecked Sendable {
        let url: URL?
        let queue = DispatchQueue(label: "ai-meter.quota-archive", qos: .utility)
        var state = QuotaArchiveState()
        var revision: UInt64 = 0
        var loaded = false
        var readFailed = false
        var saveFailed = false
        private let lock = NSLock()
        private var pending: (samples: [String: [String: [BurnHistory.Sample]]], now: Date, completion: Completion)?
        private var draining = false
        init(url: URL?) { self.url = url }
        typealias Completion = @Sendable (Publication) -> Void

        // Keep only the newest incoming snapshot while a write is in progress.
        func submit(_ samples: [String: [String: [BurnHistory.Sample]]], now: Date, completion: @escaping Completion) {
            lock.lock()
            pending = (samples, now, completion)
            if !draining { draining = true; queue.async { self.drain() } }
            lock.unlock()
        }
        private func drain() {
            while true {
                lock.lock()
                guard let next = pending else { draining = false; lock.unlock(); return }
                pending = nil
                lock.unlock()
                load()
                var candidate = state
                candidate.merge(next.samples, now: next.now)
                candidate.pruneRecovered(now: next.now)
                next.completion(commit(candidate))
            }
        }
        private func commit(_ candidate: QuotaArchiveState) -> Publication {
            let issue: String?
            if candidate.pointCount > QuotaArchiveState.maximumPoints {
                issue = "Quota archive is full (250,000 points). Earlier saved history preserved; additional readings were not archived."
            } else if candidate == state {
                issue = saveFailed || readFailed ? save() : nil
            } else {
                state = candidate
                issue = save()
            }
            revision &+= 1
            return Publication(revision: revision, rows: QuotaArchiveSeries.rows(state), observed: state.pointCount - state.estimateCount,
                               estimates: state.estimateCount, issue: issue)
        }
        func recover(home: URL, maximumBytes: Int, completion: @escaping Completion) {
            queue.async {
                self.load()
                let now = Date()
                let result = QuotaLogRecovery.recover(home: home, maximumBytes: maximumBytes, now: now)
                var candidate = self.state
                candidate.mergeRecovery(result)
                candidate.pruneRecovered(now: now)
                var publication = self.commit(candidate)
                publication.recovery = "Recovered \(result.series.reduce(0) { $0 + $1.points.count }) local quota readings; \(result.filesRead) files, \(result.bytesRead / 1_024 / 1_024) MiB read. " +
                    (result.isPartial ? "Partial recovery: byte/file limits or unreadable records left gaps. " : "") +
                    "\(result.invalidRecords) invalid records; \(result.unreadableFiles) unreadable files."
                completion(publication)
            }
        }
        func flush() { queue.sync {} }
        private func load() {
            guard !loaded else { return }
            loaded = true
            guard let url, FileManager.default.fileExists(atPath: url.path) else { return }
            do {
                let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max
                guard size <= QuotaArchiveState.maximumBytes else { throw CocoaError(.fileReadTooLarge) }
                let data = try Data(contentsOf: url)
                let decoded = try PropertyListDecoder().decode(QuotaArchiveState.self, from: data)
                guard decoded.version == 1, decoded.pointCount <= QuotaArchiveState.maximumPoints else { throw CocoaError(.fileReadCorruptFile) }
                state = decoded
            } catch { readFailed = true }
        }
        private func save() -> String? {
            guard !readFailed else { return "Saved quota archive could not be read. Existing file preserved; new archive readings are not saved. Restart after repairing the file to retry." }
            guard let url else { return nil }
            do {
                guard state.pointCount <= QuotaArchiveState.maximumPoints else { throw CocoaError(.fileWriteOutOfSpace) }
                let encoder = PropertyListEncoder(); encoder.outputFormat = .binary
                let data = try encoder.encode(state)
                guard data.count <= QuotaArchiveState.maximumBytes else { throw CocoaError(.fileWriteOutOfSpace) }
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                let temporary = url.deletingLastPathComponent().appendingPathComponent(".quota-archive-\(UUID().uuidString).tmp")
                defer { try? FileManager.default.removeItem(at: temporary) }
                guard FileManager.default.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else { throw CocoaError(.fileWriteUnknown) }
                if FileManager.default.fileExists(atPath: url.path) {
                    _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
                } else { try FileManager.default.moveItem(at: temporary, to: url) }
                saveFailed = false
                return nil
            } catch { saveFailed = true; return "Quota archive could not be saved (64 MiB / 250,000 point limit or disk error). Previous saved file preserved." }
        }
    }
}
