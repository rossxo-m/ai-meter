import Foundation
import Observation
import Security
import Darwin

enum PeerAddress {
    static func canonical(_ text: String) -> String? { PhonePairingCode.canonicalHost(text) }
    static func validToken(_ text: String) -> String? { PhonePairingCode.validToken(text) }
}

enum PeerFailure: LocalizedError {
    case invalidHost, missingToken, invalidToken, differentToken, unauthorized, unavailable, invalidSnapshot, tooLarge, olderSnapshot
    case futureSnapshot, cacheRead, cacheWrite

    var errorDescription: String? {
        switch self {
        case .invalidHost: "Enter the device's full Tailscale HTTPS name (ending in .ts.net)."
        case .missingToken: "Enter the shared AI Meter sync token."
        case .invalidToken: "The sync token must contain exactly 64 hexadecimal characters (32 bytes)."
        case .differentToken: "This device uses a different sync token. All paired devices must share one token."
        case .unauthorized: "The device rejected the sync token."
        case .unavailable: "AI Meter did not respond on this tailnet device."
        case .invalidSnapshot: "The device returned an unsupported AI Meter snapshot."
        case .olderSnapshot: "Older snapshot ignored; keeping the newer reading and retained history."
        case .futureSnapshot: "The device's snapshot is dated too far in the future. Check its clock and try again."
        case .cacheRead: "Saved readings could not be opened. Unlock this phone and try again."
        case .cacheWrite: "The new reading could not be saved. Keeping the last saved reading; try again."
        case .tooLarge: "The snapshot is larger than this viewer accepts."
        }
    }
}

enum PeerCache {
    #if !os(macOS)
    static let stagingWriteOptions: Data.WritingOptions = [.withoutOverwriting, .completeFileProtection]
    #endif
    static func excludeFromBackup(_ url: URL) throws {
        var file = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try file.setResourceValues(values)
    }

    /// Prepare privacy attributes before replacing the last good cache. Failures only remove staging data.
    static func write(_ data: Data, to destination: URL,
                      exclude: (URL) throws -> Void = excludeFromBackup) throws {
        let directory = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try exclude(directory)
        let staged = directory.appendingPathComponent(".readings-\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: staged) }
        try writeStagingData(data, to: staged)
        try exclude(staged)
        // Same-directory rename atomically preserves the staged inode's protection and backup attributes.
        guard rename(staged.path, destination.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private static func writeStagingData(_ data: Data, to staged: URL) throws {
        #if os(macOS)
        // The macOS host harness tests synthetic caches without requiring Data Protection keys.
        // Create privately and exclusively; propagate every write/close failure before publication.
        let descriptor = open(staged.path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        guard fchmod(descriptor, 0o600) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        try file.write(contentsOf: data)
        try file.close()
        #else
        // iOS, including simulator builds, requires complete protection. Never downgrade on error.
        try data.write(to: staged, options: stagingWriteOptions)
        #endif
    }
}

enum SyncSecret {
    // Keep the existing Keychain service for upgrades using the same bundle ID.
    private static let service = Bundle.main.bundleIdentifier ?? "com.example.aimeter.phone"
    private static let account = "sync-token"

    static func read() -> String? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service, kSecAttrAccount as String: account,
                                    kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data, let text = String(data: data, encoding: .utf8) else { return nil }
        return PeerAddress.validToken(text)
    }

    static func save(_ token: String) throws {
        guard let token = PeerAddress.validToken(token) else { throw PeerFailure.invalidToken }
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service, kSecAttrAccount as String: account,
                                    kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                                    kSecValueData as String: Data(token.utf8)]
        let result = SecItemAdd(query as CFDictionary, nil)
        if result == errSecDuplicateItem {
            let selector: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                           kSecAttrService as String: service, kSecAttrAccount as String: account]
            guard SecItemUpdate(selector as CFDictionary, [kSecValueData as String: Data(token.utf8)] as CFDictionary) == errSecSuccess
            else { throw PeerFailure.unavailable }
        } else if result != errSecSuccess { throw PeerFailure.unavailable }
    }

    static func delete() {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service, kSecAttrAccount as String: account]
        SecItemDelete(query as CFDictionary)
    }
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

struct PeerClient {
    init() {}

    func fetch(host: String, token: String) async throws -> MeterSnapshot {
        guard let host = PeerAddress.canonical(host),
              let url = URL(string: "https://\(host)/v1/snapshot") else { throw PeerFailure.invalidHost }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 6
        configuration.timeoutIntervalForResource = 8
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 6)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response): (Data, URLResponse)
        do { (data, response) = try await session.data(for: request) }
        catch { throw PeerFailure.unavailable }
        guard let response = response as? HTTPURLResponse else { throw PeerFailure.unavailable }
        if response.statusCode == 401 { throw PeerFailure.unauthorized }
        guard response.statusCode == 200 else { throw PeerFailure.unavailable }
        guard data.count <= 16 * 1024 * 1024 else { throw PeerFailure.tooLarge }
        guard let snapshot = try? JSONDecoder().decode(MeterSnapshot.self, from: data),
              snapshot.schema == "ai-meter.snapshot/1", snapshot.hasValidDayHistory, !snapshot.device.id.isEmpty,
              MeterDate.parse(snapshot.generatedAt) != nil else { throw PeerFailure.invalidSnapshot }
        return snapshot
    }
}

@MainActor @Observable final class PeerStore {
    private(set) var hosts: [String]
    private(set) var saved: [SavedPeer]
    private(set) var errors: [String: String] = [:]
    private(set) var isRefreshing = false
    private let fetchSnapshot: (String, String) async throws -> MeterSnapshot
    private let readToken: () -> String?
    private let saveToken: (String) throws -> Void
    private let deleteToken: () -> Void
    private let preferences: UserDefaults
    private let cacheURL: URL
    private let readCache: (URL) throws -> Data
    private let writeCache: (Data, URL) throws -> Void
    private var needsCacheReload = true
    private(set) var loadingHistory = true
    private var cacheReadTask: Task<[SavedPeer], Error>?
    private let legacyCacheURL: URL?
    private var lastRefreshAttempt: Date?
    private let clock: () -> Date
    static let refreshInterval: TimeInterval = 120
    /// Match Windows' five-minute transport tolerance; quota freshness still uses provider read times.
    static let maximumClockSkew: TimeInterval = 300
    private var removalEpoch: [String: UInt64] = [:]
    @ObservationIgnored private var savedRevision = 0
    @ObservationIgnored private var cachedOverview: (savedRevision: Int, epochSecond: Int64, overview: MeterOverview)?

    init(preferences: UserDefaults = .standard, cacheURL: URL? = nil, legacyCacheURL: URL? = nil,
         fetchSnapshot: @escaping (String, String) async throws -> MeterSnapshot = { try await PeerClient().fetch(host: $0, token: $1) },
         readToken: @escaping () -> String? = { SyncSecret.read() },
         saveToken: @escaping (String) throws -> Void = { try SyncSecret.save($0) },
         deleteToken: @escaping () -> Void = { SyncSecret.delete() },
         clock: @escaping () -> Date = { Date() },
         readCache: @escaping (URL) throws -> Data = { try Data(contentsOf: $0) },
         writeCache: @escaping (Data, URL) throws -> Void = { try PeerCache.write($0, to: $1) }) {
        self.clock = clock
        self.preferences = preferences
        self.fetchSnapshot = fetchSnapshot
        self.readToken = readToken
        self.saveToken = saveToken
        self.deleteToken = deleteToken
        self.readCache = readCache
        self.writeCache = writeCache
        hosts = preferences.stringArray(forKey: "ai-meter-phone-peers") ?? []
        self.cacheURL = cacheURL ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AI Meter/last-readings.day-v1.json")
        self.legacyCacheURL = legacyCacheURL
            ?? (cacheURL == nil ? self.cacheURL.deletingLastPathComponent().appendingPathComponent("last-readings.json") : nil)
        saved = []
        Task { [weak self] in
            guard let self else { return }
            do { try await self.restoreCache() }
            catch { for host in self.hosts { self.errors[host] = PeerFailure.cacheRead.localizedDescription } }
        }
    }

    func overview(now: Date) -> MeterOverview {
        let currentSaved = saved
        let epochSecond = Int64(now.timeIntervalSince1970)
        if let cached = cachedOverview, cached.savedRevision == savedRevision, cached.epochSecond == epochSecond {
            return cached.overview
        }
        let built = MeterOverview(peers: currentSaved, now: now)
        cachedOverview = (savedRevision, epochSecond, built)
        return built
    }
    var hasToken: Bool { readToken() != nil }

    func add(host rawHost: String, token rawToken: String) async throws {
        if needsCacheReload { try await restoreCache() }
        guard let host = PeerAddress.canonical(rawHost) else { throw PeerFailure.invalidHost }
        let token = rawToken.isEmpty ? readToken() : PeerAddress.validToken(rawToken)
        guard let token else { throw rawToken.isEmpty ? PeerFailure.missingToken : PeerFailure.invalidToken }
        if !hosts.isEmpty, let existing = readToken(), existing != token { throw PeerFailure.differentToken }
        let epoch = removalEpoch[host, default: 0]
        let snapshot = try await fetchSnapshot(host, token)
        guard removalEpoch[host, default: 0] == epoch else { throw PeerFailure.unavailable }
        let reading = try retainingHistory(SavedPeer(host: host, fetchedAt: clock(), snapshot: snapshot), in: saved)
        try saveToken(token)
        try update(reading)
        if !hosts.contains(host) { hosts.append(host) }
        preferences.set(hosts, forKey: "ai-meter-phone-peers")
        errors.removeValue(forKey: host)
    }

    func refreshIfDue() async {
        if let lastRefreshAttempt {
            let elapsed = clock().timeIntervalSince(lastRefreshAttempt)
            guard elapsed < 0 || elapsed >= Self.refreshInterval else { return }
        }
        await refresh()
    }

    func refresh() async {
        guard !isRefreshing, !hosts.isEmpty else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        lastRefreshAttempt = clock()
        if needsCacheReload {
            do { try await restoreCache() }
            catch {
                for host in hosts { errors[host] = PeerFailure.cacheRead.localizedDescription }
                return
            }
        }
        guard let token = readToken() else {
            for host in hosts { errors[host] = "Sync token unavailable; pair this device again." }
            return
        }
        var outcomes: [(host: String, epoch: UInt64, reading: SavedPeer?, error: String?)] = []
        outcomes.reserveCapacity(hosts.count)
        await withTaskGroup(of: (String, UInt64, SavedPeer?, String?).self) { group in
            for host in hosts {
                let epoch = removalEpoch[host, default: 0]
                group.addTask { [fetchSnapshot, clock] in
                    do {
                        let snapshot = try await fetchSnapshot(host, token)
                        return (host, epoch, SavedPeer(host: host, fetchedAt: clock(), snapshot: snapshot), nil)
                    } catch {
                        return (host, epoch, nil, error.localizedDescription)
                    }
                }
            }
            for await (host, epoch, reading, error) in group {
                guard !Task.isCancelled else { continue }
                outcomes.append((host, epoch, reading, error))
            }
        }
        guard !Task.isCancelled else { return }
        var candidate = saved
        var acceptedHosts: [String] = []
        for (host, epoch, reading, error) in outcomes {
            guard hosts.contains(host), removalEpoch[host, default: 0] == epoch else { continue }
            if let reading {
                do {
                    let retained = try retainingHistory(reading, in: candidate)
                    candidate = replacing(retained, in: candidate)
                    acceptedHosts.append(host)
                } catch { errors[host] = error.localizedDescription }
            } else { errors[host] = error ?? "Device unavailable" }
        }
        guard !acceptedHosts.isEmpty else { return }
        do {
            try persist(candidate)
            saved = candidate
            savedRevision &+= 1
            for host in acceptedHosts { errors.removeValue(forKey: host) }
        } catch {
            for host in acceptedHosts { errors[host] = error.localizedDescription }
        }
    }

    func remove(host: String) {
        removalEpoch[host, default: 0] &+= 1
        hosts.removeAll { $0 == host }
        saved.removeAll { $0.host == host }
        savedRevision &+= 1
        errors.removeValue(forKey: host)
        preferences.set(hosts, forKey: "ai-meter-phone-peers")
        if hosts.isEmpty { deleteToken() }
        // Removed hosts are filtered on reload even if their cache was temporarily unreadable.
        guard !needsCacheReload else { return }
        do { try persist(saved) }
        catch { for host in hosts { errors[host] = PeerFailure.cacheWrite.localizedDescription } }
    }

    private func retainingHistory(_ reading: SavedPeer, in existing: [SavedPeer]) throws -> SavedPeer {
        guard reading.snapshot.hasValidDayHistory, reading.snapshot.hasValidCoverage(through: reading.fetchedAt),
              let generation = MeterDate.parse(reading.snapshot.generatedAt),
              !reading.snapshot.device.id.isEmpty else { throw PeerFailure.invalidSnapshot }
        guard generation <= reading.fetchedAt.addingTimeInterval(Self.maximumClockSkew) else {
            throw PeerFailure.futureSnapshot
        }
        let previous = existing.filter { $0.snapshot.device.id == reading.snapshot.device.id }
            .sorted { (orderingGeneration($0, at: reading.fetchedAt) ?? .distantPast, $0.fetchedAt)
                < (orderingGeneration($1, at: reading.fetchedAt) ?? .distantPast, $1.fetchedAt) }
        var archive: MeterSnapshot?
        for peer in previous {
            guard orderingGeneration(peer, at: reading.fetchedAt).map({ $0 <= generation }) ?? true else {
                throw PeerFailure.olderSnapshot
            }
            archive = peer.snapshot.quarantiningFutureCoverage(through: reading.fetchedAt)
                .retainingActivity(from: archive)
        }
        return SavedPeer(host: reading.host, fetchedAt: reading.fetchedAt,
                         snapshot: reading.snapshot.retainingActivity(from: archive).quarantiningFutureCoverage(through: reading.fetchedAt))
    }

    /// A legacy impossible generation must not block recovery, including after the phone's own clock correction.
    private func orderingGeneration(_ peer: SavedPeer, at now: Date) -> Date? {
        guard let generation = MeterDate.parse(peer.snapshot.generatedAt),
              generation <= min(peer.fetchedAt, now).addingTimeInterval(Self.maximumClockSkew) else { return nil }
        return generation
    }

    private func replacing(_ reading: SavedPeer, in existing: [SavedPeer]) -> [SavedPeer] {
        var next = existing.filter {
            $0.host != reading.host && !($0.snapshot.device.id == reading.snapshot.device.id &&
                orderingGeneration($0, at: reading.fetchedAt) == nil)
        }
        next.append(reading)
        return next
    }

    private func update(_ reading: SavedPeer) throws {
        let next = replacing(reading, in: saved)
        try persist(next)
        saved = next
        savedRevision &+= 1
    }

    /// One shared utility read; additions/refreshes await it before publishing,
    /// and removals are applied by filtering the current host set after it finishes.
    private func restoreCache() async throws {
        if cacheReadTask == nil {
            let url = cacheURL, legacy = legacyCacheURL, read = readCache
            cacheReadTask = Task.detached(priority: .utility) {
                func decode(_ url: URL) throws -> [SavedPeer] {
                    let bytes = try read(url)
                    guard bytes.count <= 64 * 1_024 * 1_024 else { throw PeerFailure.tooLarge }
                    let decoded = try JSONDecoder().decode([SavedPeer].self, from: bytes)
                    guard decoded.allSatisfy({ $0.snapshot.hasValidDayHistory
                        && $0.snapshot.hasValidCoverage(through: $0.fetchedAt) }) else { throw PeerFailure.invalidSnapshot }
                    return decoded
                }
                var readings: [SavedPeer]
                do { readings = try decode(url) }
                catch let error as CocoaError where error.code == .fileReadNoSuchFile { readings = [] }
                // The old file stays a read-only source. Merge it by device and
                // generation so a rollback cannot silently erase newly received evidence.
                // Current cache metadata wins equal-generation ties; old activity still merges.
                if let legacy, FileManager.default.fileExists(atPath: legacy.path) { readings.insert(contentsOf: try decode(legacy), at: 0) }
                return readings
            }
        }
        guard let task = cacheReadTask else { return }
        do {
            let decoded = try await task.value
            // Another waiter may already have applied this exact read.
            guard needsCacheReload else { return }
            while needsCacheReload {
                let allowed = Set(hosts)
                let merged = await Task.detached(priority: .utility) {
                    var byDevice: [String: SavedPeer] = [:]
                    let ordered = decoded.enumerated().filter { allowed.contains($0.element.host) }.sorted {
                        ($0.element.snapshot.generatedAt, $0.offset) < ($1.element.snapshot.generatedAt, $1.offset)
                    }
                    for (_, reading) in ordered {
                        let prior = byDevice[reading.snapshot.device.id]?.snapshot
                            .quarantiningFutureCoverage(through: reading.fetchedAt)
                        byDevice[reading.snapshot.device.id] = SavedPeer(host: reading.host, fetchedAt: reading.fetchedAt,
                            snapshot: reading.snapshot.retainingActivity(from: prior)
                                .quarantiningFutureCoverage(through: reading.fetchedAt))
                    }
                    return Array(byDevice.values)
                }.value
                guard allowed == Set(hosts) else { continue }
                guard needsCacheReload else { return }
                saved = merged
                savedRevision &+= 1
                needsCacheReload = false; loadingHistory = false; cacheReadTask = nil
            }
        } catch {
            cacheReadTask = nil; loadingHistory = false; needsCacheReload = true
            throw PeerFailure.cacheRead
        }
    }

    func waitForHistory() async {
        guard needsCacheReload else { return }
        try? await restoreCache()
    }

    private func persist(_ readings: [SavedPeer]) throws {
        do {
            let data = try JSONEncoder().encode(readings)
            guard data.count <= 64 * 1_024 * 1_024 else { throw PeerFailure.tooLarge }
            try writeCache(data, cacheURL)
        }
        catch { throw PeerFailure.cacheWrite }
    }
}
