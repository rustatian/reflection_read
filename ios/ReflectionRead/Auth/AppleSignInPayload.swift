struct AppleSignInPayload: Sendable, Equatable {
    let idToken: String
    let authorizationCode: String
    let rawNonce: String
    let displayName: String?
}
