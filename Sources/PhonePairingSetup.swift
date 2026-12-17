import Foundation
import CoreFoundation
import Darwin

/// Read-only inspection: this never enables Serve, changes a tailnet, or creates/rotates a token.
enum PhonePairingSetup {
    static func servedHost(status: Data, serve: Data, requestedHost: String = "") throws -> String {
        guard let state = try? JSONSerialization.jsonObject(with: status) as? [String: Any],
              state["BackendState"] as? String == "Running",
              let local = state["Self"] as? [String: Any],
              let dns = local["DNSName"] as? String,
              let host = PhonePairingCode.canonicalHost(dns.hasSuffix(".") ? String(dns.dropLast()) : dns)
        else { throw PairingSetupFailure.tailscaleDisconnected }
        if !requestedHost.isEmpty, PhonePairingCode.canonicalHost(requestedHost) != host {
            throw PairingSetupFailure.wrongHost
        }
        guard let config = try? JSONSerialization.jsonObject(with: serve) as? [String: Any],
              let web = config["Web"] as? [String: Any],
              let endpoint = web["\(host):443"] as? [String: Any],
              let handlers = endpoint["Handlers"] as? [String: Any],
              let root = handlers["/"] as? [String: Any],
              ["http://127.0.0.1:47823", "http://localhost:47823"].contains(root["Proxy"] as? String ?? ""),
              let tcp = config["TCP"] as? [String: Any],
              let https = tcp["443"] as? [String: Any], jsonBoolean(https["HTTPS"]) == true,
              privateFunnel(config["AllowFunnel"]),
              !handlers.keys.contains(where: { $0 != "/" }),
              config["Foreground"] == nil || (config["Foreground"] as? [String: Any])?.isEmpty == true
        else { throw PairingSetupFailure.serveMissing }
        return host
    }

    /// Foundation bridges JSON 0/1 to Bool; only actual JSON booleans describe transport policy.
    private static func jsonBoolean(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    private static func privateFunnel(_ value: Any?) -> Bool {
        guard let value else { return true } // Omitted AllowFunnel means no public endpoints.
        guard let endpoints = value as? [String: Any] else { return false }
        return endpoints.values.allSatisfy { jsonBoolean($0) == false }
    }

    static func discover(requestedHost: String) async throws -> String {
        let candidates = ["/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale", "/Applications/Tailscale.app/Contents/MacOS/Tailscale"]
        guard let path = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw PairingSetupFailure.cliMissing
        }
        let status = try await command(path, ["status", "--json"])
        let serve = try await command(path, ["serve", "status", "--json"])
        return try servedHost(status: status, serve: serve, requestedHost: requestedHost)
    }

    static func command(_ path: String, _ arguments: [String], timeout: Duration = .seconds(5)) async throws -> Data {
        let task = Task.detached { () throws -> Data in
            let process = Process()
            let output = Pipe()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = arguments
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            do { try process.run() } catch { throw PairingSetupFailure.cliUnavailable }
            let descriptor = output.fileHandleForReading.fileDescriptor
            defer {
                // Only our child is terminated. Never wait on EOF: descendants may retain stdout.
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                try? output.fileHandleForReading.close()
            }
            guard fcntl(descriptor, F_SETFL, O_NONBLOCK) != -1 else { throw PairingSetupFailure.cliUnavailable }
            let deadline = ContinuousClock.now.advanced(by: timeout)
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            func drain() throws {
                while true {
                    let count = Darwin.read(descriptor, &buffer, buffer.count)
                    guard count > 0 else { return }
                    data.append(contentsOf: buffer.prefix(count))
                    guard data.count <= 256 * 1024 else { throw PairingSetupFailure.cliUnavailable }
                }
            }
            while process.isRunning {
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else { throw PairingSetupFailure.cliUnavailable }
                try drain()
                try await Task.sleep(for: .milliseconds(20))
            }
            try Task.checkCancellation()
            try drain()
            guard process.terminationStatus == 0 else { throw PairingSetupFailure.cliUnavailable }
            return data
        }
        return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
    }

    static func verifyListener(token: String) async throws {
        let guardDelegate = PairingNoRedirects()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 4
        configuration.timeoutIntervalForResource = 5
        let session = URLSession(configuration: configuration, delegate: guardDelegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: URL(string: "http://127.0.0.1:47823/v1/health")!)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        do {
            let (data, response) = try await session.data(for: request)
            guard let response = response as? HTTPURLResponse, response.statusCode == 200,
                  data.count <= 64 * 1024,
                  let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  body["ok"] as? Bool == true else { throw PairingSetupFailure.listenerUnavailable }
        } catch { throw PairingSetupFailure.listenerUnavailable }
    }
}

private final class PairingNoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

enum PairingSetupFailure: LocalizedError {
    case cliMissing, cliUnavailable, tailscaleDisconnected, wrongHost, serveMissing, missingToken, listenerUnavailable, qrUnavailable
    var errorDescription: String? {
        switch self {
        case .cliMissing: "Install Tailscale with its command-line tool, then connect this Mac and your iPhone to the same tailnet."
        case .cliUnavailable: "Tailscale could not report its setup. Open Tailscale, confirm it is connected, then try again."
        case .tailscaleDisconnected: "Connect Tailscale on this Mac, then try again."
        case .wrongHost: "That HTTPS name does not match this Mac's connected Tailscale identity. Use its full device.tailnet.ts.net name."
        case .serveMissing: "Enable tailnet HTTPS, then run tailscale serve --bg 47823. Use Serve with only the root proxy to AI Meter, and turn Funnel off."
        case .missingToken: "Set up the shared 64-character hexadecimal sync token in ~/.ai-meter/sync-token, then try again. Existing devices must use the same token."
        case .listenerUnavailable: "AI Meter's local sync listener is unavailable or rejected its configured token. Refresh AI Meter, then try again."
        case .qrUnavailable: "The pairing code could not be displayed. Try again or use manual pairing on iPhone."
        }
    }
}
