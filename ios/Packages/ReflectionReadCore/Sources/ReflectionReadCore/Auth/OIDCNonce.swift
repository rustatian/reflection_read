import CryptoKit
import Foundation
import Security

public struct OIDCNonce: Sendable, Equatable {
    public let rawValue: String
    public let sha256Hex: String

    public init(rawValue: String, sha256Hex: String) {
        self.rawValue = rawValue
        self.sha256Hex = sha256Hex
    }

    public static func generate(byteCount: Int = 32) throws(AuthError) -> OIDCNonce {
        // Backend enforces nonce length between 8 and 256 characters (backend/internal/auth/connect.go).
        guard (8...128).contains(byteCount) else {
            throw .invalidNonce
        }

        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        guard status == errSecSuccess else {
            throw .invalidNonce
        }

        let rawValue = Data(bytes)
            .base64EncodedString()
            .replacing("+", with: "-")
            .replacing("/", with: "_")
            .replacing("=", with: "")

        return OIDCNonce(rawValue: rawValue, sha256Hex: sha256Hex(of: rawValue))
    }

    public static func sha256Hex(of rawNonce: String) -> String {
        let digest = SHA256.hash(data: Data(rawNonce.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
