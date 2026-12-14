import CryptoKit
import Foundation

public struct RecoveryKey: Sendable, Equatable {
    public static let rawByteCount = 32
    public static let checksumByteCount = 3
    public static let encodedSymbolCount = 56

    private static let crockfordAlphabet: [Character] = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
    private static let checksumPrefix = Data("rr-v1:rk-check|".utf8)

    public let rawData: Data

    public static func generate() -> RecoveryKey {
        let key = SymmetricKey(size: .bits256)
        let bytes = key.withUnsafeBytes { Data($0) }
        return RecoveryKey(uncheckedRawData: bytes)
    }

    public init(rawData: Data) throws(VaultError) {
        guard rawData.count == Self.rawByteCount else {
            throw .invalidKeyLength
        }
        self.rawData = rawData
    }

    public init(parsing input: String) throws(VaultError) {
        var values: [UInt8] = []
        values.reserveCapacity(Self.encodedSymbolCount)

        for scalar in input.uppercased() {
            switch scalar {
            case "-", " ", "\t", "\n", "\r":
                continue
            default:
                let normalized: Character =
                    switch scalar {
                    case "O": "0"
                    case "I", "L": "1"
                    default: scalar
                    }
                guard let index = Self.crockfordAlphabet.firstIndex(of: normalized) else {
                    throw .invalidRecoveryKeyFormat
                }
                values.append(UInt8(index))
            }
        }

        guard values.count == Self.encodedSymbolCount else {
            throw .invalidRecoveryKeyFormat
        }

        var decoded = Data()
        decoded.reserveCapacity(Self.rawByteCount + Self.checksumByteCount)
        var bitBuffer: UInt32 = 0
        var bitCount = 0

        for value in values {
            bitBuffer = (bitBuffer << 5) | UInt32(value)
            bitCount += 5
            while bitCount >= 8 {
                bitCount -= 8
                decoded.append(UInt8((bitBuffer >> bitCount) & 0xFF))
            }
        }

        guard decoded.count == Self.rawByteCount + Self.checksumByteCount else {
            throw .invalidRecoveryKeyFormat
        }

        let candidateRaw = Data(decoded.prefix(Self.rawByteCount))
        let providedChecksum = Data(decoded.suffix(Self.checksumByteCount))
        let expectedChecksum = Self.computeChecksum(for: candidateRaw)

        var diff: UInt8 = 0
        for (lhs, rhs) in zip(providedChecksum, expectedChecksum) {
            diff |= lhs ^ rhs
        }
        guard diff == 0 else {
            throw .invalidRecoveryKeyChecksum
        }

        self.rawData = candidateRaw
    }

    private init(uncheckedRawData: Data) {
        self.rawData = uncheckedRawData
    }

    public var symmetricKey: SymmetricKey {
        SymmetricKey(data: rawData)
    }

    public var formatted: String {
        var payload = Data()
        payload.reserveCapacity(Self.rawByteCount + Self.checksumByteCount)
        payload.append(rawData)
        payload.append(Self.computeChecksum(for: rawData))

        var output = ""
        output.reserveCapacity(Self.encodedSymbolCount + 13)
        var bitBuffer: UInt32 = 0
        var bitCount = 0
        var symbolCount = 0

        for byte in payload {
            bitBuffer = (bitBuffer << 8) | UInt32(byte)
            bitCount += 8
            while bitCount >= 5 {
                bitCount -= 5
                let index = Int((bitBuffer >> bitCount) & 0x1F)
                if symbolCount > 0 && symbolCount % 4 == 0 {
                    output.append("-")
                }
                output.append(Self.crockfordAlphabet[index])
                symbolCount += 1
            }
        }
        return output
    }

    public static func computeChecksum(for rawData: Data) -> Data {
        var hasher = SHA256()
        hasher.update(data: checksumPrefix)
        hasher.update(data: rawData)
        return Data(hasher.finalize().prefix(checksumByteCount))
    }
}
