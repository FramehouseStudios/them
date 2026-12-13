import Foundation

/// A legacy credential may use the configured server, but cannot prove ownership of an offline project.
nonisolated enum ScreenplayTransportCredential: Sendable {
    case legacy(configuredOrigin: URL)
    case bound(BackendVerifiedCredentialOwner, bearer: String, unexpired: Bool)

    var owner: BackendVerifiedCredentialOwner? {
        if case .bound(let owner, _, _) = self { return owner }
        return nil
    }
}

nonisolated struct ScreenplayProjectTransport: Sendable {
    let origin: URL
    private let initialOwner: BackendVerifiedCredentialOwner?
    private let requiresAuthenticatedRequest: Bool
    private let currentCredential: @Sendable () throws -> ScreenplayTransportCredential

    init(origin: URL, expectedOwner: BackendVerifiedCredentialOwner?,
         credential: @escaping @Sendable () throws -> ScreenplayTransportCredential = BackendAuthClient.screenplayTransportCredential) throws {
        self.origin = origin
        self.currentCredential = credential
        let observed = try credential().owner
        if let observed {
            guard BackendAPIResponseValidator.hasMatchingOrigin(requestURL: origin, responseURL: observed.backendOrigin)
            else { throw BackendMemoryAPIError.invalidResponse }
        }
        guard expectedOwner == nil || Self.sameWriter(expectedOwner, observed) else { throw BackendMemoryAPIError.invalidResponse }
        initialOwner = observed
        requiresAuthenticatedRequest = expectedOwner != nil
    }

    /// Epoch advances on token refresh. Interactive sign-in advances the intent, even for the same user.
    private static func sameWriter(_ first: BackendVerifiedCredentialOwner?, _ second: BackendVerifiedCredentialOwner?) -> Bool {
        guard let first, let second else { return first == nil && second == nil }
        return first.userID == second.userID && first.sessionIntentGeneration == second.sessionIntentGeneration &&
            BackendAPIResponseValidator.hasMatchingOrigin(requestURL: first.backendOrigin, responseURL: second.backendOrigin)
    }

    private func credentialForCurrentWriter() throws -> ScreenplayTransportCredential {
        let credential = try currentCredential()
        guard Self.sameWriter(initialOwner, credential.owner) else { throw BackendMemoryAPIError.invalidResponse }
        return credential
    }

    func send(_ request: URLRequest, session: URLSession) async throws -> (Data, HTTPURLResponse, BackendVerifiedCredentialOwner?) {
        guard BackendAPIResponseValidator.hasMatchingOrigin(requestURL: origin, responseURL: request.url) else {
            throw BackendMemoryAPIError.invalidResponse
        }
        let credential = try credentialForCurrentWriter()
        var authenticatedOwner: BackendVerifiedCredentialOwner?
        switch credential {
        case .legacy(let configuredOrigin):
            if request.value(forHTTPHeaderField: "Authorization") != nil,
               !BackendAPIResponseValidator.hasMatchingOrigin(requestURL: configuredOrigin, responseURL: request.url) {
                throw BackendMemoryAPIError.invalidResponse
            }
        case .bound(let owner, let token, let unexpired):
            let bearer = request.value(forHTTPHeaderField: "Authorization")
            let user = request.value(forHTTPHeaderField: "X-User-Id")
            guard bearer == nil || bearer == "Bearer \(token)", user == nil || user == owner.userID else {
                throw BackendMemoryAPIError.invalidResponse
            }
            if requiresAuthenticatedRequest && (bearer == nil || user == nil) { throw BackendMemoryAPIError.invalidResponse }
            if bearer != nil && user != nil && unexpired { authenticatedOwner = owner }
        }
        let (data, response) = try await session.data(for: request, delegate: BackendHTTPRedirectGuard.shared)
        guard let http = response as? HTTPURLResponse,
              BackendAPIResponseValidator.hasMatchingOrigin(requestURL: origin, responseURL: http.url) else {
            throw BackendMemoryAPIError.invalidResponse
        }
        let current = try credentialForCurrentWriter()
        if case .bound(let owner, _, true) = current, authenticatedOwner != nil {
            return (data, http, owner)
        }
        return (data, http, nil)
    }
}
