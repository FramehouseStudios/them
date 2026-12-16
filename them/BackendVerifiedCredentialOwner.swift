import CryptoKit
import Foundation

/// Identifies the writer only while the committed credential pair and its issuing origin are still current.
nonisolated struct BackendVerifiedCredentialOwner: Codable, Equatable, Sendable {
    let userID: String
    let backendOrigin: URL
    let sessionEpoch: Int
    let sessionIntentGeneration: Int
}

nonisolated struct BackendCredentialOriginProof: Codable, Sendable {
    let owner: BackendVerifiedCredentialOwner
    private let accessDigest: Data
    private let refreshDigest: Data

    init?(response: BackendAuthHTTPResponse<BackendAuthEnvelope>, sessionEpoch: Int, intent: Int) {
        guard response.payload.ok, let userID = response.payload.user?.userId,
              !userID.isEmpty, userID == userID.trimmingCharacters(in: .whitespacesAndNewlines),
              let access = (response.payload.accessToken ?? response.payload.token)?.trimmingCharacters(in: .whitespacesAndNewlines),
              let refresh = response.payload.refreshToken?.trimmingCharacters(in: .whitespacesAndNewlines),
              !access.isEmpty, !refresh.isEmpty else { return nil }
        owner = BackendVerifiedCredentialOwner(userID: userID, backendOrigin: response.origin,
            sessionEpoch: sessionEpoch, sessionIntentGeneration: intent)
        accessDigest = Self.digest(access)
        refreshDigest = Self.digest(refresh)
    }

    func matches(_ lease: BackendAuthSessionLease, intent: Int, backend: URL) -> Bool {
        owner.sessionIntentGeneration == intent && permitsRotation(of: lease, at: backend)
    }

    func permitsRotation(of lease: BackendAuthSessionLease, at backend: URL) -> Bool {
        owner.sessionEpoch == lease.sessionGeneration && owner.userID == lease.userID &&
            BackendAPIResponseValidator.hasMatchingOrigin(requestURL: owner.backendOrigin, responseURL: backend) &&
            accessDigest == Self.digest(lease.accessToken) && refreshDigest == Self.digest(lease.refreshToken)
    }

    func currentOwner(lease: BackendAuthSessionLease?, storedUserID: String?, intent: Int,
                      backend: URL, accessExpiresAt: TimeInterval, now: TimeInterval) -> BackendVerifiedCredentialOwner? {
        guard let lease, storedUserID == owner.userID, accessExpiresAt > now,
              matches(lease, intent: intent, backend: backend) else { return nil }
        return owner
    }

    static func allowsRefresh(previous: Self?, lease: BackendAuthSessionLease, currentLease: BackendAuthSessionLease?,
                              intent: Int, currentIntent: Int, endpoint: URL, currentBackend: URL) -> Bool {
        intent == currentIntent && lease == currentLease &&
            BackendAPIResponseValidator.hasMatchingOrigin(requestURL: endpoint, responseURL: currentBackend) &&
            (previous?.permitsRotation(of: lease, at: endpoint) ?? true)
    }

    func rotated(to response: BackendAuthHTTPResponse<BackendAuthEnvelope>, epoch: Int) -> Self? {
        guard owner.userID == response.payload.user?.userId,
              BackendAPIResponseValidator.hasMatchingOrigin(requestURL: owner.backendOrigin, responseURL: response.origin)
        else { return nil }
        // A cancelled interactive attempt still permits same-origin transport. Its previous writer authority stays expired.
        return Self(response: response, sessionEpoch: epoch, intent: owner.sessionIntentGeneration)
    }

    var isWellFormed: Bool {
        guard let url = URLComponents(url: owner.backendOrigin, resolvingAgainstBaseURL: false),
              ["https", "http"].contains(url.scheme), let host = url.host, !host.isEmpty else { return false }
        return url.user == nil && url.password == nil && url.path.isEmpty && url.query == nil && url.fragment == nil &&
            !owner.userID.isEmpty && owner.userID == owner.userID.trimmingCharacters(in: .whitespacesAndNewlines) &&
            owner.sessionEpoch > 0 && owner.sessionIntentGeneration > 0 && accessDigest.count == 32 && refreshDigest.count == 32
    }

    private static func digest(_ value: String) -> Data { Data(SHA256.hash(data: Data(value.utf8))) }
}

/// A missing record is compatible only with sessions that predate issuer binding.
nonisolated enum BackendStoredCredentialOrigin {
    static let account = "auth_credential_origin_v1"
    static let requiredKey = "auth_credential_origin_required"

    case legacy
    case verified(BackendCredentialOriginProof)
    case unavailable

    init(required: Bool, read: (String) -> BackendKeychainStringReadResult) {
        switch read(Self.account) {
        case .notFound where !required:
            self = .legacy
        case .value(let value):
            guard required, let proof = try? JSONDecoder().decode(BackendCredentialOriginProof.self, from: Data(value.utf8)),
                  proof.isWellFormed else {
                self = .unavailable
                return
            }
            self = .verified(proof)
        default:
            self = .unavailable
        }
    }

    func logoutOrigin(for lease: BackendAuthSessionLease?, legacyBackend: URL) -> URL? {
        switch self {
        case .legacy: return legacyBackend
        case .unavailable: return nil
        case .verified(let proof):
            let issuer = proof.owner.backendOrigin
            guard let lease, proof.permitsRotation(of: lease, at: issuer) else { return nil }
            return issuer
        }
    }

    func allowsRefresh(lease: BackendAuthSessionLease, currentLease: BackendAuthSessionLease?, intent: Int,
                       currentIntent: Int, endpoint: URL, currentBackend: URL) -> Bool {
        let previous: BackendCredentialOriginProof?
        switch self {
        case .unavailable: return false
        case .legacy: previous = nil
        case .verified(let proof): previous = proof
        }
        return BackendCredentialOriginProof.allowsRefresh(previous: previous, lease: lease, currentLease: currentLease,
            intent: intent, currentIntent: currentIntent, endpoint: endpoint, currentBackend: currentBackend)
    }
}

nonisolated enum BackendCredentialOriginUpdate {
    case interactive
    case refresh(BackendStoredCredentialOrigin)

    /// Called inside the existing session mutation, before credentials become readable.
    func commit(_ response: BackendAuthHTTPResponse<BackendAuthEnvelope>, defaults: UserDefaults,
                write: (String, String) -> Bool) -> Bool {
        let epoch = BackendAuthClient.advanceAuthSessionEpoch(defaults: defaults)
        guard BackendAuthClient.authSessionEpoch(defaults: defaults) == epoch else { return false }
        let proof: BackendCredentialOriginProof?
        switch self {
        case .interactive:
            let intent = BackendAuthClient.reserveAuthSessionIntent(defaults: defaults)
            guard BackendAuthClient.authSessionIntentGeneration(defaults: defaults) == intent else { return false }
            proof = BackendCredentialOriginProof(response: response, sessionEpoch: epoch, intent: intent)
        case .refresh(.verified(let prior)):
            proof = prior.rotated(to: response, epoch: epoch)
        case .refresh(.legacy):
            return true
        case .refresh(.unavailable):
            return false
        }
        guard let proof, proof.isWellFormed, let data = try? JSONEncoder().encode(proof),
              let value = String(data: data, encoding: .utf8),
              write(value, BackendStoredCredentialOrigin.account) else { return false }
        return BackendUserDefaultsStore.set(true, forKey: BackendStoredCredentialOrigin.requiredKey, defaults: defaults)
    }
}

/// The origin belongs to the final, validated HTTP exchange. It is never decoded from JSON.
nonisolated struct BackendAuthHTTPResponse<Payload> {
    let payload: Payload
    let origin: URL

    private init(payload: Payload, origin: URL) {
        self.payload = payload
        self.origin = origin
    }

    static func decode(_ type: Payload.Type, request: URLRequest, response: URLResponse, data: Data,
                       errorMessage: (Data) -> String) throws -> Self where Payload: Decodable {
        guard let http = response as? HTTPURLResponse else { throw BackendMemoryAPIError.invalidResponse }
        guard BackendAPIResponseValidator.hasMatchingOrigin(requestURL: request.url, responseURL: http.url),
              let finalURL = http.url, var parts = URLComponents(url: finalURL, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(), ["http","https"].contains(scheme),
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              BackendAPIResponseValidator.isJSONResponse(http, data: data) else {
            throw BackendMemoryAPIError.server(status: 502, message: "Backend service unavailable. Please try again.")
        }
        guard (200...299).contains(http.statusCode) else {
            throw BackendMemoryAPIError.server(status: http.statusCode, message: errorMessage(data))
        }
        parts.scheme = scheme
        parts.host = host.lowercased()
        parts.path = ""
        parts.query = nil
        parts.fragment = nil
        if (scheme == "https" && parts.port == 443) || (scheme == "http" && parts.port == 80) { parts.port = nil }
        guard let origin = parts.url else { throw BackendMemoryAPIError.invalidResponse }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return Self(payload: try decoder.decode(type, from: data), origin: origin)
    }
}

nonisolated extension BackendAuthClient {
    static func authUsersReferToSameAccount(
        _ lhs: BackendAuthUser,
        _ rhs: BackendAuthUser
    ) -> Bool {
        let leftUserID = lhs.userId.trimmingCharacters(in: .whitespacesAndNewlines)
        let rightUserID = rhs.userId.trimmingCharacters(in: .whitespacesAndNewlines)
        if !leftUserID.isEmpty, !rightUserID.isEmpty {
            return leftUserID == rightUserID
        }
        let leftEmail = lhs.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let rightEmail = rhs.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !leftEmail.isEmpty && leftEmail == rightEmail
    }

    static func decodeErrorMessage(from data: Data) -> String {
        struct ErrorPayload: Decodable {
            let error: String?
            let stage: String?
        }
        if let payload = try? JSONDecoder().decode(ErrorPayload.self, from: data),
           let error = payload.error,
           !error.isEmpty {
            // Keep the raw stage:error pair in the error value. Code that decides
            // recovery (requiresUserAuthentication, retry policy) matches on it;
            // the writer-facing sentence is produced in errorDescription.
            if let stage = payload.stage, !stage.isEmpty {
                return "\(stage): \(error)"
            }
            return error
        }
        return BackendErrorMessageSanitizer.displayMessage(from: data)
    }
}
