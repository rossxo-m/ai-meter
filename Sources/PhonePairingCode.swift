import Foundation

/// The same deliberately narrow wire format is used by both native apps. Parsing never opens a URL.
struct PhonePairingCode: Equatable {
    let host: String
    let token: String

    init(host: String, token: String) throws {
        guard let host = Self.canonicalHost(host), let token = Self.validToken(token) else {
            throw PhonePairingFailure.invalidCode
        }
        self.host = host
        self.token = token
    }

    var encoded: String { "ai-meter://pair/v1?host=\(host)&token=\(token)" }

    static func parse(_ text: String) throws -> Self {
        let prefix = "ai-meter://pair/v1?host="
        guard text.utf8.count <= 512, text.hasPrefix(prefix) else { throw PhonePairingFailure.invalidCode }
        let fields = text.dropFirst(prefix.count).components(separatedBy: "&token=")
        guard fields.count == 2 else { throw PhonePairingFailure.invalidCode }
        let code = try Self(host: fields[0], token: fields[1])
        // Reject escaping, whitespace, duplicate/unknown fields, fragments, alternate order and noncanonical hosts.
        guard code.encoded == text else { throw PhonePairingFailure.invalidCode }
        return code
    }

    static func canonicalHost(_ text: String) -> String? {
        let host = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard host.utf8.count <= 253, labels.count == 4, labels.suffix(2) == ["ts", "net"],
              labels.allSatisfy({ label in
                  !label.isEmpty && label.count <= 63 && label.first != "-" && label.last != "-" &&
                  label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
              }) else { return nil }
        return host
    }

    static func validToken(_ text: String) -> String? {
        let token = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard token.utf8.count == 64,
              token.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) })
        else { return nil }
        return token
    }
}

enum PhonePairingFailure: LocalizedError {
    case invalidCode
    var errorDescription: String? { "This is not a valid AI Meter pairing code. Open Connect iPhone on your computer and try again." }
}
