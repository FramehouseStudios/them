import XCTest
@testable import them

final class BackendScreenplayProjectActivationTests: XCTestCase {
    override func tearDown() {
        ScreenplayProjectActivationURLProtocolStub.handler = nil
        UserDefaults.standard.removeObject(forKey: "client_token")
        UserDefaults.standard.removeObject(forKey: "user_id")
        super.tearDown()
    }

    @MainActor
    func testFirstProjectPersistsConfirmedBytesThenBothRequestLinkedHistoriesBeforeSelection() async throws {
        let recorder = ScreenplayProjectActivationRequestRecorder()
        let owner = ScreenplayStudioAuthContext(userID: "writer", sessionIntentGeneration: 7)
        let first = "INT. TRAIN - DAY\nThe doors open.\n"
        let save = StudioFirstProjectSave(selectionID: UUID(), draft: first, title: "Train", phase: "scene_draft",
                                          requestID: "a", owner: owner, credential: nil)
        let id = save.projectID
        let versionPath = "/screenplay/projects/\(id)/version"
        ScreenplayProjectActivationURLProtocolStub.handler = { request in
            recorder.record(request)
            let object: [String: Any]
            switch request.url?.path {
            case "/session":
                object = ["client_token": "test", "expires_in": 3600, "remembered_names": []]
            case "/screenplay/projects":
                object = ["project": ["id": id, "title": "Train"]]
            case versionPath:
                object = ["project_id": id, "version_id": "v1", "status": "saved"]
            case "/realtime/turn_commit":
                object = ["ok": true, "action": "commit", "status": "ok", "turn_id": "turn"]
            case "/history":
                let threads = recorder.requests.filter { $0.path == "/realtime/turn_commit" }.enumerated().map {
                    index, post -> [String: Any] in
                    var row = post.bodyObject?["studio"] as? [String: Any] ?? [:]
                    row["request_id"] = post.bodyObject?["request_id"]
                    row["id"] = "turn-\(index)"
                    row["turn"] = index + 1
                    row["updated_at"] = 1
                    for key in ["user", "assistant", "title", "preview"] { row[key] = "Train" }
                    return row
                }
                object = ["source": "fixture", "source_ip": "", "remembered_names": [],
                          "conversation_count": threads.count, "threads": threads]
            default:
                throw URLError(.unsupportedURL)
            }
            return ScreenplayProjectActivationHTTPStub(status: 200, headers: ["Content-Type": "application/json"],
                                                        body: try JSONSerialization.data(withJSONObject: object))
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ScreenplayProjectActivationURLProtocolStub.self]
        let api = BackendMemoryAPI(session: URLSession(configuration: config),
                                   baseURL: URL(string: "https://screenplay-project-activation.test")!,
                                   studioOwner: { owner })
        var selected = ""
        var editor = first
        func record(_ requestID: String, _ projectID: String, _ text: String) async {
            let metadata = BackendStudioThreadCommitMetadata(
                screenplayProjectId: projectID, screenplayDocumentRevisionId: "", screenplayTarget: "page",
                screenplayPromptSource: "typed", screenplayWriteId: "write-" + requestID,
                screenplayAnchorLine: 1, screenplayAnchorEndLine: 2, screenplayInsertionMode: "insert_after_anchor",
                screenplayAnchorSceneLabel: "", screenplayAnchorDraftSceneId: "", screenplayAnchorOutlineSceneId: "",
                screenplayAnchorOutlineBeatIds: [], screenplayAnchorScriptNodeId: "", screenplayNoteTitle: "Wrote to page",
                screenplayNoteBody: text, screenplayInsertedText: text, screenplayReplacementApplied: false,
                screenplayReplacedWriteId: "", screenplayRevisedBlockText: "", screenplayResolvedAnchorExcerpt: text
            )
            do {
                _ = try await api.commitRealtimeTurn(userMessage: "Continue", assistantMessage: text,
                                                     requestId: requestID, studioMetadata: metadata)
                XCTAssertTrue(selected.isEmpty)
            } catch {
                XCTFail("Missing history POST: \(error)")
            }
        }
        save.appendHistory { projectID in
            await record("a", projectID, first)
            editor += "A second train arrives."
            save.appendHistory { await record("b", $0, "A second train arrives.") }
        }
        let result = try await save.save(api: api, whileCurrent: {
            if recorder.requests.last?.path == "/screenplay/projects" { editor += "The writer types.\n" }
            return selected.isEmpty
        })
        let saved = try XCTUnwrap(result)
        selected = saved.project.id
        XCTAssertEqual(selected, id)
        XCTAssertEqual(saved.versionID, "v1")
        XCTAssertEqual(editor, first + "The writer types.\nA second train arrives.")
        let posts = recorder.requests.filter { $0.method == "POST" && $0.path != "/session" }
        XCTAssertEqual(posts.map(\.path), ["/screenplay/projects", versionPath, "/realtime/turn_commit", "/realtime/turn_commit"])
        XCTAssertEqual(posts.first?.bodyObject?["project_id"] as? String, id)
        let version = try XCTUnwrap(posts.first { $0.path == versionPath })
        XCTAssertEqual(version.bodyObject?["draft"] as? String, first)
        XCTAssertEqual(version.bodyObject?["client_request_id"] as? String, "first-a")
        let history = try await api.fetchHistory(force: true, screenplayProjectId: id).payload.threads
        XCTAssertEqual(history.compactMap(\.requestId), ["a", "b"])
        XCTAssertEqual(history.compactMap(\.screenplayProjectId), [id, id])
        XCTAssertEqual(history.compactMap(\.screenplayWriteId), ["write-a", "write-b"])
        XCTAssertEqual(history.compactMap(\.screenplayInsertedText), [first.trimmingCharacters(in: .newlines), "A second train arrives."])
    }

    @MainActor
    func testFirstProjectRetriesIdenticalVersionAndRetainsUnacknowledgedHistory() async throws {
        let recorder = ScreenplayProjectActivationRequestRecorder()
        let owner = ScreenplayStudioAuthContext(userID: "writer", sessionIntentGeneration: 8)
        let draft = "INT. TRAIN - DAY\nThey board.\n"
        let save = StudioFirstProjectSave(selectionID: UUID(), draft: draft, title: "Train", phase: "scene_draft",
                                          requestID: "original", owner: owner, credential: nil)
        let id = save.projectID
        let path = "/screenplay/projects/\(id)/version"
        let api = firstVersionRetryAPI(id: id, owner: owner, recorder: recorder)
        var deliveries: [String] = []
        save.appendHistory { _ in deliveries.append("first") }
        save.appendHistory { project in
            XCTAssertEqual(project, id)
            deliveries.append("second")
            if deliveries.count < 4 { throw URLError(.networkConnectionLost) }
        }
        do {
            _ = try await save.save(api: api, whileCurrent: { true })
            XCTFail("Selection must wait for the missing history acknowledgement")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .networkConnectionLost)
        }
        XCTAssertEqual(deliveries, ["first", "second", "second"])
        save.appendHistory { _ in deliveries.append("third") }
        let stale = try await save.save(api: api, whileCurrent: { false })
        XCTAssertNil(stale)
        let restored = try await save.save(api: api, whileCurrent: { true })
        XCTAssertEqual(restored?.versionID, "original-v1")
        XCTAssertEqual(deliveries, ["first", "second", "second", "second", "third"])
        XCTAssertEqual(recorder.requests.filter { $0.path == "/screenplay/projects" }.count, 1)
        let versions = recorder.requests.filter { $0.path == path }
        XCTAssertEqual(versions.compactMap { $0.bodyObject?["client_request_id"] as? String }, ["first-original", "first-original"])
        XCTAssertEqual(versions.compactMap { $0.bodyObject?["draft"] as? String }, [draft, draft])
    }

    func testActivateScreenplayProjectPostsToActivationRoute() async throws {
        let recorder = ScreenplayProjectActivationRequestRecorder()
        ScreenplayProjectActivationURLProtocolStub.handler = { request in
            recorder.record(request)
            switch request.url?.path {
            case "/session":
                return ScreenplayProjectActivationHTTPStub(
                    status: 200,
                    headers: ["Content-Type": "application/json"],
                    body: Data(#"{ "client_token": "client-test", "expires_in": 3600, "remembered_names": [] }"#.utf8)
                )
            case "/screenplay/projects/proj-2/activate":
                return ScreenplayProjectActivationHTTPStub(
                    status: 200,
                    headers: ["Content-Type": "application/json"],
                    body: Data(
                        #"""
                        {
                          "stage": "screenplay_project_activate",
                          "status": "activated",
                          "project_id": "proj-2",
                          "screenplay_active_project_id": "proj-2",
                          "screenplay_project_count": 2,
                          "project": {
                            "id": "proj-2",
                            "title": "Second Project",
                            "updated_at": 1700000000000
                          }
                        }
                        """#.utf8
                    )
                )
            default:
                return ScreenplayProjectActivationHTTPStub(
                    status: 404,
                    headers: ["Content-Type": "application/json"],
                    body: Data(#"{ "error": "not_found" }"#.utf8)
                )
            }
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ScreenplayProjectActivationURLProtocolStub.self]
        let session = URLSession(configuration: configuration)
        let api = BackendMemoryAPI(
            session: session,
            baseURL: URL(string: "https://screenplay-project-activation.test")!
        )

        let response = try await api.activateScreenplayProject(projectId: "proj-2")

        XCTAssertEqual(response.payload.status, "activated")
        XCTAssertEqual(response.payload.projectId, "proj-2")
        XCTAssertEqual(response.payload.screenplayActiveProjectId, "proj-2")
        XCTAssertEqual(response.payload.project?.id, "proj-2")

        let activateRequest = try XCTUnwrap(recorder.requests.first { $0.path == "/screenplay/projects/proj-2/activate" })
        XCTAssertEqual(activateRequest.method, "POST")
        XCTAssertEqual(activateRequest.bodyObject?.isEmpty, true)
    }

    func testUpsertScreenplayProjectSendsFeatureSpineMetadata() async throws {
        let recorder = ScreenplayProjectActivationRequestRecorder()
        ScreenplayProjectActivationURLProtocolStub.handler = { request in
            recorder.record(request)
            switch request.url?.path {
            case "/session":
                return ScreenplayProjectActivationHTTPStub(
                    status: 200,
                    headers: ["Content-Type": "application/json"],
                    body: Data(#"{ "client_token": "client-test", "expires_in": 3600, "remembered_names": [] }"#.utf8)
                )
            case "/screenplay/projects":
                return ScreenplayProjectActivationHTTPStub(
                    status: 200,
                    headers: ["Content-Type": "application/json"],
                    body: Data(
                        #"""
                        {
                          "stage": "screenplay_project",
                          "status": "updated",
                          "project_id": "proj-feature",
                          "screenplay_active_project_id": "proj-feature",
                          "screenplay_project_count": 1,
                          "project": {
                            "id": "proj-feature",
                            "title": "Feature Project",
                            "logline": "A courier crosses a flooded Los Angeles.",
                            "theme_argument": "Truth is only love when it costs something.",
                            "central_question": "Can Sol tell the truth in time?",
                            "protagonist_want": "Sol wants to deliver the confession unseen.",
                            "protagonist_need": "Sol needs to stop treating honesty as punishment.",
                            "antagonistic_force": "A surveillance startup.",
                            "act_position": "Act IIb",
                            "ending_image": "Sol walks into sunrise with the truth public.",
                            "unresolved_setups": ["The blue key has not paid off."]
                          }
                        }
                        """#.utf8
                    )
                )
            default:
                return ScreenplayProjectActivationHTTPStub(
                    status: 404,
                    headers: ["Content-Type": "application/json"],
                    body: Data(#"{ "error": "not_found" }"#.utf8)
                )
            }
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ScreenplayProjectActivationURLProtocolStub.self]
        let session = URLSession(configuration: configuration)
        let api = BackendMemoryAPI(
            session: session,
            baseURL: URL(string: "https://screenplay-project-activation.test")!
        )

        let response = try await api.upsertScreenplayProject(
            projectId: "proj-feature",
            title: "Feature Project",
            phase: "scene_draft",
            logline: "A courier crosses a flooded Los Angeles.",
            themeArgument: "Truth is only love when it costs something.",
            centralQuestion: "Can Sol tell the truth in time?",
            protagonistWant: "Sol wants to deliver the confession unseen.",
            protagonistNeed: "Sol needs to stop treating honesty as punishment.",
            antagonisticForce: "A surveillance startup.",
            actPosition: "Act IIb",
            endingImage: "Sol walks into sunrise with the truth public.",
            unresolvedSetups: ["The blue key has not paid off."]
        )

        XCTAssertEqual(response.payload.project?.logline, "A courier crosses a flooded Los Angeles.")
        XCTAssertEqual(response.payload.project?.themeArgument, "Truth is only love when it costs something.")
        let upsertRequest = try XCTUnwrap(recorder.requests.first { $0.path == "/screenplay/projects" })
        XCTAssertEqual(upsertRequest.method, "POST")
        XCTAssertEqual(upsertRequest.bodyObject?["project_id"] as? String, "proj-feature")
        XCTAssertEqual(upsertRequest.bodyObject?["logline"] as? String, "A courier crosses a flooded Los Angeles.")
        XCTAssertEqual(upsertRequest.bodyObject?["theme_argument"] as? String, "Truth is only love when it costs something.")
        XCTAssertEqual(upsertRequest.bodyObject?["central_question"] as? String, "Can Sol tell the truth in time?")
        XCTAssertEqual(upsertRequest.bodyObject?["protagonist_want"] as? String, "Sol wants to deliver the confession unseen.")
        XCTAssertEqual(upsertRequest.bodyObject?["protagonist_need"] as? String, "Sol needs to stop treating honesty as punishment.")
        XCTAssertEqual(upsertRequest.bodyObject?["antagonistic_force"] as? String, "A surveillance startup.")
        XCTAssertEqual(upsertRequest.bodyObject?["act_position"] as? String, "Act IIb")
        XCTAssertEqual(upsertRequest.bodyObject?["ending_image"] as? String, "Sol walks into sunrise with the truth public.")
        XCTAssertEqual(upsertRequest.bodyObject?["unresolved_setups"] as? [String], ["The blue key has not paid off."])
    }
}

private struct ScreenplayProjectActivationHTTPStub {
    let status: Int
    let headers: [String: String]
    let body: Data
}

private final class ScreenplayProjectActivationURLProtocolStub: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> ScreenplayProjectActivationHTTPStub)?

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "screenplay-project-activation.test"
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
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: stub.status,
                httpVersion: "HTTP/1.1",
                headerFields: stub.headers
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: stub.body)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private struct RecordedScreenplayProjectActivationRequest {
    let method: String
    let path: String
    let bodyObject: [String: Any]?
}

private final class ScreenplayProjectActivationRequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var requests: [RecordedScreenplayProjectActivationRequest] = []

    func record(_ request: URLRequest) {
        let bodyObject: [String: Any]?
        if let body = Self.bodyData(from: request),
           let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
            bodyObject = object
        } else {
            bodyObject = nil
        }

        let record = RecordedScreenplayProjectActivationRequest(
            method: request.httpMethod ?? "",
            path: request.url?.path ?? "",
            bodyObject: bodyObject
        )
        lock.lock()
        requests.append(record)
        lock.unlock()
    }

    private static func bodyData(from request: URLRequest) -> Data? {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else {
            return nil
        }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let bufferSize = 1024
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let read = stream.read(buffer, maxLength: bufferSize)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }
}

@MainActor
private func firstVersionRetryAPI(id: String, owner: ScreenplayStudioAuthContext,
                                  recorder: ScreenplayProjectActivationRequestRecorder) -> BackendMemoryAPI {
    let path = "/screenplay/projects/\(id)/version"
    ScreenplayProjectActivationURLProtocolStub.handler = { request in
        recorder.record(request)
        let object: [String: Any]
        switch request.url?.path {
        case "/session":
            object = ["client_token": "test", "expires_in": 3600, "remembered_names": []]
        case "/screenplay/projects":
            object = ["project": ["id": id, "title": "Train"]]
        case path:
            if recorder.requests.filter({ $0.path == path }).count == 1 { throw URLError(.networkConnectionLost) }
            object = ["project_id": id, "version_id": "original-v1", "status": "replayed", "replayed": true]
        default: throw URLError(.unsupportedURL)
        }
        return ScreenplayProjectActivationHTTPStub(status: 200, headers: ["Content-Type": "application/json"],
                                                    body: try JSONSerialization.data(withJSONObject: object))
    }
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [ScreenplayProjectActivationURLProtocolStub.self]
    return BackendMemoryAPI(session: URLSession(configuration: config),
                               baseURL: URL(string: "https://screenplay-project-activation.test")!,
                               studioOwner: { owner })
}

// Reuse the same lost-response transport with the mounted editor. Intervene
// after sending the version and before the state machine accepts its reply.
@MainActor
func retryFirstVersion(_ save: StudioFirstProjectSave, whileCurrent: @MainActor () -> Bool,
                       interrupt: @MainActor () -> Void) async throws
    -> (project: BackendScreenplayProjectSummary, versionID: String)? {
    let recorder = ScreenplayProjectActivationRequestRecorder()
    let api = firstVersionRetryAPI(id: save.projectID, owner: save.owner, recorder: recorder)
    defer { ScreenplayProjectActivationURLProtocolStub.handler = nil }
    var interrupted = false
    let saved = try await save.save(api: api, whileCurrent: {
        if !interrupted, recorder.requests.last?.path.hasSuffix("/version") == true {
            interrupted = true
            interrupt()
        }
        return whileCurrent()
    })
    let versions = recorder.requests.filter { $0.path.hasSuffix("/version") }
    XCTAssertEqual(versions.compactMap { $0.bodyObject?["draft"] as? String }, [save.draft, save.draft])
    XCTAssertEqual(versions.compactMap { $0.bodyObject?["client_request_id"] as? String },
                   Array(repeating: "first-" + save.requestID, count: 2))
    return saved
}
