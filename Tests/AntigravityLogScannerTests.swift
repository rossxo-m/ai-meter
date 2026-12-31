import CommonCrypto
import Foundation
import CryptoKit
import SQLite3

@main
struct AntigravityLogScannerTests {
    static let epoch = Date(timeIntervalSince1970: 1_800_000_000)

    static func main() async throws {
        try await antigravityModelCatalogAndSQLiteScan()
        try antigravityT3RootDiscoveryAndScan()
        try await antigravityDaemonDiscovery()
        try codexSymlinkDiscoveryAndScanning()
        try claudeAccountReconciliationAndAmbiguityGuard()
        try quotaIdentityResolverForClaudeDesktopAndCodex()
        try await claudeVerifiedProfilePersistenceAndPacing()
        try syncPeerCoveragePreservesUTCIntervalsAndAntigravity()
        try cursorSafeStorageDiagnostics()
        try await activityExclusionControls()
        try await cursorKeychainAccess()
        try await privateFilesAndProfileClamp()
        try antigravityScannerHardening()
        print("AntigravityLogScanner & Account Reconciliation tests passed")
    }

    // MARK: - Protobuf & SQLite Helpers

    private static func encodeVarint(_ value: UInt64) -> Data {
        var v = value
        var data = Data()
        while true {
            let byte = UInt8(v & 0x7F)
            v >>= 7
            if v == 0 {
                data.append(byte)
                return data
            }
            data.append(byte | 0x80)
        }
    }

    private static func protoVarintField(_ field: Int, value: UInt64) -> Data {
        var data = encodeVarint(UInt64((field << 3) | 0))
        data.append(encodeVarint(value))
        return data
    }

    private static func protoBytesField(_ field: Int, bytes: Data) -> Data {
        var data = encodeVarint(UInt64((field << 3) | 2))
        data.append(encodeVarint(UInt64(bytes.count)))
        data.append(bytes)
        return data
    }

    private static func protoStringField(_ field: Int, _ text: String) -> Data {
        protoBytesField(field, bytes: Data(text.utf8))
    }

    private static func protoTimestamp(_ date: Date) -> Data {
        let secs = Int64(floor(date.timeIntervalSince1970))
        let nanos = Int64((date.timeIntervalSince1970 - Double(secs)) * 1_000_000_000)
        var msg = protoVarintField(1, value: UInt64(bitPattern: secs))
        if nanos > 0 { msg.append(protoVarintField(2, value: UInt64(nanos))) }
        return msg
    }

    private static func execSQLite(at url: URL, statements: [String], blobBindings: [(sql: String, blobs: [Data])] = []) throws {
        var db: OpaquePointer?
        guard sqlite3_open(url.path, &db) == SQLITE_OK, let db else {
            throw NSError(domain: "AntigravityLogScannerTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to open SQLite DB"])
        }
        defer { sqlite3_close(db) }
        for sql in statements {
            var err: UnsafeMutablePointer<CChar>?
            if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK {
                let msg = err.map { String(cString: $0) } ?? "unknown error"
                sqlite3_free(err)
                throw NSError(domain: "AntigravityLogScannerTests", code: 2, userInfo: [NSLocalizedDescriptionKey: msg])
            }
        }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for item in blobBindings {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, item.sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                throw NSError(domain: "AntigravityLogScannerTests", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to prepare SQLite statement"])
            }
            defer { sqlite3_finalize(stmt) }
            for (idx, blob) in item.blobs.enumerated() {
                blob.withUnsafeBytes { ptr in
                    _ = sqlite3_bind_blob(stmt, Int32(idx + 1), ptr.baseAddress, Int32(blob.count), transient)
                }
            }
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                throw NSError(domain: "AntigravityLogScannerTests", code: 4, userInfo: [NSLocalizedDescriptionKey: "Failed to step SQLite statement"])
            }
        }
    }

    // MARK: - 1. Antigravity Model Catalog + SQLite Conversation Scanner

    static func antigravityModelCatalogAndSQLiteScan() async throws {
        let manager = FileManager.default
        let temp = manager.temporaryDirectory.appendingPathComponent("ag-scan-test-\(UUID().uuidString)")
        try manager.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: temp) }

        let cacheDir = temp.appendingPathComponent("cache", isDirectory: true)
        let convRoot1 = temp.appendingPathComponent("antigravity/conversations", isDirectory: true)
        let convRoot2 = temp.appendingPathComponent("antigravity-cli/conversations", isDirectory: true)
        let summaryDB = temp.appendingPathComponent("antigravity/conversation_summaries.db")
        try manager.createDirectory(at: convRoot1, withIntermediateDirectories: true)
        try manager.createDirectory(at: convRoot2, withIntermediateDirectories: true)

        // Feed synthetic GetUserStatus into AntigravityModelCatalog
        let statusPayload: [String: Any] = [
            "userStatus": [
                "email": "test@example.com",
                "cascadeModelConfigData": [
                    "clientModelConfigs": [
                        ["label": "Claude Sonnet 4.6 (Thinking)", "modelOrAlias": ["model": "MODEL_PLACEHOLDER_M35"]],
                        ["label": "Gemini 3.1 Pro", "modelId": "gemini-3-1-pro"]
                    ]
                ]
            ]
        ]
        let statusData = try JSONSerialization.data(withJSONObject: statusPayload)
        precondition(AntigravityModelCatalog.record(userStatusData: statusData, cacheDirectory: cacheDir),
                     "Model catalog should extract clientModelConfigs")
        let loadedCatalog = AntigravityModelCatalog.load(cacheDirectory: cacheDir)
        precondition(loadedCatalog.enumStrings["MODEL_PLACEHOLDER_M35"] == "Claude Sonnet 4.6 (Thinking)")
        precondition(loadedCatalog.enumStrings["gemini-3-1-pro"] == "Gemini 3.1 Pro")

        // Build conversation_summaries.db with parent workspace + subagent inheritance
        try execSQLite(at: summaryDB, statements: [
            "CREATE TABLE conversation_summaries (conversation_id TEXT PRIMARY KEY, workspace_uris TEXT, parent_conversation_id TEXT);",
            "INSERT INTO conversation_summaries VALUES ('parent-1', '[\"file:///Users/demo/Developer/MyApp\"]', NULL);",
            "INSERT INTO conversation_summaries VALUES ('child-1', NULL, 'parent-1');"
        ])

        // Build parent-1.db in WAL mode without checkpointing
        let event1Time = epoch.addingTimeInterval(-600)
        let event2Time = epoch.addingTimeInterval(-300)

        func makeUsageBlob(modelInt: Int, input: UInt64, output: UInt64, cacheRead: UInt64, messageID: String) -> Data {
            var u = protoVarintField(1, value: UInt64(modelInt))
            if input > 0 { u.append(protoVarintField(2, value: input)) }
            if output > 0 { u.append(protoVarintField(3, value: output)) }
            if cacheRead > 0 { u.append(protoVarintField(5, value: cacheRead)) }
            u.append(protoStringField(7, messageID))
            return u
        }

        // step metadata: f6=timestamp, f9=usage, f12=executionID
        let usage1 = makeUsageBlob(modelInt: 12, input: 120, output: 30, cacheRead: 400, messageID: "msg-1")
        var stepMeta1 = protoBytesField(6, bytes: protoTimestamp(event1Time))
        stepMeta1.append(protoBytesField(9, bytes: usage1))
        stepMeta1.append(protoStringField(12, "exec-1"))

        // gen_metadata: f1=chatModel(f3=enumInt, f4=usage, f19=responseModel, f21=modelDisplayName), f4=executionID
        var chat1 = protoVarintField(3, value: 12)
        chat1.append(protoBytesField(4, bytes: usage1))
        chat1.append(protoStringField(19, "claude-sonnet-4-6"))
        chat1.append(protoStringField(21, "Claude Sonnet 4.6 (Thinking)"))
        var genMeta1 = protoBytesField(1, bytes: chat1)
        genMeta1.append(protoStringField(4, "exec-1"))

        let dbParent = convRoot1.appendingPathComponent("parent-1.db")
        try execSQLite(at: dbParent, statements: [
            "PRAGMA journal_mode=WAL;",
            "CREATE TABLE steps (idx INTEGER PRIMARY KEY, metadata BLOB);",
            "CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB);"
        ], blobBindings: [
            ("INSERT INTO steps (idx, metadata) VALUES (1, ?);", [stepMeta1]),
            ("INSERT INTO gen_metadata (idx, data) VALUES (1, ?);", [genMeta1])
        ])

        // Duplicate msg-1 in child-1 inside convRoot2 PLUS unique msg-2 inheriting parent workspace
        let usage2 = makeUsageBlob(modelInt: 14, input: 50, output: 10, cacheRead: 0, messageID: "msg-2")
        var stepMetaDup = protoBytesField(6, bytes: protoTimestamp(event1Time))
        stepMetaDup.append(protoBytesField(9, bytes: usage1))
        var stepMeta2 = protoBytesField(6, bytes: protoTimestamp(event2Time))
        stepMeta2.append(protoBytesField(9, bytes: usage2))

        var chat2 = protoVarintField(3, value: 14)
        chat2.append(protoBytesField(4, bytes: usage2))
        chat2.append(protoStringField(21, "Gemini 3.1 Pro"))
        let genMeta2 = protoBytesField(1, bytes: chat2)

        let dbChild = convRoot2.appendingPathComponent("child-1.db")
        try execSQLite(at: dbChild, statements: [
            "CREATE TABLE steps (idx INTEGER PRIMARY KEY, metadata BLOB);",
            "CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB);"
        ], blobBindings: [
            ("INSERT INTO steps (idx, metadata) VALUES (1, ?);", [stepMetaDup]),
            ("INSERT INTO gen_metadata (idx, data) VALUES (1, ?);", [genMeta1]),
            ("INSERT INTO steps (idx, metadata) VALUES (2, ?);", [stepMeta2]),
            ("INSERT INTO gen_metadata (idx, data) VALUES (2, ?);", [genMeta2])
        ])

        let context = ActivityDayContext(timeZone: TimeZone(identifier: "UTC")!)
        let scanner = AntigravityLogScanner(roots: [convRoot1, convRoot2], cacheURL: cacheDir,
                                            summaryDatabases: [summaryDB], dayContext: context)
        let first = scanner.scanResult(now: epoch)
        let total = first.ledger.counts(since: "1970-01-01")
        precondition(total.input == 170 && total.output == 40 && total.cacheRead == 400 && total.total == 610,
                     "Disjoint tokens counted once and deduped across roots; got input=\(total.input) out=\(total.output) cr=\(total.cacheRead)")
        let myAppTokens = first.ledger.projects.values.reduce(0) { $0 + ($1["MyApp"] ?? 0) }
        precondition(myAppTokens == 610,
                     "Both parent and child inherited workspace MyApp from conversation_summaries.db")
        precondition(first.coverageEvidence?.status == "complete" && first.coverageEvidence?.fine != nil,
                     "Antigravity scan establishes complete coverage including fine intervals")

        // Incremental cache reuse: rescan without changes reads 0 bytes
        let second = scanner.scanResult(now: epoch.addingTimeInterval(30))
        precondition(second.bytesRead == 0 && second.ledger.counts(since: "1970-01-01") == total,
                     "Unchanged Antigravity SQLite DBs must reuse cached contributions with 0 bytes read")

        // Archive preservation when a conversation DB is removed
        try manager.removeItem(at: dbParent)
        let afterDelete = scanner.scanResult(now: epoch.addingTimeInterval(60))
        precondition(afterDelete.ledger.counts(since: "1970-01-01") == total,
                     "Deleted Antigravity conversation DBs retain archived token history")
    }

    // MARK: - 2. Antigravity Daemon JSON Discovery

    static func antigravityDaemonDiscovery() async throws {
        let manager = FileManager.default
        let temp = manager.temporaryDirectory.appendingPathComponent("ag-daemon-\(UUID().uuidString)")
        try manager.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: temp) }

        let liveFile = temp.appendingPathComponent("hub_1001.json")
        let deadFile = temp.appendingPathComponent("hub_9999.json")
        try #"{"pid":1001,"httpsPort":60838,"httpPort":60839,"csrfToken":"tok-live"}"#.write(to: liveFile, atomically: true, encoding: .utf8)
        try #"{"pid":9999,"httpsPort":60900,"httpPort":60901,"csrfToken":"tok-dead"}"#.write(to: deadFile, atomically: true, encoding: .utf8)

        let processes: [(pid: Int32, line: String, image: String)] = [
            (1001, "1001 /Applications/Antigravity.app/Contents/Resources/bin/language_server",
             "/Applications/Antigravity.app/Contents/Resources/bin/language_server")
        ]
        let found = await AntigravityServer.discover(processes: processes, daemonDirectories: [temp]) { pid in
            pid == 1001 ? [60838, 60839] : []
        }
        precondition(found.count == 1 && found[0].csrfToken == "tok-live" && found[0].ports == [60838, 60839],
                     "Daemon JSON discovers flagless language_server by live PID and rejects dead PIDs")
    }

    // MARK: - 3. Codex Symlink Resolution & Scanning

    static func codexSymlinkDiscoveryAndScanning() throws {
        let manager = FileManager.default
        let temp = manager.temporaryDirectory.appendingPathComponent("codex-sym-\(UUID().uuidString)")
        try manager.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: temp) }

        let home = temp.appendingPathComponent("home", isDirectory: true)
        let shared = temp.appendingPathComponent("shared-codex", isDirectory: true)
        let sharedSessions = shared.appendingPathComponent("sessions", isDirectory: true)
        let folderA = home.appendingPathComponent(".codex-alpha", isDirectory: true)
        let folderB = home.appendingPathComponent(".codex-beta", isDirectory: true)
        try manager.createDirectory(at: sharedSessions, withIntermediateDirectories: true)
        try manager.createDirectory(at: folderA, withIntermediateDirectories: true)
        try manager.createDirectory(at: folderB, withIntermediateDirectories: true)

        try manager.createSymbolicLink(at: folderA.appendingPathComponent("sessions"), withDestinationURL: sharedSessions)
        try manager.createSymbolicLink(at: folderB.appendingPathComponent("sessions"), withDestinationURL: sharedSessions)

        let roots = LocalLogScanner.codexRoots(default: home.appendingPathComponent(".codex"), extra: [folderA, folderB])
        let canonicalShared = sharedSessions.resolvingSymlinksInPath().path
        let resolvedMatches = roots.filter { $0.resolvingSymlinksInPath().path == canonicalShared }
        precondition(roots.count == 3 && resolvedMatches.count == 1 && resolvedMatches[0].path == canonicalShared,
                     "Symlinked .codex-* folders resolve to canonical directory targets and deduplicate")

        let logFile = sharedSessions.appendingPathComponent("2026-12-13.jsonl")
        let entry = #"{"timestamp":"2026-12-13T12:00:00Z","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":100,"cached_input_tokens":20,"cache_write_input_tokens":0,"output_tokens":15},"total_token_usage":{"total_tokens":115}}}}"# + "\n"
        try entry.write(to: logFile, atomically: true, encoding: .utf8)

        let scanner = LocalLogScanner(source: .codex, roots: roots, cacheURL: temp.appendingPathComponent("cache"))
        let scan = scanner.scanResult(now: Date(timeIntervalSince1970: 1_800_000_000))
        precondition(scan.ledger.counts(since: "2026-01-01").total == 115 && scan.coverage == nil,
                     "Resolved symlinked Codex root scans cleanly with zero ENOTDIR coverage failure")
    }

    // MARK: - 4. Claude Account Legacy Reconciliation & Ambiguity Guard

    @MainActor static func claudeAccountReconciliationAndAmbiguityGuard() throws {
        let suite = "claude-reconcile-\(UUID().uuidString)"
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }

        let window = UsageEntry(id: "claude/weekly_all", bucketId: "claude", bucketName: "Weekly",
                                window: RateLimitWindow(usedPercent: 12, windowDurationMins: 10_080, resetsAt: nil))
        let older = epoch.addingTimeInterval(-3_600)

        let legacySameEmail = CachedAccount(email: "user@example.test", plan: "Max 5x", workspace: "Team A",
                                            entries: [window], availableResetCount: nil, updatedAt: older)
        var verifiedOwner = CachedAccount(email: "user@example.test", plan: "Max 5x", workspace: "Team A",
                                          entries: [window], availableResetCount: nil, updatedAt: epoch)
        verifiedOwner.accountUuid = "acct-1"
        verifiedOwner.claudeOrganizationUuid = "org-1"

        var orphanLegacy = CachedAccount(email: "solo@example.test", plan: "Pro", workspace: nil,
                                         entries: [window], availableResetCount: nil, updatedAt: older)
        orphanLegacy.device = "PeerPC"

        var ambiguousA = CachedAccount(email: "multi@example.test", plan: "Pro", workspace: "Org One",
                                       entries: [window], availableResetCount: nil, updatedAt: epoch)
        ambiguousA.accountUuid = "acct-multi"
        ambiguousA.claudeOrganizationUuid = "org-m1"
        var ambiguousB = CachedAccount(email: "multi@example.test", plan: "Pro", workspace: "Org Two",
                                       entries: [window], availableResetCount: nil, updatedAt: epoch)
        ambiguousB.accountUuid = "acct-multi"
        ambiguousB.claudeOrganizationUuid = "org-m2"
        let ambiguousLegacy = CachedAccount(email: "multi@example.test", plan: "Pro", workspace: nil,
                                            entries: [window], availableResetCount: nil, updatedAt: older)

        let cache = AccountCache(preferences: prefs, key: "claudeAccountCache")
        cache.replaceAccountsForTests([legacySameEmail, verifiedOwner, orphanLegacy, ambiguousA, ambiguousB, ambiguousLegacy])

        let localIdentities = [
            ClaudeOwnerIdentity(email: "solo@example.test", workspace: "Solo WS",
                                accountUuid: "acct-solo", organizationUuid: "org-solo")
        ]
        let changed = cache.reconcileLegacyClaudeAccounts(localIdentities: localIdentities)
        precondition(changed, "Unambiguous legacy rows must reconcile")
        precondition(!cache.accounts.contains(where: { $0.email == "user@example.test" && $0.claudeOwnerKey == nil }),
                     "Superseded local legacy duplicate is pruned")
        precondition(cache.accounts.first(where: { $0.email == "solo@example.test" })?.claudeOwnerKey == "9:acct-solo8:org-solo",
                     "Orphan peer legacy row with single proven org receives exact account/org UUIDs")
        precondition(cache.accounts.contains(where: { $0.email == "multi@example.test" && $0.claudeOwnerKey == nil }),
                     "Ambiguous multi-org email with no unique workspace MUST NOT be auto-attributed")
        _ = legacySameEmail.email
    }

    // MARK: - 5. QuotaIdentityResolver for Claude Desktop & Codex Logs

    static func quotaIdentityResolverForClaudeDesktopAndCodex() throws {
        let manager = FileManager.default
        let temp = manager.temporaryDirectory.appendingPathComponent("quota-resolve-\(UUID().uuidString)")
        try manager.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: temp) }

        let org1 = "FC60815B-1111-2222-3333-444455556666"
        let orgDigest = SHA256.hash(data: Data(org1.utf8)).map { String(format: "%02x", $0) }.joined()
        let recoveredClaude = QuotaRecoveredSeries(
            id: "claude/\(orgDigest)/fh",
            provider: .claude,
            title: "Claude Desktop · 5 hours · organization \(orgDigest.prefix(6))",
            windowMinutes: 300,
            points: [.init(date: epoch.addingTimeInterval(-60), used: 25, reset: nil)],
            estimatedPoints: []
        )

        // Codex recovery with session_meta creator_account_id
        let codexSessions = temp.appendingPathComponent(".codex/sessions", isDirectory: true)
        try manager.createDirectory(at: codexSessions, withIntermediateDirectories: true)
        let acctID = "acct-codex-123"
        let t = ISO8601DateFormatter().string(from: epoch.addingTimeInterval(-120))
        let receipt = #"{"timestamp":"\#(t)","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":50}},"rate_limits":{"limit_id":"codex","plan_type":"pro","primary":{"used_percent":40,"window_minutes":300}}}}"#
        let lines = [
            #"{"type":"session_meta","payload":{"creator_account_id":"\#(acctID)"}}"#,
            receipt
        ].joined(separator: "\n") + "\n"
        try lines.write(to: codexSessions.appendingPathComponent("log.jsonl"), atomically: true, encoding: .utf8)

        let recovered = QuotaLogRecovery.recover(home: temp, now: epoch)
        let codexSeries = recovered.series.first { $0.provider == .codex }!
        precondition(codexSeries.accountDigests?.count == 1, "Single-account Codex recovery records hashed digest")
        let encoded = String(decoding: try JSONEncoder().encode(recovered), as: UTF8.self)
        precondition(!encoded.contains(acctID), "Raw creator_account_id must never appear in recovery output")

        var state = QuotaArchiveState()
        state.recovered = [recoveredClaude, codexSeries]
        let ownerNamespace = "account-v2/claude/" + ClaudeQuotaOwner.scopedIdentity(
            ClaudeQuotaOwner.ownerKey(account: "acct-claude-1", organization: org1)!) + "/7:Max 20x"
        state.merge([ownerNamespace: ["claude/weekly_all/minutes:10080": [.init(time: epoch, used: 30, resetsAt: nil)]]], now: epoch)

        let resolver = QuotaIdentityResolver.build(
            claudeAccounts: [],
            codexAccounts: [],
            claudeLocal: [.init(email: "user@example.test", workspace: "Example Org",
                              accountUuid: "acct-claude-1", organizationUuid: org1)],
            codexLocal: [.init(accountId: acctID, email: "codex@example.test")]
        )
        let resolvedRows = QuotaArchiveSeries.rows(state, resolver: resolver)
        precondition(resolvedRows.contains { $0.id == "recovered/claude/\(orgDigest)/fh" && $0.title.contains("user@example.test") },
                     "Claude Desktop SHA-256 series resolves to matching local email")
        precondition(resolvedRows.contains { $0.id == "recovered/\(codexSeries.id)" && $0.title.contains("codex@example.test") },
                     "Codex recovered series resolves when all receipts match one local Codex account_id")
        precondition(resolvedRows.contains { $0.id.hasPrefix(ownerNamespace) && $0.title.contains("user@example.test") },
                     "Owner-scoped archive sample series shows resolved email instead of opaque hash")
    }

    // MARK: - 6. Durable ClaudeVerifiedProfiles + Sequential readAll Pacing

    static func claudeVerifiedProfilePersistenceAndPacing() async throws {
        let manager = FileManager.default
        let temp = manager.temporaryDirectory.appendingPathComponent("claude-prof-\(UUID().uuidString)")
        try manager.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: temp) }

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let idA = ClaudeIdentity(email: "a@example.test", accountUuid: "acct-a", organizationUuid: "org-a")
        let idB = ClaudeIdentity(email: "b@example.test", accountUuid: "acct-b", organizationUuid: "org-b")
        let credsA = ClaudeCredentials(data: Data(#"{"claudeAiOauth":{"accessToken":"tok-a","expiresAt":1800050000}}"#.utf8))!

        let profiles1 = ClaudeVerifiedProfiles(directory: temp, profileTTL: 6 * 3_600)
        let entry = ClaudeVerifiedProfiles.Entry(
            fingerprint: credsA.fingerprint,
            profile: ClaudeOAuthProfile(identity: idA, plan: "Max 5x"),
            verifiedAt: now,
            expiresAt: now.addingTimeInterval(6 * 3_600)
        )
        await profiles1.store(entry, for: "/tmp/claude-a", at: now)

        let plistURL = temp.appendingPathComponent("claude-verified-profiles.v1.plist")
        let perms = (try manager.attributesOfItem(atPath: plistURL.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0
        precondition(perms & 0o777 == 0o600, "Verified profile cache must use 0600 permissions")

        let profiles2 = ClaudeVerifiedProfiles(directory: temp, profileTTL: 6 * 3_600)
        let reloaded = await profiles2.entry(for: "/tmp/claude-a", at: now.addingTimeInterval(3_600))
        precondition(reloaded != nil && reloaded?.matches(credsA.fingerprint) == true &&
                     reloaded?.profile.identity.email == "a@example.test",
                     "Durable profile attestation survives actor reload for unchanged bearer")

        // Verify readAll runs sequentially with requestSpacing without concurrent burst
        actor Tracker {
            var active = 0
            var maxActive = 0
            var starts: [Date] = []
            func begin() { active += 1; maxActive = max(maxActive, active); starts.append(Date()) }
            func end() { active -= 1 }
        }
        let tracker = Tracker()
        var loginA = ClaudeLogin(directory: temp.appendingPathComponent("a"), configDir: "/tmp/a")
        loginA.identity = idA
        var loginB = ClaudeLogin(directory: temp.appendingPathComponent("b"), configDir: "/tmp/b")
        loginB.identity = idB

        var client = ClaudeClient(cooldown: ClaudeUsageCooldown(), profileCache: ClaudeVerifiedProfiles())
        client.clock = { now }
        client.identityRevision = { ClaudeIdentityRevision(identity: $0.identity, modified: nil, size: nil, file: nil) }
        client.loadCredentials = { login in
            let tok = login.identity?.accountUuid == "acct-a" ? "tok-a" : "tok-b"
            return ClaudeCredentials(data: Data("{\"claudeAiOauth\":{\"accessToken\":\"\(tok)\",\"expiresAt\":1800050000}}".utf8))!
        }
        client.requestProfile = { headers in
            let id = headers["Authorization"] == "Bearer tok-a" ? idA : idB
            let data = Data("{\"account\":{\"uuid\":\"\(id.accountUuid!)\",\"email\":\"\(id.email)\"},\"organization\":{\"uuid\":\"\(id.organizationUuid!)\",\"plan_display_name\":\"Pro\"}}".utf8)
            return ProviderHTTP.Response(data: data, status: 200)
        }
        client.request = { _ in
            await tracker.begin()
            try? await Task.sleep(nanoseconds: 25_000_000)
            await tracker.end()
            return ProviderHTTP.Response(data: Data(#"{"five_hour":{"utilization":10}}"#.utf8), status: 200)
        }
        client.requestSpacing = 0.08
        let results = await ClaudeClient.readAll([loginA, loginB], now: now, client: client)
        precondition(results.count == 2 && (try? results[0].get()) != nil && (try? results[1].get()) != nil)
        let maxActive = await tracker.maxActive
        let starts = await tracker.starts
        precondition(maxActive == 1 && starts.count == 2 && starts[1].timeIntervalSince(starts[0]) >= 0.08,
                     "readAll must execute distinct owner groups sequentially with spacing instead of concurrent bursts")
    }

    // MARK: - 7. Sync Peer Coverage Merge

    static func syncPeerCoveragePreservesUTCIntervalsAndAntigravity() throws {
        let fetchedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let iso = ISO8601DateFormatter()
        let start = iso.string(from: fetchedAt.addingTimeInterval(-3_600))
        let end = iso.string(from: fetchedAt.addingTimeInterval(-60))
        let payload: [String: Any] = [
            "schema": "ai-meter.snapshot/1",
            "version": 1,
            "generated_at": iso.string(from: fetchedAt.addingTimeInterval(-30)),
            "device": ["id": "peer-win", "name": "desktop-test", "platform": "windows"],
            "activity": [
                "day_history_version": 1,
                "device_day_history": [:],
                "device": ["2026-12-13": ["claude": ["sonnet": ["input": 10]]]],
                "device_day_coverage": [
                    "claude": [
                        "status": "unknown",
                        "reason": "Partial desktop history"
                    ]
                ],
                "device_coverage": [
                    "claude": [
                        "status": "complete",
                        "daily": ["since": start, "through": end],
                        "hourly": ["since": start, "through": end],
                        "fine": ["since": start, "through": end]
                    ],
                    "antigravity": [
                        "status": "complete",
                        "daily": ["since": start, "through": end],
                        "hourly": ["since": start, "through": end],
                        "fine": ["since": start, "through": end]
                    ]
                ]
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        let peer = PeerDevice.parse(data, fetchedAt: fetchedAt, overrides: UserOverrides())
        precondition(peer != nil)
        precondition(peer?.coverage[.claude]?.hourly != nil && peer?.coverage[.claude]?.fine != nil,
                     "Peer civil-day unknown status must retain valid UTC hourly/fine intervals from device_coverage")
        precondition(peer?.coverage[.claude]?.daily == nil,
                     "Unqualified civil day remains nil even while UTC hourly/fine intervals survive")
        precondition(peer?.coverage[.antigravity]?.status == "complete",
                     "PeerDevice parses Antigravity coverage from snapshots")
    }

    // MARK: - 8. Cursor Encrypted Safe Storage Error & Decryption Round-Trip

    static func cursorSafeStorageDiagnostics() throws {
        let manager = FileManager.default
        let temp = manager.temporaryDirectory.appendingPathComponent("cursor-safe-\(UUID().uuidString)")
        try manager.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: temp) }

        let dbURL = temp.appendingPathComponent("state.vscdb")
        try execSQLite(at: dbURL, statements: [
            "CREATE TABLE ItemTable (key TEXT UNIQUE ON CONFLICT REPLACE, value BLOB);",
            "INSERT INTO ItemTable VALUES ('cursorAuth/accessToken', 'cursor-safe-storage:v1:encryptedpayload');"
        ])

        do {
            _ = try CursorSession.load(from: dbURL, mode: .request)
            preconditionFailure("Expected encryptedStorage error")
        } catch CursorClientError.encryptedStorage {
            let desc = CursorClientError.encryptedStorage.errorDescription ?? ""
            precondition(desc.contains("Keychain") && desc.contains("Read Cursor sign-in from Keychain"),
                         "Error explains the encrypted storage and the opt-in")
        }

        // Round-trip Electron v10 AES-128-CBC safeStorage decryption with a synthetic Keychain password
        let payloadJSON = Data(#"{"sub":"auth0|user_cursor_123","exp":1900000000}"#.utf8)
        let b64Payload = payloadJSON.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let jwt = "eyJhbGciOiJIUzI1NiJ9.\(b64Payload).sig"
        let password = "synthetic-cursor-keychain-secret"
        let key = CursorSafeStorage.deriveKey(password: password)!
        let iv = [UInt8](repeating: 0x20, count: kCCBlockSizeAES128)
        let plain = Array(jwt.utf8)
        var cipher = [UInt8](repeating: 0, count: plain.count + kCCBlockSizeAES128)
        var cipherLen = 0
        let status = key.withUnsafeBytes { keyBuf in
            CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                    keyBuf.baseAddress, kCCKeySizeAES128, iv, plain, plain.count, &cipher, cipher.count, &cipherLen)
        }
        precondition(status == kCCSuccess && cipherLen > 0)
        var envelopeBytes = Data("v10".utf8)
        envelopeBytes.append(contentsOf: cipher.prefix(cipherLen))
        let envelope = "cursor-safe-storage:v1:" + envelopeBytes.base64EncodedString()

        let dbValid = temp.appendingPathComponent("state-valid.vscdb")
        try execSQLite(at: dbValid, statements: [
            "CREATE TABLE ItemTable (key TEXT UNIQUE ON CONFLICT REPLACE, value BLOB);",
            "INSERT INTO ItemTable VALUES ('cursorAuth/accessToken', '\(envelope)');"
        ])
        let session = try CursorSession.load(from: dbValid, mode: .request) { raw in
            CursorSafeStorage.decrypt(raw, password: password)
        }
        precondition(session.subject == "auth0|user_cursor_123" && session.userId == "user_cursor_123",
                     "Valid Electron v10 safeStorage envelope decrypts to CursorSession")

        do {
            _ = try CursorSession.load(from: dbValid, mode: .request) { raw in
                CursorSafeStorage.decrypt(raw, password: "wrong-password")
            }
            preconditionFailure("Wrong Keychain password must fail closed with encryptedStorage")
        } catch CursorClientError.encryptedStorage {}
    }

    // MARK: - 9. ActivityStore Exclusion Controls

    @MainActor static func activityExclusionControls() async throws {
        let suite = "activity-exclude-\(UUID().uuidString)"
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }

        let store = ActivityStore(accounts: AccountCache(preferences: prefs), preferences: prefs, cacheDirectory: nil)
        store.setProviderExcluded(.cursor, true)
        precondition(store.excludedProviders.contains(.cursor))
        let chartEnabled = store.chartEnabled([.codex, .claude, .cursor, .antigravity])
        precondition(chartEnabled == [.codex, .claude, .antigravity],
                     "Excluded provider drops out of combined chart providers while staying saved cleanly")
        let restored = ActivityStore(accounts: AccountCache(preferences: prefs), preferences: prefs, cacheDirectory: nil)
        precondition(restored.excludedProviders == [.cursor], "Activity provider exclusion persists across restarts")
    }

    // MARK: - 10. T3 Code Antigravity ACP Root Discovery & Sibling Summary Attribution

    static func antigravityT3RootDiscoveryAndScan() throws {
        let manager = FileManager.default
        let temp = manager.temporaryDirectory.appendingPathComponent("ag-t3-roots-\(UUID().uuidString)")
        try manager.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: temp) }

        let fakeHome = temp.appendingPathComponent("home", isDirectory: true)
        let geminiDefault = fakeHome.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
        let geminiExtra = fakeHome.appendingPathComponent(".gemini/antigravity-custom/conversations", isDirectory: true)
        let t3ProfileA = fakeHome.appendingPathComponent(".t3/userdata/providers/antigravity/profile-aaa/antigravity-acp/conversations", isDirectory: true)
        let t3ProfileB = fakeHome.appendingPathComponent(".t3/userdata/providers/antigravity/profile-bbb/antigravity-acp/conversations", isDirectory: true)
        let t3UsageHome = fakeHome.appendingPathComponent(".t3/userdata/providers/antigravity/profile-aaa/usage-home/.gemini/antigravity-cli/conversations", isDirectory: true)
        let outsideTarget = temp.appendingPathComponent("outside-profile", isDirectory: true)
        for dir in [geminiDefault, geminiExtra, t3ProfileA, t3ProfileB, t3UsageHome,
                    outsideTarget.appendingPathComponent("antigravity-acp/conversations", isDirectory: true)] {
            try manager.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        // Symlinked profile directory under ~/.t3/userdata/providers/antigravity must be skipped.
        let symlinkProfile = fakeHome.appendingPathComponent(".t3/userdata/providers/antigravity/profile-symlink", isDirectory: true)
        try manager.createSymbolicLink(at: symlinkProfile, withDestinationURL: outsideTarget)

        let discovered = AntigravityLogScanner.defaultRoots(home: fakeHome)
        let discoveredPaths = Set(discovered.map(\.path))
        let canonical = { (url: URL) in url.standardizedFileURL.resolvingSymlinksInPath().path }
        precondition(discoveredPaths.contains(canonical(geminiDefault)), "Includes ~/.gemini/antigravity/conversations")
        precondition(discoveredPaths.contains(canonical(geminiExtra)), "Includes extra ~/.gemini/antigravity-* roots")
        precondition(discoveredPaths.contains(canonical(t3ProfileA)), "Includes T3 ACP profile A conversations")
        precondition(discoveredPaths.contains(canonical(t3ProfileB)), "Includes T3 ACP profile B conversations")
        precondition(discoveredPaths.contains(canonical(t3UsageHome)), "Includes T3 usage-home Antigravity conversations")
        precondition(!discoveredPaths.contains(canonical(outsideTarget.appendingPathComponent("antigravity-acp/conversations"))),
                     "Skips symlinked T3 profile directories")

        let summaries = AntigravityLogScanner.summaryDatabases(for: discovered)
        let summaryPaths = Set(summaries.map(\.path))
        precondition(summaryPaths.contains(canonical(t3ProfileA.deletingLastPathComponent().appendingPathComponent("conversation_summaries.db"))),
                     "Derives sibling conversation_summaries.db for each discovered root")

        // Write a real T3 conversation DB + sibling conversation_summaries.db and verify end-to-end scanning.
        let t3Summary = t3ProfileA.deletingLastPathComponent().appendingPathComponent("conversation_summaries.db")
        try execSQLite(at: t3Summary, statements: [
            "CREATE TABLE conversation_summaries (conversation_id TEXT PRIMARY KEY, workspace_uris TEXT, parent_conversation_id TEXT);",
            "INSERT INTO conversation_summaries VALUES ('t3-conv-1', '[\"file:///Users/demo/Developer/T3Project\"]', '');"
        ])

        let eventTime = epoch.addingTimeInterval(-120)
        var usage = protoVarintField(1, value: 1532)
        usage.append(protoVarintField(2, value: 1000))
        usage.append(protoVarintField(3, value: 250))
        usage.append(protoVarintField(5, value: 5000))
        usage.append(protoStringField(7, "t3-msg-1"))

        var stepMeta = protoBytesField(6, bytes: protoTimestamp(eventTime))
        stepMeta.append(protoBytesField(9, bytes: usage))
        stepMeta.append(protoStringField(12, "t3-exec-1"))

        var chatModel = protoVarintField(3, value: 1532)
        chatModel.append(protoBytesField(4, bytes: usage))
        chatModel.append(protoStringField(21, "Gemini 4 Neon (High)"))
        var genMeta = protoBytesField(1, bytes: chatModel)
        genMeta.append(protoStringField(4, "t3-exec-1"))

        try execSQLite(at: t3ProfileA.appendingPathComponent("t3-conv-1.db"), statements: [
            "CREATE TABLE steps (idx INTEGER PRIMARY KEY, metadata BLOB);",
            "CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB);"
        ], blobBindings: [
            ("INSERT INTO steps (idx, metadata) VALUES (0, ?)", [stepMeta]),
            ("INSERT INTO gen_metadata (idx, data) VALUES (0, ?)", [genMeta])
        ])

        let cacheDir = temp.appendingPathComponent("cache", isDirectory: true)
        let scanner = AntigravityLogScanner(roots: discovered, cacheURL: cacheDir, dayContext: .current)
        let result = scanner.scanResult(now: epoch)
        precondition(result.issues.isEmpty, "T3 Antigravity scan completes cleanly: \(result.issues)")
        let day = dayKey(eventTime)
        let counts = result.ledger.days[day]?["Gemini 4 Neon (High)"]
        precondition(counts?.input == 1000 && counts?.output == 250 && counts?.cacheRead == 5000 && counts?.requests == 1,
                     "T3 Antigravity conversation DB tokens are extracted accurately")
        precondition(result.ledger.projects[day]?["T3Project"] == 6250,
                     "Sibling T3 conversation_summaries.db attributes project usage")

        // Events written mid-scan (date > now) must defer without creating an hourly/fine time-detail hole,
        // then ingest cleanly on the next scan once now catches up.
        let futureTime = epoch.addingTimeInterval(5)
        var futureUsage = protoVarintField(1, value: 1532)
        futureUsage.append(protoVarintField(2, value: 300))
        futureUsage.append(protoVarintField(3, value: 100))
        futureUsage.append(protoStringField(7, "t3-msg-future"))
        var futureStep = protoBytesField(6, bytes: protoTimestamp(futureTime))
        futureStep.append(protoBytesField(9, bytes: futureUsage))
        futureStep.append(protoStringField(12, "t3-exec-future"))
        var futureChat = protoVarintField(3, value: 1532)
        futureChat.append(protoBytesField(4, bytes: futureUsage))
        futureChat.append(protoStringField(21, "Gemini 4 Neon (High)"))
        var futureGen = protoBytesField(1, bytes: futureChat)
        futureGen.append(protoStringField(4, "t3-exec-future"))

        try execSQLite(at: t3ProfileA.appendingPathComponent("t3-conv-future.db"), statements: [
            "CREATE TABLE steps (idx INTEGER PRIMARY KEY, metadata BLOB);",
            "CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB);"
        ], blobBindings: [
            ("INSERT INTO steps (idx, metadata) VALUES (0, ?)", [futureStep]),
            ("INSERT INTO gen_metadata (idx, data) VALUES (0, ?)", [futureGen])
        ])

        let midScan = scanner.scanResult(now: epoch)
        precondition(midScan.issues.isEmpty && midScan.coverageEvidence?.status == "complete",
                     "In-flight future event must not poison hourly/fine coverage: \(midScan.issues)")
        precondition(midScan.ledger.days[day]?["Gemini 4 Neon (High)"]?.requests == 1,
                     "In-flight future event is deferred until now >= event.date")

        let afterScan = scanner.scanResult(now: epoch.addingTimeInterval(10))
        precondition(afterScan.issues.isEmpty && afterScan.coverageEvidence?.status == "complete",
                     "Deferred event ingests cleanly with complete coverage on next scan: \(afterScan.issues)")
        let afterCounts = afterScan.ledger.days[day]?["Gemini 4 Neon (High)"]
        precondition(afterCounts?.requests == 2 && afterCounts?.input == 1300 && afterCounts?.output == 350,
                     "Deferred event is picked up automatically even without DB mtime changing")
    }

    // MARK: - 11. Cursor Keychain opt-in, denial, single-flight, key and fallback lifetime

    private final class SecretStub: @unchecked Sendable {
        private let lock = NSLock()
        private var answers: [String: (status: OSStatus, data: Data?)?] = [:]
        private var recorded: [String] = []
        private var pause: (@Sendable () async -> Void)?
        private var pausedService: String?
        var calls: [String] { lock.withLock { recorded } }
        func set(_ service: String, _ answer: (status: OSStatus, data: Data?)?) { lock.withLock { answers[service] = .some(answer) } }
        /// Holds every lookup, or only lookups of `service`, until the gate opens.
        func setGate(_ gate: (@Sendable () async -> Void)?, only service: String? = nil) {
            lock.withLock { pause = gate; pausedService = service }
        }
        func reset() { lock.withLock { recorded = [] } }
        var reader: CursorSafeStorage.SecretReader {
            { [self] service in
                let gate = lock.withLock { () -> (@Sendable () async -> Void)? in
                    recorded.append(service)
                    return pausedService == nil || pausedService == service ? pause : nil
                }
                await gate?()
                return lock.withLock { answers[service] ?? (errSecItemNotFound, nil) }
            }
        }
    }

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Date
        init(_ value: Date) { self.value = value }
        var now: Date { lock.withLock { value } }
        func advance(_ seconds: TimeInterval) { lock.withLock { value = value.addingTimeInterval(seconds) } }
    }

    /// Keeps the two Keychain Bools in memory. A real suite leaves a plist in ~/Library/Preferences
    /// that cfprefsd writes back after deletion, so the tests never touch the preferences daemon.
    private class MemoryDefaults: UserDefaults, @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String: Bool] = [:]
        init() { super.init(suiteName: nil)! }
        override func bool(forKey defaultName: String) -> Bool { lock.withLock { values[defaultName] ?? false } }
        override func set(_ value: Bool, forKey defaultName: String) { lock.withLock { values[defaultName] = value } }
    }

    /// Once armed, opts out right after the next read of the setting, as if the switch landed between
    /// the post-prompt check and `markDenied()`. A deterministic stand-in for the thread race. Also
    /// records whether a denial was ever written while the setting was off.
    private final class OptOutOnDenial: MemoryDefaults, @unchecked Sendable {
        private let hookLock = NSLock()
        private var hook: (() -> Void)?
        private var armed = false
        private(set) var deniedWhileOff = false
        func onNextEnabledRead(_ run: @escaping () -> Void) { hookLock.withLock { hook = run } }
        func arm() { hookLock.withLock { armed = hook != nil } }
        var fired: Bool { hookLock.withLock { hook == nil } }
        override func bool(forKey defaultName: String) -> Bool {
            let value = super.bool(forKey: defaultName)
            guard defaultName == CursorSafeStorage.enabledKey else { return value }
            let run = hookLock.withLock { () -> (() -> Void)? in
                guard armed else { return nil }
                armed = false
                defer { hook = nil }
                return hook
            }
            run?()
            return value
        }
        override func set(_ value: Bool, forKey defaultName: String) {
            if value, defaultName == CursorSafeStorage.deniedKey, !super.bool(forKey: CursorSafeStorage.enabledKey) {
                hookLock.withLock { deniedWhileOff = true }
            }
            super.set(value, forKey: defaultName)
        }
    }

    private final class Box<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Value?
        var value: Value? { lock.withLock { stored } }
        func set(_ value: Value) { lock.withLock { stored = value } }
    }

    private actor Gate {
        private var open = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func wait() async { if open { return }; await withCheckedContinuation { waiters.append($0) } }
        func release() { open = true; waiters.forEach { $0.resume() }; waiters = [] }
    }

    private static func cursorJWT(subject: String, exp: TimeInterval) -> String {
        let payload = Data(#"{"sub":"\#(subject)","exp":\#(Int(exp))}"#.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "eyJhbGciOiJIUzI1NiJ9.\(payload).sig"
    }

    private static func cursorEnvelope(_ token: String, password: String) -> String {
        let key = CursorSafeStorage.deriveKey(password: password)!
        let iv = [UInt8](repeating: 0x20, count: kCCBlockSizeAES128)
        let plain = Array(token.utf8)
        var cipher = [UInt8](repeating: 0, count: plain.count + kCCBlockSizeAES128)
        var length = 0
        let status = key.withUnsafeBytes { keyBuf in
            CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                    keyBuf.baseAddress, kCCKeySizeAES128, iv, plain, plain.count, &cipher, cipher.count, &length)
        }
        precondition(status == kCCSuccess)
        var bytes = Data("v10".utf8)
        bytes.append(contentsOf: cipher.prefix(length))
        return "cursor-safe-storage:v1:" + bytes.base64EncodedString()
    }

    static func cursorKeychainAccess() async throws {
        let manager = FileManager.default
        let temp = manager.temporaryDirectory.appendingPathComponent("cursor-keychain-\(UUID().uuidString)")
        try manager.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: temp) }
        let prefs = MemoryDefaults()

        let clock = Clock(Date(timeIntervalSince1970: 1_800_000_000))
        let jwt = cursorJWT(subject: "auth0|user_cursor_123", exp: 1_900_000_000)
        let envelope = cursorEnvelope(jwt, password: "right-password")
        let db = temp.appendingPathComponent("state.vscdb")
        func setRow(_ value: String?) throws {
            var statements = ["CREATE TABLE IF NOT EXISTS ItemTable (key TEXT UNIQUE ON CONFLICT REPLACE, value BLOB);",
                              "DELETE FROM ItemTable;"]
            if let value { statements.append("INSERT INTO ItemTable VALUES ('cursorAuth/accessToken', '\(value)');") }
            try execSQLite(at: db, statements: statements)
        }
        try setRow(envelope)
        let row: @Sendable () -> String? = { CursorSession.readValue("cursorAuth/accessToken", from: db) }
        func freshCache() -> CursorSafeStorage.KeyCache { CursorSafeStorage.KeyCache(preferences: prefs, clock: { clock.now }) }
        func loadError(_ cache: CursorSafeStorage.KeyCache) -> CursorClientError? {
            do { _ = try CursorSession.load(from: db, cache: cache); return nil } catch { return error as? CursorClientError }
        }
        let stub = SecretStub()
        // Opting out releases waiters before the lookup returns; let it finish before checking state.
        func settle(_ cache: CursorSafeStorage.KeyCache) async {
            for _ in 0..<1_000 where cache.current() != nil { try? await Task.sleep(nanoseconds: 1_000_000) }
            precondition(cache.current() == nil, "The lookup finished")
        }
        func expect(_ outcome: CursorSafeStorage.AccessOutcome, _ cache: CursorSafeStorage.KeyCache,
                    line: Int = #line) async {
            let actual = await CursorSafeStorage.requestAccess(cache: cache, reader: stub.reader, rawToken: row)
            precondition(actual == outcome, "line \(line): expected \(outcome), got \(actual)")
        }

        // Off by default: nothing may reach the Keychain, not even an explicit request.
        var cache = freshCache()
        precondition(!cache.enabled, "Keychain reading defaults off")
        await expect(.disabled, cache)
        precondition(stub.calls.isEmpty, "A disabled setting never starts a Keychain lookup")

        // Background refresh never starts a lookup; it fails with the opt-in copy.
        cache.setEnabled(true)
        let background = CursorClient(loadSession: { try CursorSession.load(from: db, mode: $0, cache: cache) },
                                      warmKeychain: { await CursorSafeStorage.joinInFlightAccess(cache: cache) },
                                      keyCache: cache, transport: { _, _ in preconditionFailure("no request without a session") })
        do { _ = try await background.readForPublication(); preconditionFailure("encrypted session must fail") }
        catch CursorClientError.encryptedStorage {}
        precondition(stub.calls.isEmpty, "Background refresh never raises a Keychain prompt")
        let copy = CursorClientError.encryptedStorage.errorDescription! + CursorClientError.keychainDenied.errorDescription!
        precondition(!copy.contains("Always Allow") && !copy.contains("Activity") && copy.contains("Settings > Providers"),
                     "Error copy points at the opt-in and never at Always Allow or Activity")

        // Success: newline-trimmed secret, key cached only because it decrypts the stored token.
        stub.set(CursorSafeStorage.safeStorageService, (errSecSuccess, Data("right-password\n".utf8)))
        await expect(.ready, cache)
        precondition(stub.calls == [CursorSafeStorage.safeStorageService])
        precondition((try? CursorSession.load(from: db, cache: cache))?.subject == "auth0|user_cursor_123")

        // Wrong-key invalidation: Cursor regenerates its key, the cached key stops decrypting and is dropped.
        try setRow(cursorEnvelope(jwt, password: "regenerated-password"))
        precondition(loadError(cache) == .encryptedStorage && cache.key() == nil,
                     "A cached key that no longer decrypts is cleared")
        try setRow(envelope)

        // A key that does not decrypt the current token is never cached.
        cache = freshCache(); stub.reset()
        stub.set(CursorSafeStorage.safeStorageService, (errSecSuccess, Data("wrong-password".utf8)))
        stub.set(CursorSafeStorage.accessTokenService, (errSecItemNotFound, nil))
        await expect(.undecryptable, cache)
        precondition(cache.key() == nil, "A non-decrypting key is not cached")

        // Denial is sticky (persisted Bool), skips the second lookup, and only an explicit request clears it.
        for status in [errSecUserCanceled, errSecAuthFailed] {
            cache = freshCache(); stub.reset()
            stub.set(CursorSafeStorage.safeStorageService, (status, nil))
            await expect(.denied, cache)
            precondition(stub.calls == [CursorSafeStorage.safeStorageService], "No cursor-access-token lookup after a denial")
            precondition(freshCache().denied, "Denial persists across launches")
            precondition(loadError(freshCache()) == .keychainDenied, "Reads report the denial instead of prompting")
            let retried = await CursorSafeStorage.joinInFlightAccess(cache: cache)
            precondition(!retried && stub.calls.count == 1, "Background callers never retry after a denial")
        }
        stub.reset()
        stub.set(CursorSafeStorage.safeStorageService, (errSecSuccess, Data("right-password".utf8)))
        await expect(.ready, cache)
        precondition(!cache.denied && stub.calls.count == 1, "Try Again clears the denial and asks once more")

        // Not found gets no backoff; a timeout or interaction failure is not a denial.
        cache = freshCache(); stub.reset()
        stub.set(CursorSafeStorage.safeStorageService, (errSecItemNotFound, nil))
        stub.set(CursorSafeStorage.accessTokenService, (errSecItemNotFound, nil))
        await expect(.notFound, cache)
        await expect(.notFound, cache)
        precondition(stub.calls.count == 4 && !cache.denied, "Not found is retried at once and is not a denial")
        for answer: (status: OSStatus, data: Data?)? in [nil, (errSecInteractionNotAllowed, nil)] {
            stub.reset()
            stub.set(CursorSafeStorage.safeStorageService, answer)
            await expect(.unavailable, cache)
            precondition(!cache.denied && stub.calls == [CursorSafeStorage.safeStorageService],
                         "A timeout or interaction failure neither counts as denial nor chains a second prompt")
        }

        // An unknown envelope version cannot be helped by a prompt.
        stub.reset()
        let unknownVersion = await CursorSafeStorage.requestAccess(cache: cache, reader: stub.reader,
                                                                   rawToken: { "cursor-safe-storage:v2:AAAA" })
        precondition(unknownVersion == .undecryptable)
        precondition(stub.calls.isEmpty, "No prompt for an unknown envelope version")

        // Single-flight: concurrent explicit requests and background joins share one lookup.
        cache = freshCache(); stub.reset()
        let gate = Gate()
        stub.setGate { await gate.wait() }
        stub.set(CursorSafeStorage.safeStorageService, (errSecSuccess, Data("right-password".utf8)))
        let first = Task { await CursorSafeStorage.requestAccess(cache: cache, reader: stub.reader, rawToken: row) }
        while stub.calls.isEmpty { await Task.yield() }
        let second = Task { await CursorSafeStorage.requestAccess(cache: cache, reader: stub.reader, rawToken: row) }
        let joined = Task { await CursorSafeStorage.joinInFlightAccess(cache: cache) }
        try await Task.sleep(nanoseconds: 20_000_000)
        await gate.release()
        let outcomes = [await first.value, await second.value]
        let joinedReady = await joined.value
        precondition(outcomes == [.ready, .ready] && joinedReady, "Every caller receives the shared result")
        precondition(stub.calls.count == 1, "Concurrent callers raise exactly one Keychain lookup")
        stub.setGate(nil)

        // Fallback token: short lifetime, bound to the stored row, dropped on 401, never used without the row.
        cache = freshCache(); stub.reset()
        let fallbackJWT = cursorJWT(subject: "auth0|user_cursor_123", exp: 1_900_000_000)
        stub.set(CursorSafeStorage.safeStorageService, (errSecItemNotFound, nil))
        stub.set(CursorSafeStorage.accessTokenService, (errSecSuccess, Data("\"\(fallbackJWT)\"\n".utf8)))
        await expect(.ready, cache)
        precondition((try? CursorSession.load(from: db, cache: cache))?.accessToken == fallbackJWT, "Fallback serves a read")
        clock.advance(CursorSafeStorage.fallbackLifetime + 1)
        precondition(loadError(cache) == .encryptedStorage, "Fallback expires after its short lifetime")

        await expect(.ready, cache)
        try setRow(nil)
        precondition(loadError(cache) == .notSignedIn, "Fallback is never used when the database row is absent")
        try setRow(cursorEnvelope(cursorJWT(subject: "auth0|user_other", exp: 1_900_000_000), password: "right-password"))
        precondition(loadError(cache) == .encryptedStorage, "A changed sign-in row never matches the old fallback")
        try setRow(envelope)
        precondition((try? CursorSession.load(from: db, cache: cache)) != nil)

        let rejecting = CursorClient(loadSession: { try CursorSession.load(from: db, mode: $0, cache: cache) },
                                     warmKeychain: { false }, keyCache: cache, transport: { _, _ in (Data(), 401) })
        do { _ = try await rejecting.readForPublication(now: clock.now); preconditionFailure("401 must fail") } catch {}
        precondition(loadError(cache) == .encryptedStorage, "A 401 drops the fallback token at once")

        clock.advance(1)
        stub.set(CursorSafeStorage.accessTokenService,
                 (errSecSuccess, Data(cursorJWT(subject: "auth0|user_cursor_123", exp: clock.now.timeIntervalSince1970 - 1).utf8)))
        await expect(.undecryptable, cache)
        precondition(loadError(cache) == .encryptedStorage, "An expired Keychain token is never cached")

        // Turning the setting off forgets the in-memory key.
        stub.set(CursorSafeStorage.safeStorageService, (errSecSuccess, Data("right-password".utf8)))
        await expect(.ready, cache)
        cache.setEnabled(false)
        precondition(cache.key() == nil && loadError(cache) == .encryptedStorage, "Opting out clears the key")
        precondition(!cache.store(key: CursorSafeStorage.deriveKey(password: "right-password")!) && cache.key() == nil,
                     "A key is never stored while the setting is off")

        // Switched off while the prompt is open, then answered: the answer is discarded (no key, no denial).
        for answer: (status: OSStatus, data: Data?) in [(errSecSuccess, Data("right-password".utf8)), (errSecUserCanceled, nil)] {
            cache = freshCache(); stub.reset(); cache.setEnabled(true)
            let prompt = Gate()
            stub.setGate { await prompt.wait() }
            stub.set(CursorSafeStorage.safeStorageService, answer)
            let pending = Task { await CursorSafeStorage.requestAccess(cache: cache, reader: stub.reader, rawToken: row) }
            while stub.calls.isEmpty { await Task.yield() }
            let lookup = cache.current()!.task
            cache.setEnabled(false)
            let released = await pending.value
            precondition(released == .disabled, "Opting out releases the waiting caller before the dialog is answered")
            await prompt.release()
            let outcome = await lookup.value
            await settle(cache)
            precondition(outcome == .disabled && cache.key() == nil && !cache.denied && loadError(cache) == .encryptedStorage,
                         "An answer that arrives after opting out is discarded; got \(outcome)")
            stub.setGate(nil)
        }

        // Same, while the second Keychain item's prompt is open: the re-check after it discards the answer.
        for answer: (status: OSStatus, data: Data?) in [(errSecSuccess, Data(fallbackJWT.utf8)), (errSecUserCanceled, nil)] {
            cache = freshCache(); stub.reset(); cache.setEnabled(true)
            let secondPrompt = Gate()
            stub.setGate({ await secondPrompt.wait() }, only: CursorSafeStorage.accessTokenService)
            stub.set(CursorSafeStorage.safeStorageService, (errSecItemNotFound, nil))
            stub.set(CursorSafeStorage.accessTokenService, answer)
            let pending = Task { await CursorSafeStorage.requestAccess(cache: cache, reader: stub.reader, rawToken: row) }
            while stub.calls.count < 2 { await Task.yield() }
            let lookup = cache.current()!.task
            cache.setEnabled(false)
            let released = await pending.value
            await secondPrompt.release()
            let outcome = await lookup.value
            await settle(cache)
            precondition(released == .disabled, "Opting out releases the waiting caller")
            precondition(outcome == .disabled && !cache.denied && cache.fallbackToken(boundTo: envelope) == nil
                         && loadError(cache) == .encryptedStorage
                         && stub.calls == [CursorSafeStorage.safeStorageService, CursorSafeStorage.accessTokenService],
                         "A second-item answer that arrives after opting out is discarded; got \(outcome)")
            stub.setGate(nil)
        }

        // Opt-out landing between that re-check and the denial write: no denial is written, not even
        // briefly (which would show "choose Try Again" with the button hidden).
        for secondItem in [false, true] {
            let racing = OptOutOnDenial()
            let raceCache = CursorSafeStorage.KeyCache(preferences: racing, clock: { clock.now })
            raceCache.setEnabled(true)
            racing.onNextEnabledRead { raceCache.setEnabled(false) }
            stub.reset()
            let deniedService = secondItem ? CursorSafeStorage.accessTokenService : CursorSafeStorage.safeStorageService
            let lookup = Box<Task<CursorSafeStorage.AccessOutcome, Never>>()
            stub.setGate({ racing.arm(); raceCache.current().map { lookup.set($0.task) } }, only: deniedService)
            stub.set(CursorSafeStorage.safeStorageService, secondItem ? (errSecItemNotFound, nil) : (errSecUserCanceled, nil))
            stub.set(CursorSafeStorage.accessTokenService, (errSecUserCanceled, nil))
            let released = await CursorSafeStorage.requestAccess(cache: raceCache, reader: stub.reader, rawToken: row)
            let outcome = await lookup.value!.value
            await settle(raceCache)
            precondition(released == .disabled, "The caller sees the opt-out")
            precondition(racing.fired, "The opt-out hook fired")
            precondition(outcome == .disabled && !raceCache.enabled && !raceCache.denied && !racing.deniedWhileOff,
                         "A denial is never written after opting out (second item: \(secondItem)); got \(outcome)")
            precondition(loadError(raceCache) == .encryptedStorage, "Reads do not report a denial after opting out")
            stub.setGate(nil)
        }

        // Callers already waiting on an open dialog, background joins included, are released as soon as
        // the setting is turned off instead of holding until the prompt timeout.
        cache = freshCache(); stub.reset(); cache.setEnabled(true)
        let openDialog = Gate()
        stub.setGate { await openDialog.wait() }
        stub.set(CursorSafeStorage.safeStorageService, (errSecSuccess, Data("right-password".utf8)))
        let foreground = Task { await CursorSafeStorage.requestAccess(cache: cache, reader: stub.reader, timeout: 10, rawToken: row) }
        while stub.calls.isEmpty { await Task.yield() }
        let waitingJoin = Task { await CursorSafeStorage.joinInFlightAccess(cache: cache, timeout: 10) }
        try await Task.sleep(nanoseconds: 50_000_000)
        let optedOutAt = Date()
        cache.setEnabled(false)
        let joinResult = await waitingJoin.value
        let foregroundResult = await foreground.value
        precondition(!joinResult && foregroundResult == .disabled && Date().timeIntervalSince(optedOutAt) < 5,
                     "Opting out releases every waiting caller at once; got \(foregroundResult)")
        await openDialog.release()
        await settle(cache)
        precondition(cache.key() == nil && !cache.denied, "The released lookup's answer is still discarded")
        stub.setGate(nil)

        // A request made while the setting is off registers no lookup, so nothing is left behind that
        // could open a prompt once the setting is turned back on.
        cache = freshCache(); cache.setEnabled(false)
        let strayWork = Box<Bool>()
        _ = cache.startOrJoin { strayWork.set(true); return .ready }
        let strayLookup = cache.current() != nil
        cache.setEnabled(true)
        try await Task.sleep(nanoseconds: 50_000_000)
        precondition(!strayLookup && strayWork.value == nil, "A disabled request never creates a lookup")

        try await optOutBeatsTimeout()

        // A timeout that fires after the lookup has finished and unregistered never masks its answer
        // with `.unavailable`; the lookup's own result resumes the caller.
        cache = freshCache(); cache.setEnabled(true)
        for round in 0..<300 {
            let finished = cache.startOrJoin { .ready }!
            _ = await finished.value
            precondition(cache.current() == nil)
            let outcome = await CursorSafeStorage.wait(for: finished, cache: cache, timeout: 0)
            precondition(outcome == .ready, "round \(round): a finished lookup's answer wins over the timeout; got \(outcome)")
        }
        cache.setEnabled(false)

        // A timed-out prompt is not a denial and stays registered until the Keychain call returns,
        // so Try Again joins the open dialog instead of stacking a second one.
        cache = freshCache(); stub.reset(); cache.setEnabled(true)
        let dialog = Gate()
        stub.setGate { await dialog.wait() }
        stub.set(CursorSafeStorage.safeStorageService, (errSecSuccess, Data("right-password".utf8)))
        let lateAnswer = Box<CursorSafeStorage.AccessOutcome>()
        let timedOut = await CursorSafeStorage.requestAccess(cache: cache, reader: stub.reader, timeout: 0.05, rawToken: row,
                                                             onLateAnswer: { lateAnswer.set($0) })
        precondition(timedOut == .promptOpen && !cache.denied, "A timeout with the dialog open is reported as such, never a denial")
        precondition(cache.current() != nil, "The lookup stays registered while the Keychain call is still open")
        let backgroundWait = await CursorSafeStorage.joinInFlightAccess(cache: cache, timeout: 0.05)
        precondition(!backgroundWait, "Background joins are bounded by the same timeout")

        // Background joins stop at once after opting out, and once the lookup is older than the prompt timeout.
        func joinsImmediately(_ reason: String) async {
            let started = Date()
            let joined = await CursorSafeStorage.joinInFlightAccess(cache: cache, timeout: 30)
            precondition(!joined && Date().timeIntervalSince(started) < 5, reason)
        }
        cache.setEnabled(false)
        await joinsImmediately("A background join ignores an open prompt after opting out")
        cache.setEnabled(true)
        clock.advance(CursorSafeStorage.promptTimeout + 1)
        await joinsImmediately("A background join skips a lookup older than the prompt timeout")
        precondition(stub.calls.count == 1, "Background joins never start a lookup")
        let tryAgain = Task { await CursorSafeStorage.requestAccess(cache: cache, reader: stub.reader, timeout: 30, rawToken: row) }
        try await Task.sleep(nanoseconds: 20_000_000)
        precondition(stub.calls.count == 1, "Try Again joins the open prompt; got \(stub.calls.count) lookups")
        await dialog.release()
        let joinedOutcome = await tryAgain.value
        precondition(joinedOutcome == .ready && stub.calls.count == 1 && cache.key() != nil,
                     "Try Again receives the open prompt's answer")
        for _ in 0..<500 where lateAnswer.value == nil { try await Task.sleep(nanoseconds: 10_000_000) }
        precondition(lateAnswer.value == .ready, "A late answer reaches the caller that timed out; got \(String(describing: lateAnswer.value))")
        precondition(cache.current() == nil, "The lookup unregisters once the Keychain call returns")
        stub.setGate(nil)
        cache.setEnabled(false)
    }

    /// Opting out detaches every waiter before it delivers `.disabled`. A timeout that fires in between
    /// must not reach a detached waiter and report a prompt as still open. Blocking waiters hold the
    /// delivery past the real timeout; dictionary order decides who is delivered first, so repeat.
    static func optOutBeatsTimeout() async throws {
        let outcomes = await withTaskGroup(of: CursorSafeStorage.AccessOutcome.self) { group in
            for _ in 0..<6 {
                group.addTask {
                    let cache = CursorSafeStorage.KeyCache(preferences: MemoryDefaults())
                    cache.setEnabled(true)
                    let dialog = Gate()
                    let deliverAt = Date().addingTimeInterval(1.5)
                    for _ in 0..<15 {
                        _ = cache.addWaiter { _ in Thread.sleep(until: deliverAt) }
                    }
                    let request = Task {
                        await CursorSafeStorage.requestAccess(cache: cache, reader: { _ in await dialog.wait(); return nil },
                                                              timeout: 1, rawToken: { "cursor-safe-storage:v1:AAAA" })
                    }
                    while cache.waiterCount < 16 { try? await Task.sleep(nanoseconds: 1_000_000) }
                    DispatchQueue.global().async { cache.setEnabled(false) }
                    let outcome = await request.value
                    await dialog.release()
                    return outcome
                }
            }
            var all: [CursorSafeStorage.AccessOutcome] = []
            for await outcome in group { all.append(outcome) }
            return all
        }
        precondition(outcomes.allSatisfy { $0 == .disabled }, "Opt-out wins over a late timeout; got \(outcomes)")
    }

    // MARK: - 12. Private cache writes and profile expiry clamp

    static func privateFilesAndProfileClamp() async throws {
        let manager = FileManager.default
        let temp = manager.temporaryDirectory.appendingPathComponent("private-file-\(UUID().uuidString)")
        let directory = temp.appendingPathComponent("AI Meter", isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        defer { try? manager.removeItem(at: temp) }
        func mode(_ url: URL) -> Int {
            ((try? manager.attributesOfItem(atPath: url.path)[.posixPermissions]) as? NSNumber)?.intValue ?? -1
        }
        let file = directory.appendingPathComponent("cache.plist")
        precondition(PrivateFile.write(Data("one".utf8), to: file))
        precondition(mode(file) & 0o777 == 0o600, "New private files are created 0600")
        precondition(mode(directory) & 0o777 == 0o700, "An existing owned cache folder is tightened to 0700")

        let outside = temp.appendingPathComponent("outside.txt")
        try Data("keep".utf8).write(to: outside)
        try manager.removeItem(at: file)
        try manager.createSymbolicLink(at: file, withDestinationURL: outside)
        precondition(PrivateFile.write(Data("two".utf8), to: file))
        let untouched = try Data(contentsOf: outside)
        precondition(untouched == Data("keep".utf8), "A symlink destination is replaced, never followed")
        let values = try file.resourceValues(forKeys: [.isSymbolicLinkKey])
        precondition(values.isSymbolicLink != true && mode(file) & 0o777 == 0o600)
        let leftovers = try manager.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".tmp") }
        precondition(leftovers.isEmpty, "No temporary files remain")

        // A stored expiry is clamped to verifiedAt + TTL on load.
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let creds = ClaudeCredentials(data: Data(#"{"claudeAiOauth":{"accessToken":"tok-clamp"}}"#.utf8))!
        let identity = ClaudeIdentity(email: "clamp@example.test", accountUuid: "acct-c", organizationUuid: "org-c")
        let writer = ClaudeVerifiedProfiles(directory: directory, profileTTL: 10 * 365 * 86_400)
        await writer.store(.init(fingerprint: creds.fingerprint, profile: ClaudeOAuthProfile(identity: identity, plan: nil),
                                 verifiedAt: now, expiresAt: now.addingTimeInterval(10 * 365 * 86_400)), for: "/clamp", at: now)
        let reader = ClaudeVerifiedProfiles(directory: directory, profileTTL: 6 * 3_600)
        let fresh = await reader.entry(for: "/clamp", at: now.addingTimeInterval(3_600))
        precondition(fresh != nil)
        let reloaded = ClaudeVerifiedProfiles(directory: directory, profileTTL: 6 * 3_600)
        let stale = await reloaded.entry(for: "/clamp", at: now.addingTimeInterval(7 * 3_600))
        precondition(stale == nil, "A long stored expiry never outlives this build's TTL")
    }

    // MARK: - 13. Scanner hardening: model labels, oversized rows, symlinked primary roots

    static func antigravityScannerHardening() throws {
        let manager = FileManager.default
        let temp = manager.temporaryDirectory.appendingPathComponent("ag-harden-\(UUID().uuidString)")
        let root = temp.appendingPathComponent("antigravity/conversations", isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: temp) }

        precondition(AntigravityProtobuf.modelName(String(repeating: "m", count: 128)) != nil)
        precondition(AntigravityProtobuf.modelName(String(repeating: "m", count: 129)) == nil, "Model labels cap at 128 bytes")
        precondition(AntigravityProtobuf.modelName("gemini\u{0}pro") == nil && AntigravityProtobuf.modelName("a\nb") == nil,
                     "Model labels reject control characters")

        func usage(_ messageID: String, input: UInt64) -> Data {
            var u = protoVarintField(1, value: 7)
            u.append(protoVarintField(2, value: input))
            u.append(protoStringField(7, messageID))
            return u
        }
        func gen(_ messageID: String, input: UInt64, label: String) -> Data {
            var chat = protoVarintField(3, value: 7)
            chat.append(protoBytesField(4, bytes: usage(messageID, input: input)))
            chat.append(protoStringField(19, label))
            return protoBytesField(1, bytes: chat)
        }
        var step = protoBytesField(6, bytes: protoTimestamp(epoch.addingTimeInterval(-600)))
        step.append(protoBytesField(9, bytes: usage("msg-long", input: 10)))
        var huge = protoBytesField(6, bytes: protoTimestamp(epoch.addingTimeInterval(-500)))
        huge.append(protoBytesField(9, bytes: usage("msg-huge", input: 1_000)))
        huge.append(protoBytesField(15, bytes: Data(count: AntigravityLogScanner.maximumRowBytes)))
        try execSQLite(at: root.appendingPathComponent("conv.db"), statements: [
            "CREATE TABLE steps (idx INTEGER PRIMARY KEY, metadata BLOB);",
            "CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB);"
        ], blobBindings: [
            ("INSERT INTO steps (idx, metadata) VALUES (1, ?);", [step]),
            ("INSERT INTO gen_metadata (idx, data) VALUES (1, ?);", [gen("msg-long", input: 10, label: String(repeating: "x", count: 300_000))]),
            ("INSERT INTO steps (idx, metadata) VALUES (2, ?);", [huge])
        ])
        let scanner = AntigravityLogScanner(roots: [root], cacheURL: temp.appendingPathComponent("cache"), summaryDatabases: [],
                                            dayContext: ActivityDayContext(timeZone: TimeZone(identifier: "UTC")!))
        let ledger = scanner.scanResult(now: epoch).ledger
        precondition(ledger.counts(since: "1970-01-01").input == 10, "Rows over 8 MiB are skipped")
        let models = Set(ledger.dayBuckets.values.flatMap { $0.models.keys })
        precondition(models == ["antigravity-model-7"], "An oversized model label falls back to the enum label; got \(models)")

        // A symlinked conversation_summaries.db reaches the opener unresolved and is refused, never followed.
        let realSummary = temp.appendingPathComponent("real-summaries.db")
        try execSQLite(at: realSummary, statements: [
            "CREATE TABLE conversation_summaries (conversation_id TEXT PRIMARY KEY, workspace_uris TEXT, parent_conversation_id TEXT);",
            "INSERT INTO conversation_summaries VALUES ('conv', '[\"file:///Users/demo/Developer/LinkedProject\"]', '');"
        ])
        let linkedSummary = root.deletingLastPathComponent().appendingPathComponent("conversation_summaries.db")
        try manager.createSymbolicLink(at: linkedSummary, withDestinationURL: realSummary)
        func projects(_ summaries: [URL]?) -> Set<String> {
            let scan = AntigravityLogScanner(roots: [root], cacheURL: temp.appendingPathComponent("cache-\(UUID().uuidString)"),
                                             summaryDatabases: summaries,
                                             dayContext: ActivityDayContext(timeZone: TimeZone(identifier: "UTC")!))
            return Set(scan.scanResult(now: epoch).ledger.projects.values.flatMap(\.keys))
        }
        precondition(projects([realSummary]).contains("LinkedProject"), "Control: the summary file itself attributes the project")
        let derived = AntigravityLogScanner.summaryDatabases(for: [root])
        precondition(derived.map(\.lastPathComponent) == ["conversation_summaries.db"], "The summary leaf is not resolved; got \(derived)")
        precondition(!projects(nil).contains("LinkedProject") && !projects([linkedSummary]).contains("LinkedProject"),
                     "A symlinked conversation_summaries.db is never followed")
        // A `..` component makes `standardizedFileURL` resolve the leaf too; only the folder may be resolved.
        let dotted = URL(fileURLWithPath: root.path + "/../conversation_summaries.db")
        precondition(!projects([dotted]).contains("LinkedProject"), "A symlinked leaf reached through .. is never followed")
        let dottedReal = URL(fileURLWithPath: root.path + "/../../real-summaries.db")
        precondition(projects([dottedReal]).contains("LinkedProject"), "Control: a regular file reached through .. still opens")

        // The opener canonicalizes only the parent (temp paths sit under /var -> /private/var)
        // and opens the leaf with NOFOLLOW, so a symlinked leaf is never opened.
        let plain = temp.appendingPathComponent("plain.db")
        try execSQLite(at: plain, statements: ["CREATE TABLE t (x INTEGER);"])
        let opened = AntigravityLogScanner.openSQLiteReadOnly(plain)
        precondition(opened != nil, "A regular database under a symlinked parent opens")
        sqlite3_close(opened)
        let leaf = temp.appendingPathComponent("leaf.db")
        try manager.createSymbolicLink(at: leaf, withDestinationURL: plain)
        precondition(AntigravityLogScanner.openSQLiteReadOnly(leaf) == nil, "A symlinked leaf is refused")

        // A symlinked primary root is not followed.
        let home = temp.appendingPathComponent("home", isDirectory: true)
        let outside = temp.appendingPathComponent("outside", isDirectory: true)
        try manager.createDirectory(at: outside.appendingPathComponent("conversations"), withIntermediateDirectories: true)
        try manager.createDirectory(at: home.appendingPathComponent(".gemini"), withIntermediateDirectories: true)
        try manager.createSymbolicLink(at: home.appendingPathComponent(".gemini/antigravity"), withDestinationURL: outside)
        let roots = AntigravityLogScanner.defaultRoots(home: home).map(\.path)
        precondition(!roots.contains { $0.hasSuffix("/outside/conversations") }, "Symlinked ~/.gemini/antigravity is skipped; got \(roots)")
    }
}
