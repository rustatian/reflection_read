import GRPCCore
import GRPCNIOTransportHTTP2TransportServices

enum GRPCTransportRunner {
    static func run<Result: Sendable>(
        endpoint: APIEndpoint,
        accessToken: String? = nil,
        _ body: @Sendable (GRPCClient<HTTP2ClientTransport.TransportServices>) async throws -> Result
    ) async throws -> Result {
        let transport = try HTTP2ClientTransport.TransportServices(
            target: endpoint.resolvableTarget,
            transportSecurity: endpoint.usesTLS ? .tls : .plaintext
        )
        let interceptors: [any ClientInterceptor] =
            accessToken.map {
                [BearerAuthClientInterceptor(accessToken: $0)]
            } ?? []
        return try await withGRPCClient(
            transport: transport,
            interceptors: interceptors
        ) { grpcClient in
            try await body(grpcClient)
        }
    }
}
