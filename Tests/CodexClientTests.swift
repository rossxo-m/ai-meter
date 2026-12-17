import Foundation
import Darwin

/// Offline checks for the subprocess boundary; never contacts Codex or reads account data.
/// From the project root: swiftc -swift-version 5 Sources/CodexClient.swift Tests/CodexClientTests.swift -o /tmp/codex-client-tests
/// Run the resulting /tmp/codex-client-tests executable (or scripts/test.sh).
@main struct CodexClientTests {
    static func main() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent("codex-meter-client-tests-\(UUID().uuidString)")
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let fixture = root.appendingPathComponent("fake-codex")
        let modeURL = root.appendingPathComponent("fake.mode")
        let pidURL = root.appendingPathComponent("fake.pid")
        let script = #"""
        #!/bin/sh
        task_dir=${0%/*}
        printf '%s' "$$" > "$task_dir/fake.pid"
        printf '%s' "${CODEX_HOME-unset}" > "$task_dir/fake.home"
        task_mode=$(/bin/cat "$task_dir/fake.mode")
        case "$task_mode" in
          timeout) trap '' TERM; exec /bin/sleep 30 ;;
          disconnect) exit 0 ;;
        esac
        while IFS= read -r task_request; do
          case "$task_request" in
            *'"initialize"'*) printf '%s\n' '{"id":1,"result":{}}' ;;
            *'rateLimits'*)
              case "$task_mode" in
                error) printf '%s\n' '{"id":3,"error":{"code":-1,"message":"not authenticated"}}' ;;
                malformed) printf '%s\n' 'unexpected text' ;;
                *) printf '%s\n' '{"method":"irrelevant","params":{}}' '{"id":3,"result":{"rateLimits":{"primary":{"usedPercent":32}},"rateLimitResetCredits":{"availableCount":2}}}' ;;
              esac
              ;;
            *'refreshToken'*)
              case "$task_mode" in
                noaccount) printf '%s\n' '{"id":2,"error":{"code":-32601,"message":"method not found"}}' ;;
                *) printf '%s\n' '{"id":2,"result":{"account":{"type":"chatgpt","email":"person@example.com","planType":"plus"},"requiresOpenaiAuth":true}}' ;;
              esac
              ;;
          esac
        done
        """#
        try script.write(to: fixture, atomically: true, encoding: .utf8)
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.path)

        let fakeHome = root.appendingPathComponent("home")
        let alias = fakeHome.appendingPathComponent(".local/bin/codex")
        try manager.createDirectory(at: alias.deletingLastPathComponent(), withIntermediateDirectories: true)
        try manager.createSymbolicLink(at: alias, withDestinationURL: root.appendingPathComponent("removed-cli"))
        let desktopApp = root.appendingPathComponent("Moved ChatGPT.app")
        let bundled = desktopApp.appendingPathComponent("Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex")
        try manager.createDirectory(at: bundled.deletingLastPathComponent(), withIntermediateDirectories: true)
        try manager.copyItem(at: fixture, to: bundled)
        let candidates = CodexClient.executablePaths(home: fakeHome, path: "", codexApps: [desktopApp])
        precondition(candidates.first == alias, "Preserve installed CLI priority")
        precondition(CodexClient.firstExecutable(in: [alias, bundled]) == bundled,
                     "A broken CLI alias must fall back to the desktop-bundled executable")
        precondition(candidates.contains(bundled), "Find CLI inside a moved Codex desktop app")
        try manager.removeItem(at: alias)
        try manager.createSymbolicLink(at: alias, withDestinationURL: bundled)
        precondition(CodexClient.firstExecutable(in: [alias, bundled]) == alias,
                     "A valid standalone alias retains priority")

        func setMode(_ value: String) throws {
            try? manager.removeItem(at: pidURL)
            try value.write(to: modeURL, atomically: true, encoding: .utf8)
        }
        func assertStopped(allowNeverStarted: Bool = false) throws {
            if allowNeverStarted && !manager.fileExists(atPath: pidURL.path) { return }
            let pidString = try String(contentsOf: pidURL, encoding: .utf8)
            guard let pid = Int32(pidString.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                fatalError("Fixture did not save a process ID")
            }
            precondition(kill(pid, 0) != 0, "Child process still alive")
        }

        for scenario in ["ok", "noaccount", "error", "malformed", "disconnect", "timeout"] {
            try setMode(scenario)
            do {
                let data = try await CodexClient(executableURL: fixture, timeout: 0.7).readLimits()
                precondition(scenario == "ok" || scenario == "noaccount", "Unexpected success for \(scenario)")
                let account = (try JSONSerialization.jsonObject(with: data) as! [String: Any])["meterAccount"] as? [String: Any]
                precondition(scenario == "ok" ? account?["email"] as? String == "person@example.com" : account == nil,
                             "Account details are attached when available and optional otherwise")
                precondition(account?["type"] == nil, "Only email and plan are retained")
                let object = try JSONSerialization.jsonObject(with: data) as! [String: Any]
                let limits = object["rateLimits"] as! [String: Any]
                let primary = limits["primary"] as! [String: Any]
                precondition(primary["usedPercent"] as? Int == 32)
                let resets = object["rateLimitResetCredits"] as! [String: Any]
                precondition(resets["availableCount"] as? Int == 2, "Transport preserves reset metadata")
            } catch let error as CodexClientError {
                switch (scenario, error) {
                case ("error", .loginRequired), ("malformed", .invalidResponse),
                     ("disconnect", .disconnected), ("timeout", .timeout): break
                default: fatalError("Wrong error for \(scenario): \(error)")
                }
            }
            try assertStopped()
            print("PASS client \(scenario); child stopped")
        }

        // Another sign-in folder reaches only its own child process, as CODEX_HOME.
        let homeURL = root.appendingPathComponent("fake.home")
        let work = root.appendingPathComponent("home/.codex-work")
        try setMode("ok")
        _ = try await CodexClient(executableURL: fixture, timeout: 2, codexHome: work).readLimits()
        let chosen = try String(contentsOf: homeURL, encoding: .utf8)
        precondition(chosen == work.path, "CODEX_HOME names the chosen folder")
        try setMode("ok")
        _ = try await CodexClient(executableURL: fixture, timeout: 2).readLimits()
        let inherited = try String(contentsOf: homeURL, encoding: .utf8)
        precondition(inherited == (ProcessInfo.processInfo.environment["CODEX_HOME"] ?? "unset"),
                     "Without a folder the inherited environment is unchanged")
        print("PASS client CODEX_HOME per folder")

        // Discovery: `~/.codex-*` folders with a file-based sign-in, never the default folder twice.
        let homes = root.appendingPathComponent("homes")
        for name in [".codex", ".codex-work", ".codex-empty", ".codex-team", ".codexold"] {
            try manager.createDirectory(at: homes.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        for name in [".codex", ".codex-work", ".codex-team", ".codexold"] {
            try Data("{}".utf8).write(to: homes.appendingPathComponent(name).appendingPathComponent("auth.json"))
        }
        try Data().write(to: homes.appendingPathComponent(".codex-file"))
        let names = { (urls: [URL]) in urls.map(\.lastPathComponent) }
        precondition(names(CodexHomes.extra(home: homes, default: homes.appendingPathComponent(".codex"))) == [".codex-team", ".codex-work"],
                     "Only signed-in .codex-* folders are extra")
        precondition(names(CodexHomes.extra(home: homes, default: homes.appendingPathComponent(".codex-work"))) == [".codex-team"],
                     "A custom default folder is not read twice")
        print("PASS codex sign-in folder discovery")

        try setMode("timeout")
        let task = Task { try await CodexClient(executableURL: fixture).readLimits() }
        try await Task.sleep(nanoseconds: 200_000_000)
        task.cancel()
        do { _ = try await task.value; fatalError("Cancellation returned success") }
        catch is CancellationError { }
        try assertStopped(allowNeverStarted: true)
        print("PASS client cancellation; child stopped")
    }
}
