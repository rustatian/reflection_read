import Foundation
import GRPCNIOTransportCore

public struct APIEndpoint: Sendable, Equatable {
    public let host: String
    public let port: Int
    public let usesTLS: Bool

    public init(host: String, port: Int, usesTLS: Bool) {
        self.host = host
        self.port = port
        self.usesTLS = usesTLS
    }

    public init(urlString: String) throws(AuthError) {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard
            !trimmed.isEmpty,
            let components = URLComponents(string: trimmed),
            let scheme = components.scheme?.lowercased(),
            scheme == "https" || scheme == "http",
            let host = components.host,
            !host.isEmpty
        else {
            throw .invalidEndpoint
        }

        let usesTLS = scheme == "https"
        let resolvedPort: Int
        if let port = components.port {
            guard (1...65_535).contains(port) else {
                throw .invalidEndpoint
            }
            resolvedPort = port
        } else {
            resolvedPort = usesTLS ? 443 : 80
        }

        self.host = host
        self.port = resolvedPort
        self.usesTLS = usesTLS
    }

    public var resolvableTarget: any ResolvableTarget {
        ResolvableTargets.DNS(host: host, port: port)
    }
}
