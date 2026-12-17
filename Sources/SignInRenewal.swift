import AppKit
import Foundation

/// A provider-owned login was opened; the meter does not know whether it succeeded.
struct ClaudeSignInHandoff {
    let isPending: () -> Bool
}

/// Keep a single sign-in handoff in flight, including the time the user spends in the browser.
@MainActor
final class SignInRenewal: ObservableObject {
    @Published private(set) var renewing = false
    private var handoff: ClaudeSignInHandoff?
    private let run: (ClaudeLogin) async throws -> ClaudeSignInHandoff

    init(run: ((ClaudeLogin) async throws -> ClaudeSignInHandoff)? = nil) {
        self.run = run ?? { try await ClaudeRenewal.open($0) }
    }

    func observeHandoff() {
        if let handoff, !handoff.isPending() {
            self.handoff = nil
            renewing = false
        }
    }

    @discardableResult
    func renewClaude(_ login: ClaudeLogin) async throws -> Bool {
        observeHandoff()
        guard !renewing else { return false }
        renewing = true
        do {
            handoff = try await run(login)
            observeHandoff()
            return true
        } catch {
            renewing = false
            throw error
        }
    }
}

enum ClaudeRenewalError: LocalizedError {
    case cliNotFound
    case invalidProfile
    case terminalUnavailable

    var errorDescription: String? {
        switch self {
        case .cliNotFound: return "Claude Code CLI not found. Install it, then run `claude auth login`."
        case .invalidProfile: return "Claude Code’s sign-in folder must be an absolute path."
        case .terminalUnavailable: return "Could not open Claude Code sign-in in Terminal."
        }
    }
}

enum ClaudeRenewal {
    static let arguments = ["auth", "login"]

    /// Keep only ordinary runtime variables. Provider, API, model and host session overrides
    /// never reach Claude Code. The built-in profile requires CLAUDE_CONFIG_DIR to be absent.
    static func environment(for login: ClaudeLogin, from base: [String: String], executable: URL) throws -> [String: String] {
        let allowed = ["HOME", "USER", "LOGNAME", "TMPDIR", "LANG", "LC_ALL", "LC_CTYPE", "TERM"]
        var environment = base.filter { allowed.contains($0.key) }
        environment["HOME"] = FileManager.default.homeDirectoryForCurrentUser.path
        environment["PATH"] = executable.deletingLastPathComponent().path + ":" + (base["PATH"] ?? "/usr/bin:/bin")
        if let custom = login.configDir {
            // Claude Code's Keychain namespace depends on the exact folder spelling.
            guard custom.hasPrefix("/"), URL(fileURLWithPath: custom).standardizedFileURL.path == login.key
            else { throw ClaudeRenewalError.invalidProfile }
            environment["CLAUDE_CONFIG_DIR"] = custom
        }
        return environment
    }

    @MainActor static func open(_ login: ClaudeLogin) async throws -> ClaudeSignInHandoff {
        guard let executable = findExecutable() else { throw ClaudeRenewalError.cliNotFound }
        let environment = try environment(for: login, from: ProcessInfo.processInfo.environment, executable: executable)
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent("ai-meter-sign-in-" + UUID().uuidString)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let script = directory.appendingPathComponent("Claude Code Sign-in.command")
        do {
            try ClaudeSignInSetup.script(executable: executable, environment: environment,
                                         label: login.identity?.email ?? login.name)
                .write(to: script, atomically: true, encoding: .utf8)
            try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
            let terminal = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                NSWorkspace.shared.open([script], withApplicationAt: terminal, configuration: .init()) { app, error in
                    if let error { continuation.resume(throwing: error) }
                    else if app != nil { continuation.resume() }
                    else { continuation.resume(throwing: ClaudeRenewalError.terminalUnavailable) }
                }
            }
        } catch {
            try? manager.removeItem(at: directory)
            throw error
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 15 * 60
        return ClaudeSignInHandoff {
            if ProcessInfo.processInfo.systemUptime >= deadline { try? manager.removeItem(at: directory) }
            return manager.fileExists(atPath: script.path)
        }
    }

    /// Finder-launched apps do not inherit the shell's PATH, so check the usual install locations,
    /// including Node version managers, newest version first.
    static func findExecutable(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL? {
        let manager = FileManager.default
        var candidates = [".local/bin/claude", ".claude/local/claude", ".volta/bin/claude", ".bun/bin/claude"]
            .map { home.appendingPathComponent($0) }
        candidates += ["/opt/homebrew/bin/claude", "/usr/local/bin/claude"].map { URL(fileURLWithPath: $0) }
        for (root, suffix) in [(".local/share/fnm/node-versions", "installation/bin/claude"),
                               ("Library/Application Support/fnm/node-versions", "installation/bin/claude"),
                               (".nvm/versions/node", "bin/claude")] {
            let base = home.appendingPathComponent(root)
            let versions = (try? manager.contentsOfDirectory(atPath: base.path)) ?? []
            candidates += versions.sorted { $0.compare($1, options: .numeric) == .orderedDescending }
                .map { base.appendingPathComponent($0).appendingPathComponent(suffix) }
        }
        candidates += (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":")
            .map { URL(fileURLWithPath: String($0)).appendingPathComponent("claude") }
        return candidates.first { manager.isExecutableFile(atPath: $0.path) }
    }
}

enum ClaudeSignInSetup {
    /// `~/.claude-<name>` from the email's local part (or the account UUID), first unused one.
    static func folder(home: URL, email: String?, accountUuid: String, exists: (URL) -> Bool) -> URL {
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-_.")
        func sanitized(_ source: String) -> String {
            String(source.lowercased().map { allowed.contains($0) ? $0 : "-" })
                .trimmingCharacters(in: CharacterSet(charactersIn: "-."))
        }
        let accountName = email.map { sanitized(String($0.split(separator: "@").first ?? "")) } ?? ""
        let suffixName = sanitized(String(accountUuid.prefix(8)))
        let name = accountName.isEmpty ? (suffixName.isEmpty ? "desktop" : "desktop-" + suffixName) : accountName
        var candidate = home.appendingPathComponent(".claude-" + name)
        var suffix = 2
        while exists(candidate) {
            candidate = home.appendingPathComponent(".claude-\(name)-\(suffix)")
            suffix += 1
        }
        return candidate
    }

    static func shellQuoted(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    static func script(executable: URL, environment: [String: String], label: String) -> String {
        let invocation = (["/usr/bin/env", "-i"]
            + environment.sorted { $0.key < $1.key }.map { $0.key + "=" + $0.value }
            + [executable.path] + ClaudeRenewal.arguments).map(shellQuoted).joined(separator: " ")
        return """
        #!/bin/zsh -f
        # Claude Code owns the browser sign-in. This script keeps no credentials.
        trap '/bin/rm -f -- "$0"; /bin/rmdir -- "${0:h}"' EXIT
        trap 'exit 1' HUP INT TERM
        cd -- "${0:h}" || exit 1
        /bin/echo \(shellQuoted("Sign in as \(label) in the browser that opens."))
        \(invocation)

        """
    }
}
