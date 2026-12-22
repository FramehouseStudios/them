import Foundation
import XCTest
@testable import them

final class BackendStateAuthRotationTests: XCTestCase {
    override func tearDown() {
        StateAuthRotationURLProtocolStub.handler = nil
        super.tearDown()
    }

    func testStudioWritesStopWhenSignInChangesDuringBootstrap() async throws {
        defer { BackendAuthClient.clearSharedClientToken() }
        for write in ["project", "version", "question", "history"] {
            BackendAuthClient.clearSharedClientToken()
            let account = StateAuthRotationIdentityBox(accessToken: "first")
            let requests = StateAuthRotationRequestRecorder()
            StateAuthRotationURLProtocolStub.handler = { request in
                requests.recordStateAuthorization(request.url?.path ?? "")
                account.setAccessToken("second")
                return .json(#"{"client_token":"client-state","expires_in":3600,"remembered_names":[]}"#)
            }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [StateAuthRotationURLProtocolStub.self]
            let api = BackendMemoryAPI(
                session: URLSession(configuration: configuration),
                baseURL: URL(string: "https://state-auth-rotation.test")!,
                studioOwner: {
                    ScreenplayStudioAuthContext(userID: "writer", sessionIntentGeneration:
                        account.snapshot().accessToken == "first" ? 1 : 2)
                },
                requestIdentityProvider: { _ in
                    BackendAuthRequestIdentity(sessionEpoch: 1, userID: "writer", clientToken: "", accessToken: "")
                }
            )
            do {
                switch write {
                case "project":
                    _ = try await api.upsertScreenplayProject(title: "First page")
                case "version":
                    _ = try await api.upsertScreenplayProjectVersion(projectId: "p", draft: "First page")
                case "question":
                    _ = try await api.resolvePendingScreenplayQuestion(
                        .init(id: "q", projectId: "p", projectTitle: "Test", targetField: "theme",
                              targetLabel: "Theme", question: "Why?", provisionalOptions: nil, askedAt: nil),
                        responseStatus: "answered", answer: "A"
                    )
                default:
                    _ = try await api.annotateTurnHistory(turnId: "turn", studioMetadata: .init(
                        screenplayProjectId: "p", screenplayDocumentRevisionId: "", screenplayTarget: "page",
                        screenplayPromptSource: "", screenplayWriteId: "w", screenplayAnchorLine: nil,
                        screenplayAnchorEndLine: nil, screenplayInsertionMode: "", screenplayAnchorSceneLabel: "",
                        screenplayAnchorDraftSceneId: "", screenplayAnchorOutlineSceneId: "", screenplayAnchorOutlineBeatIds: [],
                        screenplayAnchorScriptNodeId: "", screenplayNoteTitle: "", screenplayNoteBody: "",
                        screenplayInsertedText: "First page", screenplayReplacementApplied: false,
                        screenplayReplacedWriteId: "", screenplayRevisedBlockText: "", screenplayResolvedAnchorExcerpt: ""
                    ))
                }
                XCTFail("A superseded session submitted a \(write) write")
            } catch BackendMemoryAPIError.server(let status, let message) {
                XCTAssertEqual(status, 409, write)
                XCTAssertEqual(message, "auth_request_superseded", write)
            }
            XCTAssertEqual(requests.stateAuthorizations(), ["/session"], write)
        }
    }

    func testStateReadRetriesOnceWhenBearerRotatesInFlight() async throws {
        let identity = StateAuthRotationIdentityBox(accessToken: "old-access")
        let recorder = StateAuthRotationRequestRecorder()

        StateAuthRotationURLProtocolStub.handler = { request in
            switch request.url?.path {
            case "/session":
                return .json(
                    #"{"client_token":"client-state","expires_in":3600,"remembered_names":[]}"#
                )
            case "/state":
                let authorization = request.value(forHTTPHeaderField: "Authorization") ?? ""
                let attempt = recorder.recordStateAuthorization(authorization)
                if attempt == 1 {
                    identity.setAccessToken("new-access")
                    return .json(
                        #"{"stage":"auth_user","error":"user_auth_required"}"#,
                        status: 401
                    )
                }
                return .json(
                    #"{"source":"authuser:user-state","source_ip":"","state_version":"state-2","is_delta":true,"delta_no_change":false,"history_changed":false,"memory_changed":false,"since_version":"state-1","history_delta":[],"memories_delta":[]}"#
                )
            default:
                return .json(#"{"error":"not_found"}"#, status: 404)
            }
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StateAuthRotationURLProtocolStub.self]
        let api = BackendMemoryAPI(
            session: URLSession(configuration: configuration),
            baseURL: URL(string: "https://state-auth-rotation.test")!,
            requestIdentityProvider: { _ in identity.snapshot() }
        )

        let result = try await api.fetchStateDelta(
            sinceVersion: "state-1",
            historyLimit: 1,
            memoriesLimit: 1
        )

        XCTAssertEqual(result.payload.stateVersion, "state-2")
        XCTAssertEqual(recorder.stateAuthorizations(), ["Bearer old-access", "Bearer new-access"])
    }

    func testStateReadDoesNotRetryUnchangedBearer() async throws {
        let identity = StateAuthRotationIdentityBox(accessToken: "same-access")
        let recorder = StateAuthRotationRequestRecorder()

        StateAuthRotationURLProtocolStub.handler = { request in
            switch request.url?.path {
            case "/session":
                return .json(
                    #"{"client_token":"client-state","expires_in":3600,"remembered_names":[]}"#
                )
            case "/state":
                recorder.recordStateAuthorization(
                    request.value(forHTTPHeaderField: "Authorization") ?? ""
                )
                return .json(
                    #"{"stage":"auth_user","error":"user_auth_required"}"#,
                    status: 401
                )
            default:
                return .json(#"{"error":"not_found"}"#, status: 404)
            }
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StateAuthRotationURLProtocolStub.self]
        let api = BackendMemoryAPI(
            session: URLSession(configuration: configuration),
            baseURL: URL(string: "https://state-auth-rotation.test")!,
            requestIdentityProvider: { _ in identity.snapshot() }
        )

        do {
            _ = try await api.fetchStateDelta(
                sinceVersion: "state-1",
                historyLimit: 1,
                memoriesLimit: 1
            )
            XCTFail("Expected the unchanged unauthorized bearer to fail without retry.")
        } catch BackendMemoryAPIError.server(let status, let message) {
            XCTAssertEqual(status, 401)
            XCTAssertEqual(message, "auth_user: user_auth_required")
        }
        XCTAssertEqual(recorder.stateAuthorizations(), ["Bearer same-access"])
    }
}

private final class StateAuthRotationIdentityBox: @unchecked Sendable {
    private let lock = NSLock()
    private var accessToken: String

    init(accessToken: String) {
        self.accessToken = accessToken
    }

    func setAccessToken(_ value: String) {
        lock.lock()
        accessToken = value
        lock.unlock()
    }

    func snapshot() -> BackendAuthRequestIdentity {
        lock.lock()
        defer { lock.unlock() }
        return BackendAuthRequestIdentity(
            sessionEpoch: 1,
            userID: "user-state",
            clientToken: "client-state",
            accessToken: accessToken
        )
    }
}

private final class StateAuthRotationRequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var authorizations: [String] = []

    @discardableResult
    func recordStateAuthorization(_ value: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        authorizations.append(value)
        return authorizations.count
    }

    func stateAuthorizations() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return authorizations
    }
}

private struct StateAuthRotationHTTPStub {
    let status: Int
    let headers: [String: String]
    let body: Data

    static func json(_ raw: String, status: Int = 200) -> StateAuthRotationHTTPStub {
        StateAuthRotationHTTPStub(
            status: status,
            headers: ["Content-Type": "application/json"],
            body: Data(raw.utf8)
        )
    }
}

private final class StateAuthRotationURLProtocolStub: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> StateAuthRotationHTTPStub)?

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "state-auth-rotation.test"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let stub = try handler(request)
            guard let url = request.url,
                  let response = HTTPURLResponse(
                    url: url,
                    statusCode: stub.status,
                    httpVersion: "HTTP/1.1",
                    headerFields: stub.headers
                  ) else {
                throw URLError(.badServerResponse)
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: stub.body)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
