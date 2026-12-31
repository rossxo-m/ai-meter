import Foundation
import Darwin

/// Reads per-model quota from Antigravity's local language server while the app is running.
/// The server's per-launch CSRF token is taken from its process arguments and used only for
/// a bounded read from 127.0.0.1; it is never stored or logged.
struct AntigravityClient {
    static let path = "/exa.language_server_pb.LanguageServerService/GetUserStatus"

    func readUsage() async throws -> UsageReport {
        let servers = try await AntigravityServer.discover()
        guard !servers.isEmpty else { throw AntigravityClientError.notRunning }
        for server in servers {
            for port in server.ports {
                for scheme in ["https", "http"] {
                    try Task.checkCancellation()
                    guard let data = try? await Self.post(scheme: scheme, port: port, token: server.csrfToken) else {
                        try Task.checkCancellation(); continue
                    }
                    try Task.checkCancellation()
                    let report = try AntigravityUsage.report(from: data)
                    _ = AntigravityModelCatalog.record(userStatusData: data)
                    return report
                }
            }
        }
        throw AntigravityClientError.unreachable
    }

    /// Reads normal local activity without starting a model turn. Account and plan must remain
    /// identical across the entire metadata read before any interval can train calibration.
    func readCalibration(since: Date) async throws -> AntigravityCalibrationRead {
        let servers = try await AntigravityServer.discover()
        guard !servers.isEmpty else { throw AntigravityClientError.notRunning }
        for server in servers {
            for port in server.ports {
                for scheme in ["https", "http"] {
                    try Task.checkCancellation()
                    guard let data = try? await Self.post(scheme: scheme, port: port, token: server.csrfToken) else {
                        try Task.checkCancellation(); continue
                    }
                    try Task.checkCancellation()
                    return try await Self.calibration(since: since, firstStatus: data) { path, body in
                        try await Self.post(scheme: scheme, port: port, token: server.csrfToken, path: path, body: body)
                    }
                }
            }
        }
        throw AntigravityClientError.unreachable
    }

    static func calibration(since: Date, firstStatus: Data, through: Date = Date(),
                            fetch: AntigravityTelemetry.Fetch) async throws -> AntigravityCalibrationRead {
        guard firstStatus.count <= AntigravityTelemetry.maximumBytes else { throw AntigravityClientError.unreachable }
        let before = try AntigravityUsage.report(from: firstStatus)
        let identified = verifiedAccountIdentity(.antigravity, report: before)
        let batch: AntigravityTelemetry.Batch
        if identified != nil, before.providerPlan != nil, before.antigravityMappingFingerprint != nil, since <= through {
            batch = await AntigravityTelemetry.collect(since: since, through: through, status: firstStatus,
                                                       report: before, fetch: fetch)
        } else { batch = .init(samples: [], coverageComplete: false) }
        // Quota is independently useful even when optional calibration confirmation fails.
        // A failed confirmation cannot certify interval ownership or retain training samples.
        let lastStatus: Data
        let after: UsageReport
        do {
            try Task.checkCancellation()
            lastStatus = try await fetch(path, ["metadata": ["ideName": "antigravity", "extensionName": "antigravity", "locale": "en"]])
            try Task.checkCancellation()
            guard lastStatus.count <= AntigravityTelemetry.maximumBytes else { throw AntigravityClientError.unreachable }
            after = try AntigravityUsage.report(from: lastStatus)
        } catch {
            try Task.checkCancellation()
            if error is CancellationError { throw error }
            return AntigravityCalibrationRead(report: before, samples: [], coverageComplete: false, sampledAt: through)
        }
        let sameOwner = identified != nil && identified == verifiedAccountIdentity(.antigravity, report: after)
            && before.providerPlan != nil && before.providerPlan == after.providerPlan
            && before.antigravityMappingFingerprint != nil
            && before.antigravityMappingFingerprint == after.antigravityMappingFingerprint
            && before.entries == after.entries
            && AntigravityTelemetry.mappingMatches(firstStatus, lastStatus, report: before)
        return AntigravityCalibrationRead(report: after, samples: sameOwner ? batch.samples : [],
                                         coverageComplete: sameOwner && batch.coverageComplete, sampledAt: through)
    }

    private static func post(scheme: String, port: Int, token: String, path: String = path,
                             body: [String: Any] = ["metadata": ["ideName": "antigravity", "extensionName": "antigravity", "locale": "en"]]) async throws -> Data {
        var request = URLRequest(url: URL(string: "\(scheme)://127.0.0.1:\(port)\(path)")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 5
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        request.setValue(token, forHTTPHeaderField: "X-Codeium-Csrf-Token")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.httpShouldHandleCookies = false
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForResource = 5
        let reader = LoopbackTrust()
        let session = URLSession(configuration: configuration, delegate: reader, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                reader.start(session: session, request: request, continuation: continuation)
            }
        }, onCancel: { reader.cancel() })
    }

    /// The language server uses a self-signed certificate; trust it only on the loopback address.
    private final class LoopbackTrust: NSObject, URLSessionDataDelegate {
        private var continuation: CheckedContinuation<Data, Error>?
        private var data = Data()
        private var rejected = false
        private let cancellationLock = NSLock()
        private var requestTask: URLSessionDataTask?
        private var cancelled = false

        func start(session: URLSession, request: URLRequest, continuation: CheckedContinuation<Data, Error>) {
            cancellationLock.lock()
            if cancelled {
                cancellationLock.unlock()
                continuation.resume(throwing: CancellationError())
                return
            }
            self.continuation = continuation
            let task = session.dataTask(with: request)
            requestTask = task
            cancellationLock.unlock()
            task.resume()
        }
        func cancel() {
            cancellationLock.lock()
            cancelled = true
            let task = requestTask
            cancellationLock.unlock()
            task?.cancel()
        }
        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            rejected = (response as? HTTPURLResponse)?.statusCode != 200
                || response.expectedContentLength > Int64(AntigravityTelemetry.maximumBytes)
            completionHandler(rejected ? .cancel : .allow)
        }
        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
            guard chunk.count <= AntigravityTelemetry.maximumBytes - data.count else {
                rejected = true; dataTask.cancel(); return
            }
            data.append(chunk)
        }
        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            defer { continuation = nil; data = Data() }
            if rejected { continuation?.resume(throwing: AntigravityClientError.unreachable) }
            else if let error { continuation?.resume(throwing: error) }
            else { continuation?.resume(returning: data) }
        }
        func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
               challenge.protectionSpace.host == "127.0.0.1", let trust = challenge.protectionSpace.serverTrust {
                completionHandler(.useCredential, URLCredential(trust: trust))
            } else {
                completionHandler(.performDefaultHandling, nil)
            }
        }
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}

enum AntigravityClientError: LocalizedError {
    case notRunning
    case unreachable

    var errorDescription: String? {
        switch self {
        case .notRunning: return "Open Antigravity to read its quota. It is only available while the app runs."
        case .unreachable: return "Antigravity is running but its quota service did not respond."
        }
    }
}

struct AntigravityServer {
    let csrfToken: String
    let ports: [Int]

    static let defaultDaemonDirectories: [URL] = {
        let gemini = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini", isDirectory: true)
        return [
            gemini.appendingPathComponent("antigravity/daemon", isDirectory: true),
            gemini.appendingPathComponent("antigravity-cli/daemon", isDirectory: true)
        ]
    }()

    static func discover(daemonDirectories: [URL] = defaultDaemonDirectories) async throws -> [AntigravityServer] {
        let listing = try await ProcessRunner.run(URL(fileURLWithPath: "/bin/ps"), ["-axo", "pid=,command="], timeout: 5)
        let rawListing = String(decoding: listing.output, as: UTF8.self)
        var processes: [(pid: Int32, line: String, image: String)] = []
        for rawLine in rawListing.split(separator: "\n") {
            let line = String(rawLine)
            guard let pid = Int32(line.split(separator: " ", omittingEmptySubsequences: true).first ?? ""),
                  let image = executablePath(pid: pid) else { continue }
            processes.append((pid: pid, line: line, image: image))
        }
        return await discover(processes: processes, daemonDirectories: daemonDirectories) { pid in
            let sockets = try await ProcessRunner.run(URL(fileURLWithPath: "/usr/sbin/lsof"),
                ["-nP", "-a", "-p", String(pid), "-iTCP", "-sTCP:LISTEN", "-Fn"], timeout: 5)
            return listeningPorts(String(decoding: sockets.output, as: UTF8.self))
        }
    }

    static func discover(processes: [(pid: Int32, line: String, image: String)],
                         daemonDirectories: [URL] = defaultDaemonDirectories,
                         portsForPID: (Int32) async throws -> [Int]) async -> [AntigravityServer] {
        var servers: [AntigravityServer] = []
        var seen = Set<String>()
        func appendServer(pid: Int32, token: String, ports: [Int]) {
            let uniquePorts = ports.reduce(into: [Int]()) { result, port in
                if (1...65_535).contains(port), !result.contains(port) { result.append(port) }
            }
            guard !uniquePorts.isEmpty else { return }
            let key = "\(pid)|\(token)|\(uniquePorts.map(String.init).joined(separator: ","))"
            if seen.insert(key).inserted {
                servers.append(AntigravityServer(csrfToken: token, ports: uniquePorts))
            }
        }

        let byPID = Dictionary(processes.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        for metadata in daemonMetadataEntries(in: daemonDirectories) {
            guard let process = byPID[metadata.pid],
                  isAntigravityExecutable(process.image) else { continue }
            let listened = (try? await portsForPID(metadata.pid)) ?? []
            let preferredDaemon = [metadata.httpsPort, metadata.httpPort].compactMap { $0 }.filter { (1...65_535).contains($0) }
            let validated = listened.isEmpty
                ? preferredDaemon
                : (preferredDaemon.filter(listened.contains) + listened.filter { !preferredDaemon.contains($0) })
            appendServer(pid: metadata.pid, token: metadata.csrfToken, ports: validated)
        }

        for process in processes {
            guard let (_, token) = parse(processLine: process.line, executablePath: process.image),
                  let ports = try? await portsForPID(process.pid), !ports.isEmpty else { continue }
            appendServer(pid: process.pid, token: token, ports: ports)
        }
        return servers
    }

    struct DaemonMetadata: Equatable {
        let pid: Int32
        let csrfToken: String
        let httpsPort: Int?
        let httpPort: Int?
        let modified: Date
    }

    static func parseDaemonMetadata(_ data: Data, modified: Date = .distantPast) -> DaemonMetadata? {
        guard !data.isEmpty, data.count <= 65_536,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let pidNumber = jsonNumber(root["pid"]),
              pidNumber > 0, pidNumber <= Double(Int32.max),
              pidNumber.rounded(.towardZero) == pidNumber,
              let token = (root["csrfToken"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty else { return nil }
        func validPort(_ value: Any?) -> Int? {
            guard let number = jsonNumber(value),
                  number.rounded(.towardZero) == number,
                  let port = Int(exactly: Int64(number)),
                  (1...65_535).contains(port) else { return nil }
            return port
        }
        let httpsPort = validPort(root["httpsPort"])
        let httpPort = validPort(root["httpPort"])
        guard httpsPort != nil || httpPort != nil else { return nil }
        return DaemonMetadata(pid: Int32(pidNumber), csrfToken: token, httpsPort: httpsPort, httpPort: httpPort, modified: modified)
    }

    private static func daemonMetadataEntries(in directories: [URL]) -> [DaemonMetadata] {
        let manager = FileManager.default
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        var entries: [DaemonMetadata] = []
        for directory in directories {
            guard let files = try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else { continue }
            for file in files where file.pathExtension.lowercased() == "json" {
                guard let values = try? file.resourceValues(forKeys: Set(keys)),
                      values.isSymbolicLink != true,
                      values.isRegularFile == true,
                      (values.fileSize ?? 0) <= 65_536,
                      let data = try? Data(contentsOf: file),
                      let parsed = parseDaemonMetadata(data, modified: values.contentModificationDate ?? .distantPast) else { continue }
                entries.append(parsed)
            }
        }
        return entries.sorted { $0.modified > $1.modified }
    }

    private static func isAntigravityExecutable(_ path: String) -> Bool {
        let lower = path.lowercased()
        return lower.contains("antigravity") && lower.contains("language_server")
    }

    private static func executablePath(pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }

    /// Production uses the OS executable path, which cannot be split at spaces or confused
    /// with an argument. The fallback supports synthetic process-list fixtures only.
    static func parse(processLine: String, executablePath: String? = nil) -> (Int32, String)? {
        let parts = processLine.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard parts.count > 2, let pid = Int32(parts[0]), pid > 0 else { return nil }
        let command = processLine.drop(while: { $0.isWhitespace }).dropFirst(parts[0].count).trimmingCharacters(in: .whitespaces)
        let fixturePath = command.range(of: " --").map { String(command[..<$0.lowerBound]) } ?? command
        let image = (executablePath ?? fixturePath).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        let basename = URL(fileURLWithPath: image).lastPathComponent
        guard basename == "language_server" || basename.hasPrefix("language_server_"),
              image.lowercased().contains("antigravity") || processLine.contains("--app_data_dir antigravity"),
              let flag = parts.firstIndex(where: { $0 == "--csrf_token" || $0.hasPrefix("--csrf_token=") }) else { return nil }
        let token = parts[flag].hasPrefix("--csrf_token=") ? String(parts[flag].dropFirst("--csrf_token=".count))
            : (flag + 1 < parts.count ? parts[flag + 1] : "")
        return token.isEmpty || token.hasPrefix("--") ? nil : (pid, token)
    }

    /// `lsof -Fn` lines look like `n127.0.0.1:62905`.
    static func listeningPorts(_ output: String) -> [Int] {
        output.split(separator: "\n").compactMap { line in
            guard line.hasPrefix("n"), let colon = line.lastIndex(of: ":") else { return nil }
            return Int(line[line.index(after: colon)...])
        }
    }
}

enum AntigravityUsage {
    /// Finds every model entry with `quotaInfo` anywhere in the status response. Protobuf JSON omits
    /// zero values, so a quota without `remainingFraction` has none left.
    static func report(from data: Data) throws -> UsageReport {
        guard let root = try? JSONSerialization.jsonObject(with: data) else {
            throw ProviderError.invalidResponse("Antigravity")
        }
        var windows: [String: RateLimitWindow] = [:]
        let object = root as? [String: Any]
        let status = object?["userStatus"] as? [String: Any]
        let planStatus = status?["planStatus"] as? [String: Any]
        let planInfo = (planStatus?["planInfo"] ?? object?["planInfo"]) as? [String: Any]
        let plan = (planInfo?["planName"] as? String).flatMap {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0
        }
        func visit(_ value: Any) {
            if let object = value as? [String: Any] {
                if let quota = object["quotaInfo"] as? [String: Any],
                   let name = (object["label"] ?? object["displayName"] ?? object["modelName"]) as? String,
                   !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    // The response does not establish shared allowances across model variants.
                    // Only duplicate exact labels are conservatively reduced to their greatest known use.
                    let label = name
                    let fraction = quota["remainingFraction"] == nil ? 0 : jsonNumber(quota["remainingFraction"])
                    let used = fraction.flatMap { $0.isFinite && (0...1).contains($0) ? (1 - $0) * 100 : nil }
                    let improvesKnownQuota = used.map { value in windows[label]?.usedPercent.map { value > $0 } ?? true } ?? false
                    if windows[label] == nil || improvesKnownQuota {
                        windows[label] = RateLimitWindow(usedPercent: used, windowDurationMins: nil,
                                                         resetsAt: parseTimestamp(quota["resetTime"]), periodName: label)
                    }
                }
                object.values.forEach(visit)
            } else if let array = value as? [Any] {
                array.forEach(visit)
            }
        }
        // A same-response email binds only its own userStatus quota subtree.
        // Legacy unscoped model responses remain displayable without an account.
        visit(status.map { $0 as Any } ?? root)
        guard !windows.isEmpty else { throw ProviderError.invalidResponse("Antigravity") }
        let entries = windows.keys.sorted().map { label in
            UsageEntry(id: modelID(label), bucketId: "antigravity", bucketName: "Antigravity", window: windows[label]!)
        }
        // Bind only the documented email on this same response's top-level user status.
        // Display names, team IDs, and nested email-like fields cannot establish ownership.
        var report = UsageReport(entries: entries, plan: plan, account: accountEmail(status?["email"]))
        report.antigravityMappingFingerprint = AntigravityTelemetry.mappingFingerprint(data, report: report)
        return report
    }

    /// Conservative mailbox syntax check, without inferring workspace or category.
    static func accountEmail(_ value: Any?) -> String? {
        guard let raw = value as? String else { return nil }
        let email = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard email.utf8.count <= 254 else { return nil }
        let parts = email.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, parts[0].utf8.count <= 64,
              !parts[0].hasPrefix("."), !parts[0].hasSuffix("."), !parts[0].contains(".."),
              parts[0].range(of: #"^[A-Za-z0-9.!#$%&'*+/=?^_`{|}~-]+$"#, options: .regularExpression) != nil else { return nil }
        let labels = parts[1].split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, labels.allSatisfy({ label in
            !label.isEmpty && label.utf8.count <= 63 &&
            label.range(of: #"^[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?$"#, options: .regularExpression) != nil
        }) else { return nil }
        return email
    }

    /// A new namespace prevents earlier suffix-merged history from training exact model cadence.
    static func modelID(_ label: String) -> String { "antigravity/model-v2/\(label)" }

    /// Earlier versions merged this suffix. May resolve a saved family preference, never shared quota evidence.
    static func modelFamily(_ name: String) -> String {
        guard name.hasSuffix(")"), let open = name.range(of: " (", options: .backwards) else { return name }
        return String(name[..<open.lowerBound])
    }

    static func compactModelLabel(_ name: String) -> String {
        let prefix = ["Gemini ", "Claude "].first { name.hasPrefix($0) }
        return prefix.map { String(name.dropFirst($0.count)) } ?? name
    }
}
