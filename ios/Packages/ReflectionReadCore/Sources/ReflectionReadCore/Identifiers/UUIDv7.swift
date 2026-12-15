import Foundation
import Security
import Synchronization

public enum UUIDv7: Sendable {
    private struct GeneratorState: Sendable {
        var lastTimestampMs: UInt64 = 0
        var sequence: UInt16 = 0
    }

    private static let state = Mutex(GeneratorState())

    public static func generate(now: Date = Date()) -> String {
        let nowMs = UInt64(max(0, Int64((now.timeIntervalSince1970 * 1000.0).rounded(.down))))
        let (timestampMs, seq) = state.withLock { state -> (UInt64, UInt16) in
            if nowMs > state.lastTimestampMs {
                state.lastTimestampMs = nowMs
                state.sequence = UInt16.random(in: 0...0x07FF)
            } else {
                state.sequence &+= 1
                if state.sequence > 0x0FFF {
                    state.lastTimestampMs &+= 1
                    state.sequence = 0
                }
            }
            return (state.lastTimestampMs, state.sequence)
        }

        var bytes = [UInt8](repeating: 0, count: 16)
        bytes[0] = UInt8((timestampMs >> 40) & 0xFF)
        bytes[1] = UInt8((timestampMs >> 32) & 0xFF)
        bytes[2] = UInt8((timestampMs >> 24) & 0xFF)
        bytes[3] = UInt8((timestampMs >> 16) & 0xFF)
        bytes[4] = UInt8((timestampMs >> 8) & 0xFF)
        bytes[5] = UInt8(timestampMs & 0xFF)

        // RFC 9562 Section 5.7: version 7 in high nibble of byte 6, 12-bit monotonic sequence in rand_a.
        bytes[6] = 0x70 | UInt8((seq >> 8) & 0x0F)
        bytes[7] = UInt8(seq & 0xFF)

        var randomTail = [UInt8](repeating: 0, count: 8)
        let status = SecRandomCopyBytes(kSecRandomDefault, randomTail.count, &randomTail)
        if status != errSecSuccess {
            for index in randomTail.indices {
                randomTail[index] = UInt8.random(in: 0...UInt8.max)
            }
        }
        // RFC 9562 variant bits 10xx in byte 8.
        randomTail[0] = (randomTail[0] & 0x3F) | 0x80
        for index in 0..<8 {
            bytes[8 + index] = randomTail[index]
        }

        return formatLowercaseHex(bytes)
    }

    public static func isValid(_ value: String) -> Bool {
        let utf8 = Array(value.utf8)
        guard utf8.count == 36 else { return false }

        let hyphenPositions: Set<Int> = [8, 13, 18, 23]
        var allZero = true
        for index in 0..<36 {
            let byte = utf8[index]
            if hyphenPositions.contains(index) {
                guard byte == 0x2D else { return false }  // '-'
                continue
            }
            let isDigit = byte >= 0x30 && byte <= 0x39  // '0'...'9'
            let isLowerHex = byte >= 0x61 && byte <= 0x66  // 'a'...'f'
            guard isDigit || isLowerHex else { return false }
            if byte != 0x30 {
                allZero = false
            }
        }
        guard !allZero else { return false }

        // Version nibble at character index 14 must be '7'.
        guard utf8[14] == 0x37 else { return false }
        // Variant nibble at character index 19 must be '8', '9', 'a', or 'b'.
        let variant = utf8[19]
        return variant == 0x38 || variant == 0x39 || variant == 0x61 || variant == 0x62
    }

    private static func formatLowercaseHex(_ bytes: [UInt8]) -> String {
        let hexChars = Array("0123456789abcdef".utf8)
        var out: [UInt8] = []
        out.reserveCapacity(36)

        for index in 0..<16 {
            if index == 4 || index == 6 || index == 8 || index == 10 {
                out.append(0x2D)
            }
            let byte = bytes[index]
            out.append(hexChars[Int(byte >> 4)])
            out.append(hexChars[Int(byte & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
    }
}
