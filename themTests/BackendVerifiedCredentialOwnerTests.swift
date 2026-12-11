import Security
import XCTest
@testable import them

final class BackendVerifiedCredentialOwnerTests: XCTestCase {
    private typealias Response = BackendAuthHTTPResponse<BackendAuthEnvelope>
    private let endpoint = BackendAuthClient.resolvedBackendBaseURL().appendingPathComponent("auth/login")

    private func response(user: String = "fixture-a", revision: String = "one",
                          requestURL: URL? = nil, finalURL: URL? = nil, status: Int = 200,
                          includeRefresh: Bool = true) throws -> Response {
        let target = requestURL ?? endpoint
        let wireUser: [String: Any] = ["user_id": user, "email": "fixture@example.invalid", "email_verified": true]
        var wire: [String: Any] = ["ok": true, "user": wireUser, "access_token": "fixture-access-" + revision,
                                   "access_expires_in": 300, "refresh_expires_in": 3600]
        if includeRefresh { wire["refresh_token"] = "fixture-refresh-" + revision }
        let http = try XCTUnwrap(HTTPURLResponse(url: finalURL ?? target, statusCode: status, httpVersion: nil,
                                                 headerFields: ["Content-Type": "application/json"]))
        return try Response.decode(BackendAuthEnvelope.self, request: URLRequest(url: target), response: http,
                                   data: JSONSerialization.data(withJSONObject: wire), errorMessage: { _ in "fixture" })
    }

    private func lease(user: String = "fixture-a", epoch: Int = 3, revision: String = "one") -> BackendAuthSessionLease {
        BackendAuthSessionLease(sessionGeneration: epoch, userID: user,
                                accessToken: "fixture-access-" + revision, refreshToken: "fixture-refresh-" + revision)
    }

    func testBindingUsesValidatedHTTPOriginAndRejectsChangedOriginsAndFailedResponses() throws {
        let start = try XCTUnwrap(URL(string: "https://fixture.invalid/auth/login"))
        let same = try XCTUnwrap(URL(string: "https://FIXTURE.invalid:443/auth/login?operation=one"))
        XCTAssertEqual(try response(requestURL: start, finalURL: same).origin.absoluteString, "https://fixture.invalid")
        for different in ["http://fixture.invalid", "https://other.invalid", "https://fixture.invalid:8443"] {
            XCTAssertThrowsError(try response(requestURL: start, finalURL: XCTUnwrap(URL(string: different))))
        }
        XCTAssertThrowsError(try response(status: 401))
    }

    func testCurrentOwnerRequiresCurrentAccountPairEpochIntentOriginAndUnexpiredAccess() throws {
        let proof = try XCTUnwrap(BackendCredentialOriginProof(response: response(), sessionEpoch: 3, intent: 4))
        func current(_ lease: BackendAuthSessionLease?, user: String? = "fixture-a", intent: Int = 4,
                     endpoint override: URL? = nil, expiry: TimeInterval = 30) -> BackendVerifiedCredentialOwner? {
            proof.currentOwner(lease: lease, storedUserID: user, intent: intent, backend: override ?? endpoint,
                               accessExpiresAt: expiry, now: 20)
        }
        XCTAssertEqual(current(lease())?.userID, "fixture-a")
        XCTAssertNil(current(nil))
        XCTAssertNil(current(lease(), user: nil))
        XCTAssertNil(current(lease(user: "fixture-b")))
        XCTAssertNil(current(lease(), user: "fixture-b"))
        XCTAssertNil(current(lease(epoch: 5)))
        XCTAssertNil(current(lease(), intent: 5))
        XCTAssertNil(current(lease(), expiry: 20))
        XCTAssertNil(current(lease(), endpoint: try XCTUnwrap(URL(string: "https://fixture.invalid"))))
        for different in [BackendAuthSessionLease(sessionGeneration: 3, userID: "fixture-a",
                                                   accessToken: "changed", refreshToken: lease().refreshToken),
                          BackendAuthSessionLease(sessionGeneration: 3, userID: "fixture-a",
                                                   accessToken: lease().accessToken, refreshToken: "changed")] {
            XCTAssertNil(current(different))
        }
    }

    func testRefreshRequiresCurrentLeaseAndIssuerAndNeverCreatesLegacyWriterProof() throws {
        let prior = try XCTUnwrap(BackendCredentialOriginProof(response: response(), sessionEpoch: 3, intent: 4))
        let other = try XCTUnwrap(URL(string: "https://other.invalid/auth/refresh"))
        func admitted(_ proof: BackendCredentialOriginProof?, at url: URL, current: BackendAuthSessionLease?,
                      intent: Int = 4, currentIntent: Int = 4) -> Bool {
            BackendCredentialOriginProof.allowsRefresh(previous: proof, lease: lease(), currentLease: current,
                                                       intent: intent, currentIntent: currentIntent, endpoint: url, currentBackend: endpoint)
        }
        XCTAssertTrue(admitted(prior, at: endpoint, current: lease()))
        XCTAssertFalse(admitted(prior, at: other, current: lease()))
        XCTAssertFalse(admitted(prior, at: endpoint, current: nil))
        XCTAssertFalse(admitted(prior, at: endpoint, current: lease(epoch: 4)))
        XCTAssertFalse(admitted(prior, at: endpoint, current: lease(user: "fixture-b")))
        XCTAssertFalse(admitted(prior, at: endpoint, current: lease(), currentIntent: 5))

        let unbound: BackendCredentialOriginProof? = nil
        XCTAssertTrue(admitted(unbound, at: endpoint, current: lease()))
        let response = try response(revision: "two")
        XCTAssertNil(unbound?.rotated(to: response, epoch: 4))
        let renewed = try XCTUnwrap(prior.rotated(to: response, epoch: 4))
        XCTAssertTrue(renewed.matches(lease(epoch: 4, revision: "two"), intent: 4, backend: endpoint))
        XCTAssertFalse(renewed.matches(lease(), intent: 4, backend: endpoint))
    }

    func testCancelledInteractiveIntentAllowsSameOriginRotationWithoutRevivingWriterAuthority() throws {
        let proof = try XCTUnwrap(BackendCredentialOriginProof(response: response(), sessionEpoch: 3, intent: 4))
        let endpoint = self.endpoint
        XCTAssertTrue(BackendCredentialOriginProof.allowsRefresh(previous: proof, lease: lease(), currentLease: lease(),
                                                                 intent: 5, currentIntent: 5, endpoint: endpoint, currentBackend: endpoint))
        let renewed = try XCTUnwrap(proof.rotated(to: response(revision: "two"), epoch: 4))
        XCTAssertFalse(renewed.matches(lease(epoch: 4, revision: "two"), intent: 5, backend: endpoint))
        XCTAssertNil(proof.rotated(to: try response(user: "fixture-b"), epoch: 4))
        let other = try XCTUnwrap(URL(string: "https://other.invalid/auth/refresh"))
        XCTAssertNil(proof.rotated(to: try response(requestURL: other), epoch: 4))
    }

    func testFreshKeychainReaderRestoresOnlyCommittedWriterAcrossRotationAndSignOut() throws {
        let namespace = "io.them.tests.custody." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: namespace))
        let store = BackendKeychainTokenStore(service: namespace)
        defer {
            _ = BackendAuthClient.invalidateAuthSessionStorage(defaults: defaults, advanceGeneration: true, deleteKeychain: store.delete)
            defaults.removePersistentDomain(forName: namespace)
        }
        func readAfterRelaunch() throws -> BackendStoredCredentialOrigin {
            let fresh = try XCTUnwrap(UserDefaults(suiteName: namespace))
            return BackendStoredCredentialOrigin(required: fresh.bool(forKey: BackendStoredCredentialOrigin.requiredKey),
                                                 read: BackendKeychainTokenStore(service: namespace).readResult)
        }
        func commit(_ envelope: Response, update: BackendCredentialOriginUpdate, revision: String) -> Bool {
            let credentials = lease(revision: revision)
            return BackendAuthClient.persistAuthTokenPair(accessToken: credentials.accessToken, refreshToken: credentials.refreshToken,
                defaults: defaults, writeKeychain: store.write, deleteKeychain: store.delete) {
                XCTAssertFalse(BackendAuthClient.authSessionStorageIsReadable(defaults: defaults))
                return update.commit(envelope, defaults: defaults, write: store.write)
            }
        }

        let interactive = try response()
        XCTAssertTrue(commit(interactive, update: .interactive, revision: "one"))
        let original = try readAfterRelaunch()
        guard case .verified(let restored) = original else { return XCTFail("Fresh reader failed to recover the committed issuer") }
        let current = lease(epoch: BackendAuthClient.authSessionEpoch(defaults: defaults))
        let intent = BackendAuthClient.authSessionIntentGeneration(defaults: defaults)
        XCTAssertEqual(restored.currentOwner(lease: current, storedUserID: "fixture-a", intent: intent, backend: endpoint,
                                             accessExpiresAt: 30, now: 10)?.userID, "fixture-a")
        let foreign = try XCTUnwrap(URL(string: "https://fixture-other.invalid"))
        XCTAssertFalse(restored.matches(current, intent: intent, backend: foreign))
        XCTAssertFalse(restored.matches(lease(user: "fixture-b", epoch: current.sessionGeneration), intent: intent, backend: endpoint))

        XCTAssertTrue(commit(try response(revision: "two"), update: .refresh(original), revision: "two"))
        guard case .verified(let rotated) = try readAfterRelaunch() else { return XCTFail("Fresh reader lost the rotated issuer") }
        let renewed = lease(epoch: BackendAuthClient.authSessionEpoch(defaults: defaults), revision: "two")
        XCTAssertFalse(rotated.matches(current, intent: intent, backend: endpoint))
        XCTAssertTrue(rotated.matches(renewed, intent: intent, backend: endpoint))
        XCTAssertNil(original.logoutOrigin(for: renewed, legacyBackend: foreign))
        XCTAssertEqual(try readAfterRelaunch().logoutOrigin(for: renewed, legacyBackend: foreign), interactive.origin)
        XCTAssertTrue(BackendAuthClient.invalidateAuthSessionStorage(defaults: defaults, advanceGeneration: true, deleteKeychain: store.delete))
        guard case .notFound = store.readResult(account: BackendStoredCredentialOrigin.account) else { return XCTFail("Sign-out left a record") }
        guard case .legacy = try readAfterRelaunch() else { return XCTFail("Sign-out left writer authority") }
    }

    func testUnreadableRequiredRecordAndPartialWriterRecordCommitFailClosed() throws {
        let current = lease()
        for result: BackendKeychainStringReadResult in [.notFound, .unavailable(errSecInteractionNotAllowed), .value("broken"), .invalidData] {
            let state = BackendStoredCredentialOrigin(required: true, read: { _ in result })
            XCTAssertFalse(state.allowsRefresh(lease: current, currentLease: current, intent: 4, currentIntent: 4,
                                               endpoint: endpoint, currentBackend: endpoint))
            XCTAssertNil(state.logoutOrigin(for: current, legacyBackend: endpoint))
        }
        let suite = "io.them.tests.custody.failure." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var items: [String: String] = [:]
        let input = try response()
        let saved = BackendAuthClient.persistAuthTokenPair(accessToken: current.accessToken, refreshToken: current.refreshToken,
            defaults: defaults, writeKeychain: { items[$1] = $0; return true }, deleteKeychain: { items[$0] = nil; return true }) {
                BackendCredentialOriginUpdate.interactive.commit(input, defaults: defaults, write: { _, _ in false })
        }
        XCTAssertFalse(saved)
        XCTAssertTrue(items.isEmpty)
        XCTAssertFalse(BackendAuthClient.authSessionStorageIsReadable(defaults: defaults))
        XCTAssertFalse(defaults.bool(forKey: BackendStoredCredentialOrigin.requiredKey))
    }

    #if targetEnvironment(simulator)
    func testInteractiveCommitFencesStaleAndPartialResponsesWithTestCredentialReadsDisabled() async throws {
        try XCTSkipIf(BackendAuthClient.authSessionTokenReadsAreAllowed(), "Requires an isolated signed-out simulator")
        defer { BackendAuthClient.clearLocalSessionForAccountDeletion() }
        let intent = BackendAuthClient.reserveAuthenticationIntent()
        let good = try response()
        let result = await BackendAuthClient.commitEmailAuthenticationEnvelope(
            good, intent: intent, email: "fixture@example.invalid", password: "", rememberEmail: false, savePassword: false)
        guard case .committed(let saved) = result else { return XCTFail("The valid fixture failed to commit") }
        XCTAssertEqual(saved.sessionState.user?.userId, "fixture-a")
        XCTAssertTrue(BackendAuthClient.authSessionTokenReadsAreAllowed())
        // Hosted XCTest deliberately withholds both secure credential reads. A successful write alone cannot grant custody.
        XCTAssertNil(BackendAuthClient.captureAuthSessionLease())
        XCTAssertNil(BackendAuthClient.verifiedCredentialOwner())
        let stale = await BackendAuthClient.persistInteractiveAuthEnvelopeIfCurrent(good, expectedGeneration: intent.sessionGeneration)
        XCTAssertEqual(stale, .superseded)
        let incomplete = try response(includeRefresh: false)
        let failure = await BackendAuthClient.persistInteractiveAuthEnvelopeIfCurrent(
            incomplete, expectedGeneration: BackendAuthClient.reserveAuthSessionIntent())
        XCTAssertEqual(failure, .storageFailed)
        XCTAssertFalse(BackendAuthClient.authSessionTokenReadsAreAllowed())
        XCTAssertNil(BackendAuthClient.verifiedCredentialOwner())
    }
    #endif
}
