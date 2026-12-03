import ReflectionReadCore
import Testing

struct OIDCNonceTests {
    struct HashCase: Sendable, CustomTestStringConvertible {
        let name: String
        let input: String
        let expectedHex: String

        var testDescription: String { name }
    }

    struct InvalidLengthCase: Sendable, CustomTestStringConvertible {
        let name: String
        let byteCount: Int

        var testDescription: String { name }
    }

    // Expected digests from NIST FIPS 180-4 SHA-256 test vectors matching backend/internal/auth/oidc.go.
    private static let hashCases: [HashCase] = [
        HashCase(
            name: "empty string SHA-256 vector",
            input: "",
            expectedHex: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        ),
        HashCase(
            name: "abc SHA-256 vector",
            input: "abc",
            expectedHex: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        ),
        HashCase(
            name: "multi-block NIST SHA-256 vector",
            input: "abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq",
            expectedHex: "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"
        ),
    ]

    private static let invalidLengthCases: [InvalidLengthCase] = [
        InvalidLengthCase(name: "zero bytes", byteCount: 0),
        InvalidLengthCase(name: "below minimum 8 bytes", byteCount: 7),
        InvalidLengthCase(name: "above maximum 128 bytes", byteCount: 129),
        InvalidLengthCase(name: "excessive 200 bytes", byteCount: 200),
    ]

    @Test(arguments: hashCases)
    func computesLowercaseHexSHA256(_ testCase: HashCase) {
        #expect(OIDCNonce.sha256Hex(of: testCase.input) == testCase.expectedHex)
    }

    @Test
    func generatesValidUniqueNoncesMatchingBackendBounds() throws {
        let first = try OIDCNonce.generate()
        let second = try OIDCNonce.generate()

        // Backend accepts nonces with 8..256 Unicode scalars (backend/internal/auth/connect.go).
        #expect(first.rawValue.count >= 8)
        #expect(first.rawValue.count <= 256)
        #expect(first.sha256Hex.count == 64)
        #expect(first.sha256Hex == OIDCNonce.sha256Hex(of: first.rawValue))
        #expect(first.sha256Hex == first.sha256Hex.lowercased())
        #expect(first.rawValue != second.rawValue)
    }

    @Test(arguments: invalidLengthCases)
    func rejectsOutOfBoundsByteCount(_ testCase: InvalidLengthCase) {
        let error = #expect(throws: AuthError.self) {
            _ = try OIDCNonce.generate(byteCount: testCase.byteCount)
        }
        #expect(error == .invalidNonce)
    }
}
