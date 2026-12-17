import Foundation
import Darwin

#if PLAN_TELEMETRY_SETUP_TESTS
enum Provider: String { case codex, claude, cursor, antigravity }
#endif

@main
struct PlanTelemetrySetupTests {
    static let token = String(repeating: "synthetic", count: 8)
    static let metrics = URL(string: "http://127.0.0.1:4319/v1/metrics")!
    static let logs = URL(string: "http://127.0.0.1:4319/v1/logs")!
    static func expect(_ condition: Bool, _ label: String) {
        guard condition else { fatalError(label) }
    }
    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ai-meter-setup-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appendingPathComponent("settings.json")
        func write(_ text: String) throws { try Data(text.utf8).write(to: config) }
        func contents() throws -> String { try String(contentsOf: config, encoding: .utf8) }
        func connect() throws { try PlanTelemetrySetup.connect(provider: .claude, config: config, endpoint: metrics, token: token) }
        func disconnect() throws { try PlanTelemetrySetup.disconnect(provider: .claude, config: config, endpoint: metrics, token: token) }
        func fails(_ operation: () throws -> Void) {
            do { try operation(); fatalError("Expected safe failure") }
            catch {
                let description = error.localizedDescription
                expect(!description.contains(token) && !description.contains(root.path), "Error leaked private input")
            }
        }
        let original = "{\n  \"unknown\" : { \"nested\": [1, true] },\n  \"env\": {\"EXISTING\":\"keep\", \"CLAUDE_CODE_ENABLE_TELEMETRY\":\"1\", \"OTEL_LOGS_EXPORTER\":\"console\"}\n}\n"
        try write(original); try connect()
        let connected = try contents()
        expect(connected.contains("\"unknown\" : { \"nested\": [1, true] }"), "Unrelated JSON changed")
        expect(connected.contains("\"EXISTING\":\"keep\""), "Existing env changed")
        let receiptURL = config.appendingPathExtension("ai-meter-telemetry.json")
        let receipt = try String(contentsOf: receiptURL, encoding: .utf8)
        expect(!receipt.contains(token) && !receipt.contains("Bearer") && !receipt.contains(root.path), "Receipt retained a value")
        try connect(); expect(try contents() == connected, "Connect was not idempotent")
        try disconnect(); try disconnect()
        let disconnected = try JSONSerialization.jsonObject(with: Data(contents().utf8)) as! [String: Any]
        expect((disconnected["env"] as! [String: String]) == ["EXISTING": "keep", "CLAUDE_CODE_ENABLE_TELEMETRY": "1", "OTEL_LOGS_EXPORTER": "console"], "Disconnect lost unrelated env")
        for selector in ["OTEL_LOGS_EXPORTER", "OTEL_TRACES_EXPORTER"] {
            for exporter: Any in ["console", "otlp", "", 1, NSNull(), ["none"]] {
                let data = try JSONSerialization.data(withJSONObject: ["env": [selector: exporter, "OTEL_EXPORTER_OTLP_LOGS_ENDPOINT": "https://example.invalid/logs", "OTEL_EXPORTER_OTLP_TRACES_ENDPOINT": "https://example.invalid/traces"]])
                try data.write(to: config)
                fails { try connect() }
                expect(try Data(contentsOf: config) == data, "Dormant exporter rejection modified config")
                expect(!FileManager.default.fileExists(atPath: receiptURL.path), "Dormant exporter rejection created a receipt")
            }
        }
        try write("{\"env\":{\"OTEL_LOGS_EXPORTER\":\"none\",\"OTEL_TRACES_EXPORTER\":\"none\"}}")
        try connect(); try disconnect()
        let explicitNone = try JSONSerialization.jsonObject(with: Data(contents().utf8)) as! [String: Any]
        expect((explicitNone["env"] as! [String: String]) == ["OTEL_LOGS_EXPORTER": "none", "OTEL_TRACES_EXPORTER": "none"], "Explicitly disabled exporters changed")
        try write("{}"); try connect()
        let savedReceipt = try Data(contentsOf: receiptURL)
        var dormant = try JSONSerialization.jsonObject(with: Data(contents().utf8)) as! [String: Any]
        var dormantEnv = dormant["env"] as! [String: String]
        dormantEnv.removeValue(forKey: "CLAUDE_CODE_ENABLE_TELEMETRY")
        dormantEnv["OTEL_LOGS_EXPORTER"] = "console"
        dormant["env"] = dormantEnv
        let dormantData = try JSONSerialization.data(withJSONObject: dormant)
        try dormantData.write(to: config)
        fails { try connect() }
        expect(try Data(contentsOf: config) == dormantData, "Rejected reconnect changed config")
        expect(try Data(contentsOf: receiptURL) == savedReceipt, "Rejected reconnect changed receipt")
        try disconnect()
        try write("{\"env\":{\"OTEL_METRICS_EXPORTER\":\"otlp\"}}")
        try connect(); try disconnect()
        expect(try contents().contains("\"OTEL_METRICS_EXPORTER\":\"otlp\""), "Preexisting equal key was removed")
        try write("{}"); try connect()
        var edited = try contents()
        edited = edited.replacingOccurrences(of: "\"60000\"", with: "\"12345\"")
        try write(edited); try disconnect()
        expect(try contents().contains("12345"), "User edit was removed")
        for source in ["{", "[]", "{\"env\":null}", "{\"env\":{},\"env\":{}}", "{\"env\":{\"EXISTING\":\"a\",\"EXISTING\":\"b\"}}", "{\"env\":{\"OTEL_METRICS_EXPORTER\":\"console\"}}", "{\"env\":{\"OTEL_EXPORTER_OTLP_ENDPOINT\":\"https://example.invalid\"}}"] {
            try write(source); fails { try connect() }
            expect(try contents() == source, "Failure modified JSON")
        }
        try write("{}")
        PlanTelemetrySetup.beforeCommit = { try! Data("{\"concurrent\":true}".utf8).write(to: config) }
        fails { try connect() }
        expect(try contents() == "{\"concurrent\":true}", "Concurrent edit was clobbered")
        expect(!FileManager.default.fileExists(atPath: receiptURL.path), "Failed CAS left receipt")
        try FileManager.default.removeItem(at: config)
        try connect()
        let attributes = try FileManager.default.attributesOfItem(atPath: config.path)
        expect((attributes[.posixPermissions] as! NSNumber).intValue == 0o600, "New config was not private")
        try disconnect()
        try FileManager.default.removeItem(at: config)
        let target = root.appendingPathComponent("untouched.json")
        try Data("{}".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: config, withDestinationURL: target)
        fails { try connect() }
        expect(try String(contentsOf: target) == "{}", "Symlink target changed")
        try FileManager.default.removeItem(at: config)
        try Data(repeating: 32, count: 1_048_577).write(to: config)
        fails { try connect() }

        let toml = root.appendingPathComponent("config.toml")
        func codex(_ connecting: Bool) throws {
            if connecting { try PlanTelemetrySetup.connect(provider: .codex, config: toml, endpoint: logs, token: token) }
            else { try PlanTelemetrySetup.disconnect(provider: .codex, config: toml, endpoint: logs, token: token) }
        }
        try codex(false)
        expect(!FileManager.default.fileExists(atPath: toml.path), "Disconnect created a missing Codex config")
        let base = "# Unrelated comment\nmodel = \"synthetic\"\n[projects.\"/synthetic\"]\ntrust_level = \"trusted\"\n"
        try Data(base.utf8).write(to: toml); try codex(true)
        let first = try Data(contentsOf: toml)
        try codex(true); expect(try Data(contentsOf: toml) == first, "Codex repeated connect changed data")
        expect(String(data: first, encoding: .utf8)!.hasPrefix(base), "TOML original bytes changed")
        try codex(false); try codex(false)
        expect(try String(contentsOf: toml) == base, "Codex disconnect changed original bytes")
        for existing in ["[otel]\nexporter=\"none\"\n", "otel = { exporter = \"none\" }\n", "otel.exporter = \"none\"\n", "[otel.tool_result]\nmax_bytes=1\n", "[\"otel\"]\n", "['otel']\n", "[\"o\\u0074el\"]\n", "[broken\n", "model=\"broken\n", "model=invalid\n", "x=[1, 2\n", "x = true\nx = false\n", "x = {a = }\n", "[profiles.synthetic.otel]\n"] {
            try Data(existing.utf8).write(to: toml)
            fails { try codex(true) }
            expect(try String(contentsOf: toml) == existing, "Conflicting TOML was modified")
        }
        try Data(base.utf8).write(to: toml); try codex(true)
        let changed = try String(contentsOf: toml).replacingOccurrences(of: "max_bytes = 0", with: "max_bytes = 99")
        try Data(changed.utf8).write(to: toml); fails { try codex(false) }
        expect(try String(contentsOf: toml) == changed, "User-edited TOML block was removed")
        fails { try PlanTelemetrySetup.connect(provider: .claude, config: config, endpoint: URL(string: "https://example.invalid/v1/metrics")!, token: token) }
        // TOML comments, arrays, multiline text, quoted keys and inline maps stay byte-identical.
        let complex = "# otel in a comment is harmless\nmodel = \"synthetic\"\nflags=[true, false,]\n[projects.\"/synthetic\"]\nsettings={ mode=\"safe\", count=1 }\ntext=\"\"\"\n[otel]\n\"\"\"\n"
        try Data(complex.utf8).write(to: toml); try codex(true); try codex(false)
        expect(try String(contentsOf: toml) == complex, "Complex TOML bytes changed")
        let noNewline = "model=\"synthetic\""
        try Data(noNewline.utf8).write(to: toml); try codex(true); try codex(false)
        expect(try String(contentsOf: toml) == noNewline, "TOML newline was not restored")
        print("Plan telemetry setup: synthetic safety checks passed")
    }
}
