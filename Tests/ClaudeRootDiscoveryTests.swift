import Foundation

@main enum ClaudeRootDiscoveryTests {
    static var checks = 0
    static let manager = FileManager.default

    static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        precondition(condition(), message)
        checks += 1
    }

    static func profile(_ home: URL, _ name: String) throws -> URL {
        let folder = home.appendingPathComponent(name)
        try manager.createDirectory(at: folder.appendingPathComponent("projects"), withIntermediateDirectories: true)
        return folder
    }

    static func main() throws {
        let home = manager.temporaryDirectory.appendingPathComponent("claude-root-discovery-\(UUID().uuidString)")
        try manager.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: home) }
        let defaultProfile = try profile(home, ".claude")
        let unsigned = try profile(home, ".claude-signed-out")
        let sameAccount = try profile(home, ".claude-second-profile")
        let configured = try profile(home, "custom-history")
        let envDefault = try profile(home, "environment-profile")
        let unconfigured = try profile(home, "unconfigured-profile")
        let trash = try profile(home, ".Trash/.claude-old")
        let nested = try profile(home, "nested/.claude-old")
        let missing = home.appendingPathComponent(".claude-no-projects")
        try manager.createDirectory(at: missing, withIntermediateDirectories: true)
        let fileProfile = home.appendingPathComponent(".claude-file")
        try Data().write(to: fileProfile)
        let fileProjects = home.appendingPathComponent(".claude-project-file")
        try manager.createDirectory(at: fileProjects, withIntermediateDirectories: true)
        try Data().write(to: fileProjects.appendingPathComponent("projects"))
        // Matching synthetic identities must not collapse independent transcript folders.
        // Invalid credential files also prove discovery does not need usable credentials.
        let identity = Data(#"{"oauthAccount":{"emailAddress":"sample@example.test","organizationType":"team","organizationName":"Synthetic"}}"#.utf8)
        try identity.write(to: home.appendingPathComponent(".claude.json"))
        for folder in [defaultProfile, sameAccount] {
            try Data("not credential JSON".utf8).write(to: folder.appendingPathComponent(".credentials.json"))
            try identity.write(to: folder.appendingPathComponent(".claude.json"))
        }
        let alias = home.appendingPathComponent(".claude-alias")
        try manager.createSymbolicLink(at: alias, withDestinationURL: defaultProfile)
        let projectAlias = home.appendingPathComponent(".claude-project-alias")
        try manager.createDirectory(at: projectAlias, withIntermediateDirectories: true)
        try manager.createSymbolicLink(at: projectAlias.appendingPathComponent("projects"),
                                      withDestinationURL: defaultProfile.appendingPathComponent("projects"))
        let configuredPaths = [" ~/custom-history ", configured.appendingPathComponent("../custom-history").path,
                               "", "   ", alias.path, home.appendingPathComponent("missing-configured").path]
        let roots = LocalLogScanner.claudeRoots(home: home, default: envDefault, configured: configuredPaths)
        check(roots.first == envDefault.appendingPathComponent("projects"), "environment default stays first with original spelling")
        let expected = [envDefault, defaultProfile, unsigned, sameAccount, configured].map { $0.appendingPathComponent("projects") }
        check(Set(roots) == Set(expected), "all transcript profiles are discovered independently of credentials or account identity")
        check(roots.count == expected.count, "standardized and symlink paths count only once")
        check(roots.contains(unsigned.appendingPathComponent("projects")), "signed-out profile is included")
        check(roots.contains(sameAccount.appendingPathComponent("projects")), "separate same-account profile is not filtered by sign-in discovery")
        for excluded in [unconfigured, trash, nested, missing, fileProfile, fileProjects] {
            check(!roots.contains(excluded.appendingPathComponent("projects")), "exclude unconfigured, nested, or non-directory roots")
        }
        try verifyDesktopAgentMode(home: home, envDefault: envDefault)
        let absentDefault = home.appendingPathComponent("absent-default/../absent-default")
        let absentRoots = LocalLogScanner.claudeRoots(home: home, default: absentDefault, configured: [])
        check(absentRoots.first?.path == absentDefault.appendingPathComponent("projects").path,
              "missing default keeps its original path for coverage diagnostics and cache compatibility")
        try verifyUsage(roots: roots, unsigned: unsigned, sameAccount: sameAccount)
        print("Claude root discovery tests passed: \(checks) synthetic checks.")
    }

    static func verifyUsage(roots: [URL], unsigned: URL, sameAccount: URL) throws {
        let now = Date(timeIntervalSince1970: 1_791_180_000)
        func record(_ id: String, tokens: Int) -> String {
            "{\"type\":\"assistant\",\"timestamp\":\"\(ISO8601DateFormatter().string(from: now))\",\"message\":{\"id\":\"\(id)\",\"model\":\"synthetic-model\",\"usage\":{\"input_tokens\":\(tokens)}}}\n"
        }
        try Data((record("shared", tokens: 3) + record("unsigned", tokens: 5)).utf8)
            .write(to: unsigned.appendingPathComponent("projects/a.jsonl"))
        try Data((record("shared", tokens: 3) + record("same-account", tokens: 7)).utf8)
            .write(to: sameAccount.appendingPathComponent("projects/b.jsonl"))
        let result = LocalLogScanner(source: .claude, roots: roots, cacheURL: nil).scanResult(now: now)
        check(result.ledger.total(since: "") == 15, "unique history from both profiles survives while copied message IDs deduplicate")
        check(result.ledger.models(since: "").reduce(0) { $0 + $1.counts.requests } == 3,
              "discovery does not create duplicate usage records")
    }

    /// Claude Desktop's local agent mode keeps a Claude Code config folder per session.
    static func verifyDesktopAgentMode(home: URL, envDefault: URL) throws {
        let sessions = home.appendingPathComponent("Application Support/Claude/local-agent-mode-sessions")
        let local = try profile(sessions, "account-a/workspace-1/local_session-1/.claude")
        let ditto = try profile(sessions, "account-a/workspace-2/agent/local_ditto_session-2/.claude")
        let plugin = sessions.appendingPathComponent("account-a/workspace-1/rpm/plugin_x/.claude")
        try manager.createDirectory(at: plugin, withIntermediateDirectories: true)
        let tooDeep = try profile(sessions, "a/b/c/d/e/f/g/.claude")
        let outside = try profile(home, "outside-sessions/local_session-3/.claude")
        try manager.createSymbolicLink(at: sessions.appendingPathComponent("account-a/linked"),
                                      withDestinationURL: home.appendingPathComponent("outside-sessions"))
        let found = LocalLogScanner.desktopAgentFolders(sessions)
        let paths = found.map(\.path)
        check(paths == [local.path, ditto.path], "finds per-session folders with projects, in a stable order, spelled as given")
        check(!paths.contains(plugin.path) && !paths.contains(tooDeep.path) && !paths.contains(outside.path),
              "skips plugin folders without projects, folders past the depth limit and symlinked folders")
        let roots = LocalLogScanner.claudeRoots(home: home, default: envDefault, configured: [], desktopSessions: sessions)
        check(roots.first == envDefault.appendingPathComponent("projects"), "the default root stays first")
        let rootPaths = roots.map(\.path)
        check(rootPaths.contains(local.appendingPathComponent("projects").path)
              && rootPaths.contains(ditto.appendingPathComponent("projects").path),
              "agent-mode transcripts are scanned")
        check(LocalLogScanner.desktopAgentFolders(home.appendingPathComponent("no-such-folder")).isEmpty,
              "a missing sessions folder adds nothing")
        let now = Date(timeIntervalSince1970: 1_791_180_000)
        let line = "{\"type\":\"assistant\",\"timestamp\":\"\(ISO8601DateFormatter().string(from: now))\",\"message\":{\"id\":\"agent-mode\",\"model\":\"synthetic-model\",\"usage\":{\"input_tokens\":11}}}\n"
        try Data(line.utf8).write(to: ditto.appendingPathComponent("projects/session.jsonl"))
        let agentRoots = LocalLogScanner.desktopAgentFolders(sessions).map { $0.appendingPathComponent("projects") }
        let result = LocalLogScanner(source: .claude, roots: agentRoots, cacheURL: nil).scanResult(now: now)
        check(result.ledger.total(since: "") == 11, "agent-mode usage is counted")
    }
}
