import XCTest
@testable import AIMeterPhone

final class PairingTests: XCTestCase {
    private let token = String(repeating: "a1B2", count: 16)

    func testCanonicalPairingCodeRoundTripsWithoutURLSideEffects() throws {
        let code = try PhonePairingCode(host: " Synthetic.Example.ts.net ", token: token)
        XCTAssertEqual(code.host, "synthetic.example.ts.net")
        XCTAssertEqual(try PhonePairingCode.parse(code.encoded), code)
        XCTAssertEqual(try PhonePairingCode.parse(code.encoded).token, token)
    }

    func testScannedCodesRejectAmbiguousAndUntrustedDestinations() throws {
        let code = try PhonePairingCode(host: "synthetic.example.ts.net", token: token).encoded
        let invalid = [
            code + "&host=other.example.ts.net", code + "&token=" + token, code + "#fragment",
            code.replacingOccurrences(of: "ai-meter:", with: "https:"),
            code.replacingOccurrences(of: "/v1?", with: "/v2?"),
            code.replacingOccurrences(of: "synthetic.example.ts.net", with: "synthetic.example.ts.net.evil"),
            code.replacingOccurrences(of: "synthetic.example.ts.net", with: "100.101.102.103"),
            code.replacingOccurrences(of: "synthetic.example.ts.net", with: "synthetic%2Eexample.ts.net"),
            code.replacingOccurrences(of: "synthetic.example.ts.net", with: "user@synthetic.example.ts.net"),
            code.replacingOccurrences(of: token, with: "short"),
            code.replacingOccurrences(of: token, with: String(repeating: "x", count: 64)),
            code + "\n", String(repeating: "a", count: 513)
        ]
        for raw in invalid {
            // No assertion message includes the scanned payload or token.
            XCTAssertThrowsError(try PhonePairingCode.parse(raw)) { error in
                XCTAssertTrue(error is PhonePairingFailure)
                XCTAssertFalse(error.localizedDescription.contains(self.token))
            }
        }
    }

    func testFirstCandidateWinsAndStaleCameraCallbacksCannotReplacePreview() throws {
        var review = PairingReviewState()
        let first = try PhonePairingCode(host: "first.example.ts.net", token: token)
        let second = try PhonePairingCode(host: "second.example.ts.net", token: token)
        let generation = review.generation
        XCTAssertTrue(review.receive(first.encoded, generation: generation))
        XCTAssertFalse(review.receive(second.encoded, generation: generation))
        XCTAssertEqual(review.code, first)
        review = PairingReviewState()
        XCTAssertFalse(review.receive(first.encoded, generation: generation))
        XCTAssertNil(review.code)
        XCTAssertTrue(review.receive("invalid", generation: review.generation))
        XCTAssertFalse(review.receive(second.encoded, generation: review.generation))
        XCTAssertNil(review.code)
        XCTAssertNotNil(review.error)
        review.clear()
        XCTAssertFalse(review.receive(first.encoded, generation: review.generation))
    }

    @MainActor func testReviewDoesNotFetchAndExplicitConnectUsesExistingStore() async throws {
        let suite = "AIMeterPhoneTests.Pairing.\(UUID().uuidString)"
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let now = Date(timeIntervalSince1970: 1_790_640_000)
        let snapshot = MeterSnapshot(schema: "ai-meter.snapshot/1", generatedAt: "2026-09-28T10:40:00Z",
                                     device: .init(id: "synthetic", name: "Synthetic Mac", platform: "macOS"),
                                     providers: [], codexAccounts: nil, claudeAccounts: nil, activity: nil)
        var fetched = 0
        var savedToken: String?
        let store = PeerStore(preferences: preferences,
                              fetchSnapshot: { host, token in
                                  fetched += 1
                                  XCTAssertEqual(host, "synthetic.example.ts.net")
                                  XCTAssertEqual(token, self.token)
                                  return snapshot
                              }, readToken: { savedToken }, saveToken: { savedToken = $0 },
                              deleteToken: {}, clock: { now },
                              readCache: { _ in throw CocoaError(.fileReadNoSuchFile) }, writeCache: { _, _ in })
        let source = try PhonePairingCode(host: "synthetic.example.ts.net", token: token)
        let preview = try PhonePairingCode.parse(source.encoded)
        XCTAssertEqual(fetched, 0)
        XCTAssertTrue(store.hosts.isEmpty)
        XCTAssertNil(savedToken)
        try await store.add(host: preview.host, token: preview.token)
        XCTAssertEqual(fetched, 1)
        XCTAssertEqual(store.hosts, [preview.host])
        XCTAssertEqual(savedToken, token)
    }
}
