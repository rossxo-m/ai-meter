import Foundation

@main enum PhonePairingTests {
    static func main() async throws {
        let token = String(repeating: "aB12", count: 16)
        let code = try PhonePairingCode(host: " TEST.EXAMPLE.ts.net ", token: token)
        precondition(code.host == "test.example.ts.net")
        let decoded = try PhonePairingCode.parse(code.encoded)
        precondition(decoded == code)
        let bad = [
            code.encoded.replacingOccurrences(of: "ai-meter:", with: "https:"),
            code.encoded.replacingOccurrences(of: "/v1?", with: "/v2?"),
            code.encoded + "&extra=true", code.encoded + "#fragment", code.encoded + "&token=" + token,
            code.encoded.replacingOccurrences(of: "test.example", with: "TEST.example"),
            code.encoded.replacingOccurrences(of: "test.example", with: "test%2Eexample"),
            code.encoded.replacingOccurrences(of: "test.example.ts.net", with: "test.example.ts.net.evil"),
            code.encoded.replacingOccurrences(of: "test.example.ts.net", with: "test.example.ts.net:443"),
            code.encoded.replacingOccurrences(of: "test.example.ts.net", with: "user@test.example.ts.net"),
            code.encoded.replacingOccurrences(of: "test.example.ts.net", with: "test.other.example.ts.net"),
            code.encoded.replacingOccurrences(of: token, with: String(repeating: "g", count: 64)),
            code.encoded + "\n", " " + code.encoded, String(repeating: "a", count: 10_000)
        ]
        for raw in bad {
            do { _ = try PhonePairingCode.parse(raw); fatalError("Invalid pairing input was accepted") }
            catch PhonePairingFailure.invalidCode {} // Never print a raw pairing payload.
        }
        for host in ["test..ts.net", "test.ts.net", "-test.example.ts.net", "test.example-.ts.net", "tést.example.ts.net", String(repeating: "a", count: 64) + ".example.ts.net"] {
            precondition(PhonePairingCode.canonicalHost(host) == nil)
        }
        let status = Data(#"{"BackendState":"Running","Self":{"DNSName":"test.example.ts.net."}}"#.utf8)
        let serve = Data(#"{"TCP":{"443":{"HTTPS":true}},"Web":{"test.example.ts.net:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:47823"}}}},"AllowFunnel":{"test.example.ts.net:443":false}}"#.utf8)
        let served = try PhonePairingSetup.servedHost(status: status, serve: serve)
        precondition(served == code.host)
        let invalidServe = ["{}",
                            String(decoding: serve, as: UTF8.self).replacingOccurrences(of: ":false", with: ":0"),
                            String(decoding: serve, as: UTF8.self).replacingOccurrences(of: ":false", with: ":1"),
                            String(decoding: serve, as: UTF8.self).replacingOccurrences(of: "\"HTTPS\":true", with: "\"HTTPS\":1"), String(decoding: serve, as: UTF8.self).replacingOccurrences(of: ":false", with: ":\"invalid\""), String(decoding: serve, as: UTF8.self).replacingOccurrences(of: ":false", with: ":true"),
                            String(decoding: serve, as: UTF8.self).replacingOccurrences(of: "47823", with: "3000"),
                            String(decoding: serve, as: UTF8.self).replacingOccurrences(of: "127.0.0.1", with: "example.com"),
                            String(decoding: serve, as: UTF8.self).replacingOccurrences(of: "\"/\"", with: "\"/v1\"")]
        for raw in invalidServe {
            do { _ = try PhonePairingSetup.servedHost(status: status, serve: Data(raw.utf8)); fatalError("Unsafe Serve setup accepted") }
            catch PairingSetupFailure.serveMissing {}
        }
        do { _ = try PhonePairingSetup.servedHost(status: status, serve: serve, requestedHost: "other.example.ts.net"); fatalError("Wrong device accepted") }
        catch PairingSetupFailure.wrongHost {}
        do { _ = try PhonePairingSetup.servedHost(status: Data("{}".utf8), serve: serve); fatalError("Disconnected state accepted") }
        catch PairingSetupFailure.tailscaleDisconnected {}
        let started = ContinuousClock.now
        do {
            _ = try await PhonePairingSetup.command("/bin/sh", ["-c", "trap '' TERM; while :; do :; done"], timeout: .milliseconds(100))
            fatalError("Hung child should time out")
        } catch PairingSetupFailure.cliUnavailable {}
        precondition(started.duration(to: .now) < .seconds(2))
        let cancelled = Task { try await PhonePairingSetup.command("/bin/sleep", ["10"]) }
        try await Task.sleep(for: .milliseconds(30))
        cancelled.cancel()
        do { _ = try await cancelled.value; fatalError("Cancelled child should not succeed") }
        catch is CancellationError {}
        let descendants = ContinuousClock.now
        _ = try await PhonePairingSetup.command("/bin/sh", ["-c", "sleep 1 & printf '{}'"], timeout: .milliseconds(300))
        precondition(descendants.duration(to: .now) < .seconds(1))
        print("Phone pairing parser, setup, timeout, cancellation and inherited-pipe tests passed")
    }
}
