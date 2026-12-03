import GRPCCore

public struct BearerAuthClientInterceptor: ClientInterceptor {
    private let accessToken: String

    public init(accessToken: String) {
        self.accessToken = accessToken
    }

    public func intercept<Input: Sendable, Output: Sendable>(
        request: StreamingClientRequest<Input>,
        context: ClientContext,
        next: (
            _ request: StreamingClientRequest<Input>,
            _ context: ClientContext
        ) async throws -> StreamingClientResponse<Output>
    ) async throws -> StreamingClientResponse<Output> {
        var authenticatedRequest = request
        authenticatedRequest.metadata.replaceOrAddString("Bearer \(accessToken)", forKey: "authorization")
        return try await next(authenticatedRequest, context)
    }
}
