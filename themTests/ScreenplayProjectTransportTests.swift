import Foundation
import XCTest
@testable import them

final class ScreenplayProjectTransportTests: XCTestCase {
    private let origin = URL(string: "https://writer.example.invalid")!
    private let other = URL(string: "https://alternate.example.invalid")!
    private var writer: BackendVerifiedCredentialOwner {
        BackendVerifiedCredentialOwner(userID: "writer", backendOrigin: origin, sessionEpoch: 2, sessionIntentGeneration: 4)
    }

    private func request(_ url: URL, bearer: String = "fixture") -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer " + bearer, forHTTPHeaderField: "Authorization")
        request.setValue("writer", forHTTPHeaderField: "X-User-Id")
        return request
    }

    private func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ScreenplayTransportStub.self]
        return URLSession(configuration: config)
    }

    func testVerifiedNamedRequestReportsTheFinalURLAndAuthenticatedWriter() async throws {
        let writer = writer
        let transport = try ScreenplayProjectTransport(origin: origin, expectedOwner: writer) {
            .bound(writer, bearer: "fixture", unexpired: true)
        }
        let session = session()
        defer { session.finishTasksAndInvalidate() }
        let url = origin.appendingPathComponent("screenplay/projects/named")
        let (_, http, verified) = try await transport.send(request(url), session: session)
        XCTAssertEqual(http.url, url)
        XCTAssertEqual(verified, writer)
    }

    func testLegacySessionCanReadSameOriginButCannotEstablishOfflineOwnership() async throws {
        let origin = origin
        let transport = try ScreenplayProjectTransport(origin: origin, expectedOwner: nil) { .legacy(configuredOrigin: origin) }
        let session = session()
        defer { session.finishTasksAndInvalidate() }
        let (_, _, owner) = try await transport.send(request(origin), session: session)
        XCTAssertNil(owner)
        XCTAssertThrowsError(try ScreenplayProjectTransport(origin: origin, expectedOwner: writer) { .legacy(configuredOrigin: origin) })
        let fallback = try ScreenplayProjectTransport(origin: other, expectedOwner: nil) { .legacy(configuredOrigin: origin) }
        await assertRejected(fallback, request(other), session)
    }

    func testChangedDestinationWrongBearerAndMismatchedFinalResponseAreRejected() async throws {
        let writer = writer
        let transport = try ScreenplayProjectTransport(origin: origin, expectedOwner: writer) {
            .bound(writer, bearer: "fixture", unexpired: true)
        }
        let session = session()
        defer { session.finishTasksAndInvalidate() }
        XCTAssertThrowsError(try ScreenplayProjectTransport(origin: other, expectedOwner: writer) {
            .bound(writer, bearer: "fixture", unexpired: true)
        })
        await assertRejected(transport, request(other), session)
        await assertRejected(transport, request(origin, bearer: "different-fixture"), session)
        var missingUser = request(origin)
        missingUser.setValue(nil, forHTTPHeaderField: "X-User-Id")
        await assertRejected(transport, missingUser, session)
        await assertRejected(transport, request(origin.appendingPathComponent("different-final-origin")), session)
    }

    func testCredentialRotationPreservesOwnerAndNewInteractiveSessionIsRejected() async throws {
        let writer = writer
        let rotated = BackendVerifiedCredentialOwner(userID: writer.userID, backendOrigin: origin, sessionEpoch: 3,
            sessionIntentGeneration: writer.sessionIntentGeneration)
        let credential = ScreenplayTransportTestCredential(.bound(writer, bearer: "first", unexpired: true))
        let transport = try ScreenplayProjectTransport(origin: origin, expectedOwner: writer, credential: credential.read)
        let session = session()
        defer { session.finishTasksAndInvalidate() }
        credential.set(.bound(rotated, bearer: "rotated", unexpired: true))
        let (_, _, owner) = try await transport.send(request(origin, bearer: "rotated"), session: session)
        XCTAssertEqual(owner, rotated)
        let nextSignIn = BackendVerifiedCredentialOwner(userID: writer.userID, backendOrigin: origin, sessionEpoch: 4,
            sessionIntentGeneration: writer.sessionIntentGeneration + 1)
        credential.set(.bound(nextSignIn, bearer: "interactive", unexpired: true))
        await assertRejected(transport, request(origin, bearer: "interactive"), session)
    }

    private func assertRejected(_ transport: ScreenplayProjectTransport, _ request: URLRequest, _ session: URLSession,
                                file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await transport.send(request, session: session)
            XCTFail("Untrusted exchange completed", file: file, line: line)
        } catch BackendMemoryAPIError.invalidResponse {
        } catch {
            XCTFail("Expected invalidResponse; received \(error)", file: file, line: line)
        }
    }
}

private final class ScreenplayTransportTestCredential: @unchecked Sendable {
    private let lock = NSLock()
    private var value: ScreenplayTransportCredential
    nonisolated init(_ value: ScreenplayTransportCredential) { self.value = value }
    nonisolated func read() -> ScreenplayTransportCredential { lock.withLock { value } }
    nonisolated func set(_ next: ScreenplayTransportCredential) { lock.withLock { value = next } }
}

private final class ScreenplayTransportStub: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let finalURL = url.lastPathComponent == "different-final-origin" ? URL(string: "https://alternate.example.invalid")! : url
        let response = HTTPURLResponse(url: finalURL, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
