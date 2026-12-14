nonisolated struct BackendAuthRequestIdentity: Equatable, Sendable {
    let sessionEpoch: Int
    let userID: String
    let clientToken: String
    let accessToken: String
}

nonisolated struct BackendAuthOperationIntent: Equatable, Sendable {
    let sessionGeneration: Int
    let rememberedLoginGeneration: Int
}
