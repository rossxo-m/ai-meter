import Foundation

@main enum SignInSetupTests {
    static var checks = 0
    static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        precondition(condition(), message)
        checks += 1
    }

    @MainActor static func main() async throws {
        let home = URL(fileURLWithPath: "/synthetic/home")
        let none: (URL) -> Bool = { _ in false }
        check(ClaudeSignInSetup.folder(home: home, email: "Test.Name@example.test", accountUuid: "abcd", exists: none).path
              == "/synthetic/home/.claude-test.name", "named from the email's local part, lowercased")
        check(ClaudeSignInSetup.folder(home: home, email: nil, accountUuid: "ABCD1234-AAAA", exists: none).lastPathComponent
              == ".claude-desktop-abcd1234", "without an email, from the account UUID")
        check(ClaudeSignInSetup.folder(home: home, email: "a b/../c@x", accountUuid: "u", exists: none).lastPathComponent
              == ".claude-a-b-..-c", "no path separators or spaces survive")
        let taken: Set<String> = ["/synthetic/home/.claude-test", "/synthetic/home/.claude-test-2"]
        check(ClaudeSignInSetup.folder(home: home, email: "test@x", accountUuid: "u", exists: { taken.contains($0.path) }).lastPathComponent
              == ".claude-test-3", "never reuses an existing folder")
        let customPath = "/h/./.claude-o'brien"
        let executable = URL(fileURLWithPath: "/usr/local/bin/claude")
        let custom = ClaudeLogin(directory: URL(fileURLWithPath: customPath), configDir: customPath)
        let base = ["PATH": "/usr/bin", "ANTHROPIC_AUTH_TOKEN": "test-secret", "ANTHROPIC_BASE_URL": "test-proxy",
                    "CLAUDE_CODE_USE_BEDROCK": "1", "CLAUDE_CODE_OAUTH_TOKEN": "test-secret",
                    "CLAUDE_CONFIG_DIR": "/wrong"]
        let environment = try ClaudeRenewal.environment(for: custom, from: base, executable: executable)
        check(environment["CLAUDE_CONFIG_DIR"] == customPath, "Uses the exact custom spelling for the Keychain namespace")
        let script = ClaudeSignInSetup.script(executable: executable, environment: environment, label: "o'brien@x")
        check(script.contains("'CLAUDE_CONFIG_DIR=/h/./.claude-o'\\''brien'"), "Quotes the absolute profile")
        check(script.contains("'/usr/bin/env' '-i'") && script.contains("'/usr/local/bin/claude' 'auth' 'login'"),
              "Starts the provider's own sign-in without inheriting Terminal settings")
        check(!script.contains("test-secret") && !script.contains("test-proxy") && !script.contains("BEDROCK")
              && !script.contains("/wrong"), "Does not carry provider overrides or auth secrets")
        let relative = ClaudeLogin(directory: URL(fileURLWithPath: "/h/.claude"), configDir: ".claude")
        do {
            _ = try ClaudeRenewal.environment(for: relative, from: base, executable: executable)
            preconditionFailure("A relative environment profile must not silently change the Keychain namespace")
        } catch ClaudeRenewalError.invalidProfile {}

        try scriptRunsInPrivateDirectory()

        var pending = true, opened = 0
        let renewal = SignInRenewal(run: { login in
            check(login == custom, "Opens the selected profile")
            opened += 1
            return ClaudeSignInHandoff(isPending: { pending })
        })
        let first = try await renewal.renewClaude(custom)
        let duplicate = try await renewal.renewClaude(custom)
        check(first && !duplicate && renewal.renewing && opened == 1, "No duplicate flow while sign-in is pending")
        pending = false
        renewal.observeHandoff()
        check(!renewal.renewing, "When the handoff ends, sign-in can be reopened without claiming success")
        print("Sign-in setup tests passed: \(checks) synthetic checks.")
    }

    static func scriptRunsInPrivateDirectory() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent("ai-meter-sign-in-test-" + UUID().uuidString)
        let handoff = root.appendingPathComponent("private handoff")
        try manager.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: root) }
        try manager.createDirectory(at: handoff, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let attributes = try manager.attributesOfItem(atPath: handoff.path)
        guard let device = attributes[.systemNumber] as? NSNumber,
              let inode = attributes[.systemFileNumber] as? NSNumber else {
            preconditionFailure("Could not identify the private handoff directory")
        }
        let expected = "\(device):\(inode)"
        let executable = root.appendingPathComponent("fake-claude")
        try "#!/bin/sh\n/usr/bin/stat -f '%d:%i' .\n".write(to: executable, atomically: true, encoding: .utf8)
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

        let script = handoff.appendingPathComponent("Claude Code Sign-in.command")
        try ClaudeSignInSetup.script(executable: executable, environment: [:], label: "synthetic")
            .write(to: script, atomically: true, encoding: .utf8)
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let process = Process()
        process.executableURL = script
        process.currentDirectoryURL = root
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
        check(process.terminationStatus == 0 && lines.last.map { String($0) } == expected,
              "The CLI runs in the private handoff directory, independent of Terminal’s starting directory")
        check(!manager.fileExists(atPath: handoff.path), "The finished script removes the handoff directory")
    }
}
