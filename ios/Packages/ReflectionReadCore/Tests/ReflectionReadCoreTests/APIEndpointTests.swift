import ReflectionReadCore
import Testing

struct APIEndpointTests {
    struct ValidCase: Sendable, CustomTestStringConvertible {
        let name: String
        let urlString: String
        let expectedHost: String
        let expectedPort: Int
        let expectedUsesTLS: Bool

        var testDescription: String { name }
    }

    struct InvalidCase: Sendable, CustomTestStringConvertible {
        let name: String
        let urlString: String

        var testDescription: String { name }
    }

    private static let validCases: [ValidCase] = [
        ValidCase(
            name: "cloud run https defaults to port 443",
            urlString: "https://reflection-read-api-isx25dxi2a-ez.a.run.app",
            expectedHost: "reflection-read-api-isx25dxi2a-ez.a.run.app",
            expectedPort: 443,
            expectedUsesTLS: true
        ),
        ValidCase(
            name: "local http dev endpoint preserves explicit port 8080",
            urlString: "http://127.0.0.1:8080",
            expectedHost: "127.0.0.1",
            expectedPort: 8080,
            expectedUsesTLS: false
        ),
        ValidCase(
            name: "http without port defaults to port 80",
            urlString: "http://localhost",
            expectedHost: "localhost",
            expectedPort: 80,
            expectedUsesTLS: false
        ),
        ValidCase(
            name: "https with custom port and surrounding whitespace",
            urlString: "  https://api.reflectionread.app:8443/  ",
            expectedHost: "api.reflectionread.app",
            expectedPort: 8443,
            expectedUsesTLS: true
        ),
    ]

    private static let invalidCases: [InvalidCase] = [
        InvalidCase(name: "empty string", urlString: ""),
        InvalidCase(name: "whitespace only", urlString: "   "),
        InvalidCase(name: "unsupported ftp scheme", urlString: "ftp://example.com"),
        InvalidCase(name: "missing scheme", urlString: "reflection-read-api.run.app"),
        InvalidCase(name: "missing host", urlString: "https://"),
        InvalidCase(name: "out of range port", urlString: "https://example.com:70000"),
    ]

    @Test(arguments: validCases)
    func parsesValidEndpoint(_ testCase: ValidCase) throws {
        let endpoint = try APIEndpoint(urlString: testCase.urlString)
        #expect(endpoint.host == testCase.expectedHost)
        #expect(endpoint.port == testCase.expectedPort)
        #expect(endpoint.usesTLS == testCase.expectedUsesTLS)
    }

    @Test(arguments: invalidCases)
    func rejectsInvalidEndpoint(_ testCase: InvalidCase) {
        let error = #expect(throws: AuthError.self) {
            _ = try APIEndpoint(urlString: testCase.urlString)
        }
        #expect(error == .invalidEndpoint)
    }
}
