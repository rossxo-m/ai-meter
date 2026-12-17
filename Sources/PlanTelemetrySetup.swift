import Foundation
import CryptoKit
import Darwin

/// Explicit, reversible provider opt-in. This never reads credentials or starts a provider.
enum PlanTelemetrySetup {
    enum Failure: LocalizedError {
        case unsupported, invalidInput, invalidConfiguration, conflict, unsafeFile, changed, writeFailed
        var errorDescription: String? {
            switch self {
            case .unsupported: return "This provider does not support local plan telemetry setup."
            case .invalidInput: return "The local telemetry connection settings are invalid."
            case .invalidConfiguration: return "The provider configuration could not be safely read."
            case .conflict: return "Existing telemetry settings require manual review before connecting."
            case .unsafeFile: return "The configuration file cannot be safely edited."
            case .changed: return "The configuration changed during setup. Try again."
            case .writeFailed: return "The telemetry configuration could not be saved."
            }
        }
    }

    private static let lock = NSLock()
    private static let limit = 1_048_576
    private static let begin = "# BEGIN AI METER LOCAL PLAN TELEMETRY v1\n"
    private static let end = "# END AI METER LOCAL PLAN TELEMETRY v1\n"
    #if METER_TESTS
    /// Synthetic-file race injection; never present in production builds.
    static var beforeCommit: (() -> Void)?
    #endif

    static func defaultURL(for provider: Provider) -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        switch provider {
        case .claude:
            let directory = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"].map { URL(fileURLWithPath: $0) }
            return (directory ?? home.appendingPathComponent(".claude")).appendingPathComponent("settings.json")
        case .codex:
            let directory = ProcessInfo.processInfo.environment["CODEX_HOME"].map { URL(fileURLWithPath: $0) }
            return (directory ?? home.appendingPathComponent(".codex")).appendingPathComponent("config.toml")
        default: return nil
        }
    }

    static func connect(provider: Provider, config: URL, endpoint: URL, token: String) throws {
        try update(provider: provider, config: config, endpoint: endpoint, token: token, connecting: true)
    }

    static func disconnect(provider: Provider, config: URL, endpoint: URL, token: String) throws {
        try update(provider: provider, config: config, endpoint: endpoint, token: token, connecting: false)
    }

    private static func update(provider: Provider, config: URL, endpoint: URL, token: String, connecting: Bool) throws {
        guard provider == .claude || provider == .codex else { throw Failure.unsupported }
        guard endpoint.scheme == "http", endpoint.host == "127.0.0.1", endpoint.port == 4319,
              endpoint.path == (provider == .claude ? "/v1/metrics" : "/v1/logs"),
              endpoint.user == nil, endpoint.password == nil, endpoint.query == nil, endpoint.fragment == nil,
              (32...256).contains(token.utf8.count), token.utf8.allSatisfy({
                  (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
              }), config.isFileURL else { throw Failure.invalidInput }
        lock.lock(); defer { lock.unlock() }
        do {
            let file = try SafeFile(config)
            defer { file.close() }
            let original = try file.read()
            if provider == .codex {
                let updated = try codex(original.data ?? Data(), endpoint: endpoint, token: token, connecting: connecting)
                if updated != original.data && (connecting || original.data != nil) { try file.replace(updated, expected: original) }
            } else {
                try claude(file: file, original: original, endpoint: endpoint, token: token, connecting: connecting)
            }
        } catch let error as Failure { throw error }
        catch { throw Failure.writeFailed }
    }

    private struct Receipt: Codable {
        let version: Int
        let keys: [String: String]
    }

    private static func claude(file: SafeFile, original: Snapshot, endpoint: URL, token: String, connecting: Bool) throws {
        let values = claudeValues(endpoint: endpoint, token: token)
        let receiptFile = try SafeFile(siblingOf: file, suffix: ".ai-meter-telemetry.json")
        defer { receiptFile.close() }
        let savedReceipt = try receiptFile.read()
        var owned: [String: String] = [:]
        if let data = savedReceipt.data {
            guard data.count < 16_384, let receipt = try? JSONDecoder().decode(Receipt.self, from: data),
                  receipt.version == 1, receipt.keys.count <= values.count,
                  receipt.keys.allSatisfy({ values[$0.key] != nil && $0.value.count == 64 && $0.value.allSatisfy(\.isHexDigit) })
            else { throw Failure.conflict }
            owned = receipt.keys
        }
        var bytes = Array(original.data ?? Data("{}\n".utf8))
        let root = try JSONObject(bytes, range: 0..<bytes.count)
        let envField = root.fields.first { $0.key == "env" }
        var env: [String: Any] = [:]
        if let field = envField {
            guard let object = try JSONSerialization.jsonObject(with: Data(bytes[field.value])) as? [String: Any] else {
                throw Failure.invalidConfiguration
            }
            _ = try JSONObject(bytes, range: field.value)
            env = object
        }
        if connecting {
            if env["CLAUDE_CODE_ENABLE_TELEMETRY"] as? String != "1" {
                for key in ["OTEL_LOGS_EXPORTER", "OTEL_TRACES_EXPORTER"] {
                    if let value = env[key] {
                        guard let exporter = value as? String, exporter == "none" else { throw Failure.conflict }
                    }
                }
            }
            let generic = ["OTEL_EXPORTER_OTLP_ENDPOINT", "OTEL_EXPORTER_OTLP_PROTOCOL", "OTEL_EXPORTER_OTLP_HEADERS"]
            guard !generic.contains(where: { env[$0] != nil }) else { throw Failure.conflict }
            for (key, value) in values where env[key] != nil {
                guard let existing = env[key] as? String, existing == value else { throw Failure.conflict }
            }
            let added = values.filter { env[$0.key] == nil }
            if added.isEmpty { return }
            for (key, value) in added { owned[key] = digest(value) }
            let newReceipt = try JSONEncoder().encode(Receipt(version: 1, keys: owned))
            let members = try added.sorted { $0.key < $1.key }.map { try quoted($0.key) + ": " + quoted($0.value) }.joined(separator: ",\n    ")
            if let field = envField {
                let object = try JSONObject(bytes, range: field.value)
                let insertion = (object.fields.isEmpty ? "" : ",") + "\n    " + members + "\n  "
                bytes.insert(contentsOf: insertion.utf8, at: object.close)
            } else {
                let insertion = (root.fields.isEmpty ? "" : ",") + "\n  \"env\": {\n    " + members + "\n  }\n"
                bytes.insert(contentsOf: insertion.utf8, at: root.close)
            }
            // Receipt first: if config CAS fails, remove only our unchanged receipt.
            try receiptFile.replace(newReceipt, expected: savedReceipt)
            do { try file.replace(Data(bytes), expected: original) }
            catch {
                if let receiptNow = try? receiptFile.read(), receiptNow.data == newReceipt {
                    try? receiptFile.replace(savedReceipt.data, expected: receiptNow)
                }
                throw error
            }
        } else {
            guard !owned.isEmpty else { return }
            let removable = owned.keys.filter { key in
                guard let current = env[key] as? String else { return false }
                return digest(current) == owned[key]
            }
            for key in removable.sorted() {
                let currentRoot = try JSONObject(bytes, range: 0..<bytes.count)
                guard let field = currentRoot.fields.first(where: { $0.key == "env" }) else { continue }
                let object = try JSONObject(bytes, range: field.value)
                if let range = object.removalRange(key) { bytes.removeSubrange(range) }
            }
            if original.data != nil && Data(bytes) != original.data { try file.replace(Data(bytes), expected: original) }
            try receiptFile.replace(nil, expected: savedReceipt)
        }
    }

    private static func claudeValues(endpoint: URL, token: String) -> [String: String] {
        ["CLAUDE_CODE_ENABLE_TELEMETRY": "1", "OTEL_METRICS_EXPORTER": "otlp",
         "OTEL_EXPORTER_OTLP_METRICS_PROTOCOL": "http/json",
         "OTEL_EXPORTER_OTLP_METRICS_ENDPOINT": endpoint.absoluteString,
         "OTEL_EXPORTER_OTLP_METRICS_HEADERS": "Authorization=Bearer " + token,
         "OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE": "cumulative",
         "OTEL_METRIC_EXPORT_INTERVAL": "60000", "OTEL_METRICS_INCLUDE_ACCOUNT_UUID": "true"]
    }

    private static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func quoted(_ value: String) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes])
        guard let result = String(data: data, encoding: .utf8) else { throw Failure.invalidConfiguration }
        return result
    }

    private static func codex(_ data: Data, endpoint: URL, token: String, connecting: Bool) throws -> Data {
        guard let text = String(data: data, encoding: .utf8), !text.contains("\0") else { throw Failure.invalidConfiguration }
        let block = try "\n" + begin + "[otel]\nlog_user_prompt = false\nlog_agent_responses = false\nlog_guardian_assessments = false\n"
            + "exporter = { otlp-http = { endpoint = " + quoted(endpoint.absoluteString)
            + ", protocol = \"json\", headers = { Authorization = " + quoted("Bearer " + token) + " } } }\n"
            + "[otel.tool_result]\nmax_bytes = 0\n" + end
        if text.contains(begin) || text.contains(end) {
            guard let range = text.range(of: block), text.components(separatedBy: begin).count == 2,
                  text.components(separatedBy: end).count == 2 else { throw Failure.conflict }
            if connecting {
                try rejectExistingOtel(String(text[..<range.lowerBound]) + String(text[range.upperBound...]))
                return data
            }
            var result = text
            result.removeSubrange(range)
            return Data(result.utf8)
        }
        if !connecting { return data }
        try rejectExistingOtel(text)
        return Data((text + block).utf8)
    }

    /// A conservative TOML syntax reader: no rewriting and no dependency on a provider process.
    /// Unknown syntax fails closed. Any otel path, including a profile override, needs manual review.
    private static func rejectExistingOtel(_ text: String) throws {
        var reader = TOMLReader(text)
        try reader.validate()
    }

    private struct TOMLReader {
        let input: [Character]
        var index = 0
        var depth = 0
        init(_ text: String) { input = Array(text) }
        var current: Character? { index < input.count ? input[index] : nil }
        mutating func spaces(newlines: Bool = false) {
            while let c = current {
                if c == " " || c == "\t" || (newlines && (c == "\n" || c == "\r")) { index += 1 }
                else if newlines && c == "#" { while let c = current, c != "\n" { index += 1 } }
                else { break }
            }
        }
        mutating func consume(_ character: Character) throws {
            guard current == character else { throw Failure.invalidConfiguration }
            index += 1
        }
        mutating func key() throws -> [String] {
            var result: [String] = []
            while true {
                spaces()
                if current == "\"" || current == "'" { result.append(try string(multilineAllowed: false)) }
                else {
                    let start = index
                    while let c = current, c.isASCII && (c.isLetter || c.isNumber || c == "_" || c == "-") { index += 1 }
                    guard index > start else { throw Failure.invalidConfiguration }
                    result.append(String(input[start..<index]))
                }
                spaces()
                if current != "." { return result }
                index += 1
            }
        }
        mutating func validate() throws {
            var table: [String] = [], tables: Set<[String]> = [], keys: Set<[String]> = []
            while true {
                spaces(newlines: true)
                guard current != nil else { return }
                if current == "[" {
                    index += 1
                    let array = current == "["
                    if array { index += 1 }
                    table = try key()
                    try consume("]")
                    if array { try consume("]") }
                    if !array && !tables.insert(table).inserted { throw Failure.invalidConfiguration }
                    if array { keys = keys.filter { !$0.starts(with: table) } }
                    if table.contains("otel") { throw Failure.conflict }
                } else {
                    let path = table + (try key())
                    guard keys.insert(path).inserted else { throw Failure.invalidConfiguration }
                    if path.contains("otel") { throw Failure.conflict }
                    try consume("="); spaces(); try value()
                }
                spaces()
                if current == "#" { while let c = current, c != "\n" { index += 1 } }
                guard current == nil || current == "\r" || current == "\n" else { throw Failure.invalidConfiguration }
            }
        }
        mutating func value() throws {
            depth += 1; defer { depth -= 1 }
            guard depth <= 64 else { throw Failure.invalidConfiguration }
            if current == "\"" || current == "'" { _ = try string(multilineAllowed: true); return }
            if current == "[" {
                index += 1; spaces(newlines: true)
                while current != "]" {
                    try value(); spaces(newlines: true)
                    if current != "," { break }
                    index += 1; spaces(newlines: true)
                }
                try consume("]"); return
            }
            if current == "{" {
                index += 1; spaces()
                var keys: Set<[String]> = []
                while current != "}" {
                    let path = try key()
                    guard keys.insert(path).inserted else { throw Failure.invalidConfiguration }
                    if path.contains("otel") { throw Failure.conflict }
                    try consume("="); spaces(); try value(); spaces()
                    if current != "," { break }
                    index += 1; spaces()
                    guard current != "}" else { throw Failure.invalidConfiguration }
                }
                try consume("}"); return
            }
            let start = index
            while let c = current, !c.isWhitespace && ![",", "]", "}", "#"].contains(c) { index += 1 }
            let scalar = String(input[start..<index])
            let number = #"^[+-]?(?:(?:0|[1-9](?:_?[0-9])*)(?:\.[0-9](?:_?[0-9])*)?(?:[eE][+-]?[0-9](?:_?[0-9])*)?|inf|nan)$"#
            let integer = #"^0(?:x[0-9a-fA-F](?:_?[0-9a-fA-F])*|o[0-7](?:_?[0-7])*|b[01](?:_?[01])*)$"#
            let date = #"^(?:[0-9]{4}-[0-9]{2}-[0-9]{2}(?:[Tt][0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]+)?(?:[Zz]|[+-][0-9]{2}:[0-9]{2})?)?|[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]+)?)$"#
            guard scalar == "true" || scalar == "false" || [number, integer, date].contains(where: {
                scalar.range(of: $0, options: .regularExpression) != nil
            }) else { throw Failure.invalidConfiguration }
        }
        mutating func string(multilineAllowed: Bool) throws -> String {
            guard let quote = current else { throw Failure.invalidConfiguration }
            index += 1
            let multiline = index + 1 < input.count && input[index] == quote && input[index + 1] == quote
            if multiline {
                guard multilineAllowed else { throw Failure.invalidConfiguration }
                index += 2
            }
            var result = ""
            while let c = current {
                if c == quote {
                    if !multiline { index += 1; return result }
                    if index + 2 < input.count && input[index + 1] == quote && input[index + 2] == quote {
                        index += 3; return result
                    }
                }
                guard (c != "\n" && c != "\r") || multiline else { throw Failure.invalidConfiguration }
                guard c.unicodeScalars.allSatisfy({ $0.value >= 32 || $0.value == 9 || (multiline && ($0.value == 10 || $0.value == 13)) }) else { throw Failure.invalidConfiguration }
                index += 1
                if c == "\\" && quote == "\"" {
                    guard let escaped = current else { throw Failure.invalidConfiguration }
                    index += 1
                    let escapes: [Character: String] = ["b": "\u{8}", "t": "\t", "n": "\n", "f": "\u{c}", "r": "\r", "\"": "\"", "\\": "\\"]
                    if let replacement = escapes[escaped] { result += replacement }
                    else if escaped == "u" || escaped == "U" {
                        let count = escaped == "u" ? 4 : 8
                        guard index + count <= input.count,
                              let code = UInt32(String(input[index..<index + count]), radix: 16), let scalar = UnicodeScalar(code) else { throw Failure.invalidConfiguration }
                        result.unicodeScalars.append(scalar); index += count
                    } else if multiline && escaped.isWhitespace { spaces(newlines: true) }
                    else { throw Failure.invalidConfiguration }
                } else { result.append(c) }
            }
            throw Failure.invalidConfiguration
        }
    }

    /// JSON is validated first; ranges retain every unrelated byte, including whitespace.
    private struct JSONObject {
        struct Field { let key: String; let start: Int; let value: Range<Int> }
        let fields: [Field]
        let close: Int
        init(_ bytes: [UInt8], range: Range<Int>) throws {
            guard let _ = try JSONSerialization.jsonObject(with: Data(bytes[range])) as? [String: Any] else { throw Failure.invalidConfiguration }
            var index = range.lowerBound
            func skip() { while index < range.upperBound && [9, 10, 13, 32].contains(bytes[index]) { index += 1 } }
            func stringEnd(_ start: Int) -> Int {
                var i = start + 1
                while i < range.upperBound {
                    if bytes[i] == 92 { i += 2; continue }
                    if bytes[i] == 34 { return i + 1 }
                    i += 1
                }
                return range.upperBound
            }
            skip(); index += 1; skip()
            var result: [Field] = []
            while index < range.upperBound && bytes[index] != 125 {
                let start = index, keyEnd = stringEnd(index)
                guard let key = try JSONSerialization.jsonObject(with: Data(bytes[index..<keyEnd]), options: [.fragmentsAllowed]) as? String,
                      !result.contains(where: { $0.key == key }) else { throw Failure.invalidConfiguration }
                index = keyEnd; skip(); index += 1; skip()
                let valueStart = index
                var depth = 0
                while index < range.upperBound {
                    let c = bytes[index]
                    if c == 34 { index = stringEnd(index); continue }
                    if depth == 0 && (c == 44 || c == 125) { break }
                    if c == 123 || c == 91 { depth += 1 }
                    if c == 125 || c == 93 { depth -= 1 }
                    index += 1
                }
                var valueEnd = index
                while valueEnd > valueStart && [9, 10, 13, 32].contains(bytes[valueEnd - 1]) { valueEnd -= 1 }
                result.append(Field(key: key, start: start, value: valueStart..<valueEnd))
                if bytes[index] == 44 { index += 1; skip() }
            }
            fields = result; close = index
        }
        func removalRange(_ key: String) -> Range<Int>? {
            guard let i = fields.firstIndex(where: { $0.key == key }) else { return nil }
            if i + 1 < fields.count { return fields[i].start..<fields[i + 1].start }
            if i > 0 { return fields[i - 1].value.upperBound..<fields[i].value.upperBound }
            return fields[i].start..<fields[i].value.upperBound
        }
    }

    private struct Snapshot {
        let data: Data?
        let inode: ino_t
        let mode: mode_t
    }

    /// All operations are relative to an opened directory; symlink files are never followed.
    private final class SafeFile {
        let url: URL
        let directory: Int32
        let name: String
        init(_ url: URL) throws {
            self.url = url
            name = url.lastPathComponent
            guard !name.isEmpty, name != ".", name != ".." else { throw Failure.unsafeFile }
            let parent = url.deletingLastPathComponent().resolvingSymlinksInPath()
            directory = Darwin.open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard directory >= 0 else { throw Failure.unsafeFile }
        }
        init(siblingOf file: SafeFile, suffix: String) throws {
            url = file.url.appendingPathExtension(String(suffix.dropFirst()))
            name = file.name + suffix
            directory = dup(file.directory)
            guard directory >= 0 else { throw Failure.unsafeFile }
        }
        func close() { Darwin.close(directory) }
        func read() throws -> Snapshot {
            let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            if fd < 0 {
                if errno == ENOENT { return Snapshot(data: nil, inode: 0, mode: 0o600) }
                throw Failure.unsafeFile
            }
            defer { Darwin.close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_size <= limit else { throw Failure.unsafeFile }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            let data = try handle.read(upToCount: limit + 1) ?? Data()
            guard data.count <= limit else { throw Failure.unsafeFile }
            return Snapshot(data: data, inode: info.st_ino, mode: info.st_mode & 0o777)
        }
        func replace(_ data: Data?, expected: Snapshot) throws {
            guard (data?.count ?? 0) <= limit else { throw Failure.unsafeFile }
            #if METER_TESTS
            let hook = beforeCommit; beforeCommit = nil; hook?()
            #endif
            let current = try read()
            guard current.inode == expected.inode, current.data == expected.data else { throw Failure.changed }
            if data == nil {
                guard current.data == nil || unlinkat(directory, name, 0) == 0 else { throw Failure.writeFailed }
                return
            }
            let temporary = ".ai-meter-telemetry-" + UUID().uuidString
            let fd = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw Failure.writeFailed }
            defer { Darwin.close(fd); unlinkat(directory, temporary, 0) }
            guard fchmod(fd, expected.mode) == 0 else { throw Failure.writeFailed }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            try handle.write(contentsOf: data!); try handle.synchronize()
            let latest = try read()
            guard latest.inode == expected.inode, latest.data == expected.data else { throw Failure.changed }
            let flags: UInt32 = expected.data == nil ? UInt32(RENAME_EXCL) : 0
            guard renameatx_np(directory, temporary, directory, name, flags) == 0 else { throw Failure.changed }
        }
    }
}
