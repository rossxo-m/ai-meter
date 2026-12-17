import Foundation
import Combine
import Network
import CryptoKit

/// A bounded loopback receiver for the CLIs' native OTLP/HTTP JSON exporters.
/// Its bearer token belongs to AI Meter; provider credentials never enter this server.
@MainActor final class PlanTelemetryServer: ObservableObject {
    nonisolated static let defaultPort: UInt16 = 4319
    @Published private(set) var status = "Stopped"
    private let store: PlanTelemetryStore
    private let token: String
    private let port: UInt16
    private var listener: NWListener?
    private var clients: [UUID: Client] = [:]

    private final class Client {
        let connection: NWConnection
        var parser: PlanTelemetryRequestParser
        var timeout: DispatchWorkItem?
        init(connection: NWConnection, token: String) {
            self.connection = connection
            parser = PlanTelemetryRequestParser(token: token)
        }
    }

    init(store: PlanTelemetryStore, token: String, port: UInt16 = defaultPort) {
        self.store = store
        self.token = token
        self.port = port
    }

    func start() {
        guard listener == nil else { return }
        guard token.utf8.count >= 32, token.utf8.count <= 256,
              token.utf8.allSatisfy({ (33...126).contains($0) }), let endpointPort = NWEndpoint.Port(rawValue: port), port != 0 else {
            status = "Local telemetry configuration unavailable"
            return
        }
        do {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: endpointPort)
            parameters.allowLocalEndpointReuse = false
            let listener = try NWListener(using: parameters)
            self.listener = listener
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                Task { @MainActor in
                    guard let self, self.listener === listener else { return }
                    switch state {
                    case .ready: self.status = "Listening on 127.0.0.1:\(self.port)"
                    case .failed:
                        self.stop()
                        self.status = "Local telemetry listener unavailable"
                    default: break
                    }
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in self?.receive(connection) }
            }
            listener.start(queue: .main)
        } catch { status = "Local telemetry listener unavailable" }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        for client in clients.values {
            client.timeout?.cancel()
            client.connection.cancel()
        }
        clients.removeAll()
        status = "Stopped"
    }

    private func receive(_ connection: NWConnection) {
        guard listener != nil, clients.count < 8 else { connection.cancel(); return }
        let id = UUID()
        let client = Client(connection: connection, token: token)
        clients[id] = client
        let timeout = DispatchWorkItem { [weak self] in
            Task { @MainActor in self?.close(id) }
        }
        client.timeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: timeout)
        connection.start(queue: .main)
        read(id)
    }

    private func read(_ id: UUID) {
        guard let client = clients[id] else { return }
        client.connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, complete, error in
            Task { @MainActor in
                guard let self, let client = self.clients[id] else { return }
                if let data {
                    switch client.parser.append(data) {
                    case .incomplete: break
                    case .rejected(let code): self.respond(id, code: code); return
                    case .request(let signal, let body):
                        do {
                            try self.store.ingest(body, signal: signal)
                            self.respond(id, code: 200)
                        } catch { self.respond(id, code: 400) }
                        return
                    }
                }
                if complete || error != nil { self.close(id) } else { self.read(id) }
            }
        }
    }

    private func respond(_ id: UUID, code: Int) {
        guard let client = clients[id] else { return }
        let phrase = [200: "OK", 400: "Bad Request", 401: "Unauthorized", 404: "Not Found",
                      413: "Payload Too Large", 415: "Unsupported Media Type", 431: "Request Header Fields Too Large"][code] ?? "Bad Request"
        let body = code == 200 ? "{}" : ""
        let response = "HTTP/1.1 \(code) \(phrase)\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n\(body)"
        client.connection.send(content: Data(response.utf8), completion: .contentProcessed { [weak self] _ in
            Task { @MainActor in self?.close(id) }
        })
    }

    private func close(_ id: UUID) {
        guard let client = clients.removeValue(forKey: id) else { return }
        client.timeout?.cancel()
        client.connection.cancel()
    }
}

/// Incremental HTTP framing is separate so malformed requests can be tested without sockets.
struct PlanTelemetryRequestParser {
    enum Result {
        case incomplete
        case request(PlanTelemetryStore.Signal, Data)
        case rejected(Int)
    }
    private let token: String
    private var buffer = Data()
    private var bodyOffset: Int?
    private var bodyLength = 0
    private var signal: PlanTelemetryStore.Signal = .metrics
    private var finished = false
    private static let maximumHeaders = 8192
    private static let maximumBody = 1_048_576

    init(token: String) { self.token = token }

    mutating func append(_ bytes: Data) -> Result {
        guard !finished else { return .rejected(400) }
        guard buffer.count + bytes.count <= Self.maximumBody + Self.maximumHeaders else { return reject(413) }
        buffer.append(bytes)
        if bodyOffset == nil {
            guard let end = buffer.range(of: Data([13, 10, 13, 10])) else {
                return buffer.count > Self.maximumHeaders ? reject(431) : .incomplete
            }
            guard end.upperBound <= Self.maximumHeaders else { return reject(431) }
            guard let header = String(data: buffer.prefix(end.lowerBound), encoding: .ascii) else { return reject(400) }
            if let failure = parse(header) { return reject(failure) }
            bodyOffset = end.upperBound
        }
        guard let bodyOffset else { return reject(400) }
        let expected = bodyOffset + bodyLength
        guard buffer.count <= expected else { return reject(400) }
        guard buffer.count == expected else { return .incomplete }
        finished = true
        return .request(signal, buffer.subdata(in: bodyOffset..<expected))
    }

    private mutating func reject(_ code: Int) -> Result {
        finished = true
        buffer.removeAll(keepingCapacity: false)
        return .rejected(code)
    }

    private mutating func parse(_ header: String) -> Int? {
        let lines = header.components(separatedBy: "\r\n")
        guard let request = lines.first else { return 400 }
        switch request {
        case "POST /v1/metrics HTTP/1.1": signal = .metrics
        case "POST /v1/logs HTTP/1.1": signal = .logs
        default: return 404
        }
        var fields: [String: String] = [:]
        for line in lines.dropFirst() {
            guard !line.hasPrefix(" "), !line.hasPrefix("\t"), let colon = line.firstIndex(of: ":") else { return 400 }
            let name = String(line[..<colon]).lowercased()
            guard !name.isEmpty, name.utf8.allSatisfy({ (97...122).contains($0) || $0 == 45 || (48...57).contains($0) }),
                  fields[name] == nil else { return 400 }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return 400 }
            fields[name] = value
        }
        guard fields["transfer-encoding"] == nil, fields["content-encoding"] == nil, fields["origin"] == nil,
              fields["host"] != nil else { return 400 }
        guard let authorization = fields["authorization"], constantTimeEqual(authorization, "Bearer " + token) else { return 401 }
        let contentType = fields["content-type"]?.lowercased().split(separator: ";", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces)
        guard contentType == "application/json" else { return 415 }
        guard let length = fields["content-length"], !length.isEmpty,
              length.utf8.allSatisfy({ (48...57).contains($0) }), let size = Int(length), size > 0 else { return 400 }
        guard size <= Self.maximumBody else { return 413 }
        bodyLength = size
        return nil
    }

    private func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = SHA256.hash(data: Data(lhs.utf8))
        let b = SHA256.hash(data: Data(rhs.utf8))
        return zip(a, b).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}
