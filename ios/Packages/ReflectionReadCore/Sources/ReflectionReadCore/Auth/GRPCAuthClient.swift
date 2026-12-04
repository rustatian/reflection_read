import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2TransportServices
import GRPCProtobuf
import ReflectionReadProto
import SwiftProtobuf

public struct GRPCAuthClient: AuthClientProtocol {
    public let endpoint: APIEndpoint
    private let timeout: Duration
    private let now: @Sendable () -> Date

    public init(
        endpoint: APIEndpoint,
        timeout: Duration = .seconds(15),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.endpoint = endpoint
        self.timeout = timeout
        self.now = now
    }

    public func signInWithApple(
        idToken: String,
        authorizationCode: String,
        rawNonce: String,
        displayName: String?
    ) async throws(AuthError) -> AuthSessionResult {
        let request = Reflectionread_V1_SignInWithAppleRequest.with {
            $0.idToken = idToken
            $0.authorizationCode = authorizationCode
            $0.nonce = rawNonce
            if let displayName, !displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                $0.displayName = displayName
            }
        }
        let options = callOptions()

        let response = try await runRPC { grpcClient in
            let client = Reflectionread_V1_AuthService.Client(wrapping: grpcClient)
            return try await client.signInWithApple(request, options: options)
        }
        return try ProtoMapper.mapSession(response.session, receivedAt: now())
    }

    public func signInWithGoogle(
        idToken: String,
        rawNonce: String
    ) async throws(AuthError) -> AuthSessionResult {
        let request = Reflectionread_V1_SignInWithGoogleRequest.with {
            $0.idToken = idToken
            $0.nonce = rawNonce
        }
        let options = callOptions()

        let response = try await runRPC { grpcClient in
            let client = Reflectionread_V1_AuthService.Client(wrapping: grpcClient)
            return try await client.signInWithGoogle(request, options: options)
        }
        return try ProtoMapper.mapSession(response.session, receivedAt: now())
    }

    public func refreshSession(refreshToken: String) async throws(AuthError) -> AuthSessionResult {
        let request = Reflectionread_V1_RefreshSessionRequest.with {
            $0.refreshToken = refreshToken
        }
        let options = callOptions()

        let response = try await runRPC { grpcClient in
            let client = Reflectionread_V1_AuthService.Client(wrapping: grpcClient)
            return try await client.refreshSession(request, options: options)
        }
        return try ProtoMapper.mapSession(response.session, receivedAt: now())
    }

    public func logout(accessToken: String, refreshToken: String) async throws(AuthError) {
        let request = Reflectionread_V1_LogoutRequest.with {
            $0.refreshToken = refreshToken
        }
        let metadata = bearerMetadata(accessToken)
        let options = callOptions()

        _ = try await runRPC { grpcClient in
            let client = Reflectionread_V1_AuthService.Client(wrapping: grpcClient)
            return try await client.logout(request, metadata: metadata, options: options)
        }
    }

    public func getMe(accessToken: String) async throws(AuthError) -> ReaderProfile {
        let metadata = bearerMetadata(accessToken)
        let options = callOptions()

        let response = try await runRPC { grpcClient in
            let client = Reflectionread_V1_MeService.Client(wrapping: grpcClient)
            return try await client.getMe(
                Reflectionread_V1_GetMeRequest(),
                metadata: metadata,
                options: options
            )
        }
        return ProtoMapper.mapProfile(response.profile)
    }

    public func recordAIConsent(accessToken: String, consentVersion: String) async throws(AuthError) -> ReaderProfile {
        let request = Reflectionread_V1_RecordAiConsentRequest.with {
            $0.consentVersion = consentVersion
        }
        let metadata = bearerMetadata(accessToken)
        let options = callOptions()

        let response = try await runRPC { grpcClient in
            let client = Reflectionread_V1_MeService.Client(wrapping: grpcClient)
            return try await client.recordAiConsent(request, metadata: metadata, options: options)
        }
        return ProtoMapper.mapProfile(response.profile)
    }

    public func revokeAIConsent(accessToken: String) async throws(AuthError) -> ReaderProfile {
        let metadata = bearerMetadata(accessToken)
        let options = callOptions()

        let response = try await runRPC { grpcClient in
            let client = Reflectionread_V1_MeService.Client(wrapping: grpcClient)
            return try await client.revokeAiConsent(
                Reflectionread_V1_RevokeAiConsentRequest(),
                metadata: metadata,
                options: options
            )
        }
        return ProtoMapper.mapProfile(response.profile)
    }

    private func bearerMetadata(_ accessToken: String) -> Metadata {
        ["authorization": "Bearer \(accessToken)"]
    }

    private func callOptions() -> CallOptions {
        var options = CallOptions.defaults
        options.timeout = timeout
        return options
    }

    private func runRPC<Result: Sendable>(
        _ body: @Sendable (GRPCClient<HTTP2ClientTransport.TransportServices>) async throws -> Result
    ) async throws(AuthError) -> Result {
        do {
            let transport = try HTTP2ClientTransport.TransportServices(
                target: endpoint.resolvableTarget,
                transportSecurity: endpoint.usesTLS ? .tls : .plaintext
            )
            return try await withGRPCClient(transport: transport) { grpcClient in
                try await body(grpcClient)
            }
        } catch let authError as AuthError {
            throw authError
        } catch let rpcError as RPCError {
            throw GRPCErrorMapper.map(rpcError)
        } catch is CancellationError {
            throw .cancelled
        } catch {
            throw .unavailable("Could not reach the server. Check your connection and try again.")
        }
    }
}
