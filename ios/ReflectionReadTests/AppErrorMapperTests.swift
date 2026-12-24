import Foundation
import ReflectionReadCore
import Testing
@testable import ReflectionRead

struct AppErrorMapperTests {
    private struct APIMappingCase: Sendable, CustomTestStringConvertible {
        let name: String
        let error: APIError
        let context: AppErrorContext
        let expectedTitle: String
        let expectedMessageFragment: String
        let forbiddenFragment: String?
        let expectedRetryable: Bool
        let expectedOpensPaywall: Bool

        var testDescription: String { name }
    }

    private struct AuthMappingCase: Sendable, CustomTestStringConvertible {
        let name: String
        let error: AuthError
        let context: AppErrorContext
        let expectedTitle: String
        let expectedMessageFragment: String
        let forbiddenFragment: String?
        let expectedRetryable: Bool

        var testDescription: String { name }
    }

    private struct RawMessageCase: Sendable, CustomTestStringConvertible {
        let name: String
        let rawMessage: String
        let context: AppErrorContext
        let expectedMessageFragment: String
        let expectedOpensSettings: Bool

        var testDescription: String { name }
    }

    private static let apiMappingCases: [APIMappingCase] = [
        APIMappingCase(
            name: "raw lowercase ai unavailable maps to reflection HIG copy",
            error: .unavailable("ai service is temporarily unavailable"),
            context: .generateReflection,
            expectedTitle: "Could Not Generate Reflection",
            expectedMessageFragment: "Your notes stay saved on this device",
            forbiddenFragment: "ai service is temporarily unavailable",
            expectedRetryable: true,
            expectedOpensPaywall: false
        ),
        APIMappingCase(
            name: "raw lowercase ai unavailable maps to insight HIG copy",
            error: .unavailable("ai service is temporarily unavailable"),
            context: .generateInsight,
            expectedTitle: "Could Not Refresh Insights",
            expectedMessageFragment: "Your reading totals stay up to date",
            forbiddenFragment: "ai service is temporarily unavailable",
            expectedRetryable: true,
            expectedOpensPaywall: false
        ),
        APIMappingCase(
            name: "monthly reflection quota maps to paywall-capable HIG copy",
            error: .resourceExhausted("monthly ai quota exceeded: monthly reflection quota reached"),
            context: .generateReflection,
            expectedTitle: "Monthly AI Limit Reached",
            expectedMessageFragment: "monthly reflection limit",
            forbiddenFragment: "monthly ai quota exceeded",
            expectedRetryable: false,
            expectedOpensPaywall: true
        ),
        APIMappingCase(
            name: "monthly reflect question quota maps to paywall-capable HIG copy",
            error: .resourceExhausted("monthly ai quota exceeded: monthly reflect question quota reached"),
            context: .generateReflectQuestion,
            expectedTitle: "Monthly AI Limit Reached",
            expectedMessageFragment: "monthly Reflect with me limit",
            forbiddenFragment: "monthly reflect question quota reached",
            expectedRetryable: false,
            expectedOpensPaywall: true
        ),
        APIMappingCase(
            name: "raw lowercase ai unavailable maps to generateReflectQuestion HIG copy",
            error: .unavailable("ai service is temporarily unavailable"),
            context: .generateReflectQuestion,
            expectedTitle: "Could Not Generate Question",
            expectedMessageFragment: "Your notes stay saved on this device",
            forbiddenFragment: "ai service is temporarily unavailable",
            expectedRetryable: true,
            expectedOpensPaywall: false
        ),
        APIMappingCase(
            name: "saveReflectAnswer localStorageFailed uses save fallback copy",
            error: .localStorageFailed("sqlite error"),
            context: .saveReflectAnswer,
            expectedTitle: "Could Not Save Answer",
            expectedMessageFragment: "Could not save your answer on this device",
            forbiddenFragment: "sqlite error",
            expectedRetryable: false,
            expectedOpensPaywall: false
        ),
        APIMappingCase(
            name: "deleteReflectAnswer localStorageFailed uses delete fallback copy",
            error: .localStorageFailed("sqlite error"),
            context: .deleteReflectAnswer,
            expectedTitle: "Could Not Delete Answer",
            expectedMessageFragment: "Could not delete your answer on this device",
            forbiddenFragment: "sqlite error",
            expectedRetryable: false,
            expectedOpensPaywall: false
        ),
        APIMappingCase(
            name: "suggestActionOptions unavailable uses action fallback copy",
            error: .unavailable("ai service is temporarily unavailable"),
            context: .suggestActionOptions,
            expectedTitle: "Could Not Suggest Actions",
            expectedMessageFragment: "still write your own action",
            forbiddenFragment: "ai service is temporarily unavailable",
            expectedRetryable: true,
            expectedOpensPaywall: false
        ),
        APIMappingCase(
            name: "suggestActionOptions localStorageFailed is marked retryable via isLikelyTransient",
            error: .localStorageFailed("sqlite error"),
            context: .suggestActionOptions,
            expectedTitle: "Could Not Suggest Actions",
            expectedMessageFragment: "still write your own action",
            forbiddenFragment: "sqlite error",
            expectedRetryable: true,
            expectedOpensPaywall: false
        ),
        APIMappingCase(
            name: "monthly action suggestion quota maps to paywall-capable HIG copy",
            error: .resourceExhausted("monthly ai quota exceeded: monthly action suggestion quota reached"),
            context: .suggestActionOptions,
            expectedTitle: "Monthly AI Limit Reached",
            expectedMessageFragment: "monthly action suggestion limit",
            forbiddenFragment: "monthly action suggestion quota reached",
            expectedRetryable: false,
            expectedOpensPaywall: true
        ),
        APIMappingCase(
            name: "saveAction localStorageFailed uses save action fallback copy",
            error: .localStorageFailed("sqlite error"),
            context: .saveAction,
            expectedTitle: "Could Not Save Action",
            expectedMessageFragment: "Could not save your action on this device",
            forbiddenFragment: "sqlite error",
            expectedRetryable: false,
            expectedOpensPaywall: false
        ),
        APIMappingCase(
            name: "deleteAction localStorageFailed uses delete action fallback copy",
            error: .localStorageFailed("sqlite error"),
            context: .deleteAction,
            expectedTitle: "Could Not Delete Action",
            expectedMessageFragment: "Could not delete your action on this device",
            forbiddenFragment: "sqlite error",
            expectedRetryable: false,
            expectedOpensPaywall: false
        ),
        APIMappingCase(
            name: "monthly ask book notes quota maps to paywall-capable HIG copy",
            error: .resourceExhausted("monthly ai quota exceeded: monthly note chat quota reached"),
            context: .askBookNotes,
            expectedTitle: "Monthly AI Limit Reached",
            expectedMessageFragment: "monthly Ask My Notes limit",
            forbiddenFragment: "monthly ai quota exceeded",
            expectedRetryable: false,
            expectedOpensPaywall: true
        ),
        APIMappingCase(
            name: "raw lowercase ai unavailable maps to askBookNotes HIG copy",
            error: .unavailable("ai service is temporarily unavailable"),
            context: .askBookNotes,
            expectedTitle: "Could Not Answer Question",
            expectedMessageFragment: "Your notes stay saved on this device",
            forbiddenFragment: "ai service is temporarily unavailable",
            expectedRetryable: true,
            expectedOpensPaywall: false
        ),
        APIMappingCase(
            name: "non-quota rate limit stays retryable without paywall",
            error: .resourceExhausted("rate limit exceeded"),
            context: .generateReflection,
            expectedTitle: "Could Not Generate Reflection",
            expectedMessageFragment: "Too many requests",
            forbiddenFragment: "rate limit exceeded",
            expectedRetryable: true,
            expectedOpensPaywall: false
        ),
        APIMappingCase(
            name: "storage quota exceeded shows storage limit copy without paywall",
            error: .resourceExhausted("storage quota exceeded"),
            context: .playAudio,
            expectedTitle: "Could Not Play Voice Note",
            expectedMessageFragment: "Cloud storage limit reached",
            forbiddenFragment: "monthly",
            expectedRetryable: false,
            expectedOpensPaywall: false
        ),
        APIMappingCase(
            name: "snake_case invalid ai request is hidden from users",
            error: .invalidArgument("invalid ai request: duration_seconds must be between 1 and 300"),
            context: .transcribeVoice,
            expectedTitle: "Could Not Transcribe Voice Note",
            expectedMessageFragment: "Check the entered details",
            forbiddenFragment: "duration_seconds",
            expectedRetryable: false,
            expectedOpensPaywall: false
        ),
        APIMappingCase(
            name: "media transfer failure hides HTTP status code and marks 503 retryable",
            error: .mediaTransferFailed(503),
            context: .playAudio,
            expectedTitle: "Could Not Play Voice Note",
            expectedMessageFragment: "encrypted media file",
            forbiddenFragment: "503",
            expectedRetryable: true,
            expectedOpensPaywall: false
        ),
        APIMappingCase(
            name: "media transfer 403 hides HTTP status code and is not retryable",
            error: .mediaTransferFailed(403),
            context: .playAudio,
            expectedTitle: "Could Not Play Voice Note",
            expectedMessageFragment: "encrypted media file",
            forbiddenFragment: "403",
            expectedRetryable: false,
            expectedOpensPaywall: false
        ),
        APIMappingCase(
            name: "keychain storage failure hides OSStatus code",
            error: .localStorageFailed("Keychain storage failed with status -25300."),
            context: .vault,
            expectedTitle: "Library Sync Unavailable",
            expectedMessageFragment: "Unlock your iPhone",
            forbiddenFragment: "-25300",
            expectedRetryable: false,
            expectedOpensPaywall: false
        ),
        APIMappingCase(
            name: "export localStorageFailed uses export fallback instead of Keychain unlock prompt",
            error: .localStorageFailed("Could not build local data export: NSCocoaErrorDomain error 513"),
            context: .exportData,
            expectedTitle: "Could Not Export Data",
            expectedMessageFragment: "local data export",
            forbiddenFragment: "Unlock your iPhone",
            expectedRetryable: true,
            expectedOpensPaywall: false
        ),
        APIMappingCase(
            name: "vault version conflict phrase maps to readable recovery copy",
            error: .failedPrecondition("recovery key version conflict"),
            context: .vault,
            expectedTitle: "Library Sync Unavailable",
            expectedMessageFragment: "Another device changed your recovery code",
            forbiddenFragment: "recovery key version conflict",
            expectedRetryable: true,
            expectedOpensPaywall: false
        ),
        APIMappingCase(
            name: "user precondition error is not marked retryable",
            error: .failedPrecondition("Add at least one note before generating a reflection."),
            context: .generateReflection,
            expectedTitle: "Could Not Generate Reflection",
            expectedMessageFragment: "Add at least one note",
            forbiddenFragment: nil,
            expectedRetryable: false,
            expectedOpensPaywall: false
        ),
        APIMappingCase(
            name: "pro required opens paywall",
            error: .proRequired("Free accounts include up to 5 books."),
            context: .addBook,
            expectedTitle: "Reflection Read Pro Required",
            expectedMessageFragment: "up to 5 books",
            forbiddenFragment: nil,
            expectedRetryable: false,
            expectedOpensPaywall: true
        ),
    ]

    private static let authMappingCases: [AuthMappingCase] = [
        AuthMappingCase(
            name: "raw auth unavailable maps to sign-in HIG copy",
            error: .unavailable("authentication service is temporarily unavailable"),
            context: .signIn,
            expectedTitle: "Could Not Sign In",
            expectedMessageFragment: "The sign-in service is unavailable right now",
            forbiddenFragment: "authentication service is temporarily unavailable",
            expectedRetryable: true
        ),
        AuthMappingCase(
            name: "specific Apple Sign-In message is preserved",
            error: .unavailable("Sign in with Apple could not be completed."),
            context: .signIn,
            expectedTitle: "Could Not Sign In",
            expectedMessageFragment: "Sign in with Apple could not be completed.",
            forbiddenFragment: nil,
            expectedRetryable: true
        ),
        AuthMappingCase(
            name: "specific Google Sign-In message is preserved",
            error: .unavailable("Google did not return an ID token."),
            context: .signIn,
            expectedTitle: "Could Not Sign In",
            expectedMessageFragment: "Google did not return an ID token.",
            forbiddenFragment: nil,
            expectedRetryable: true
        ),
        AuthMappingCase(
            name: "auth keychain failure hides raw status code",
            error: .keychainFailure(-25308),
            context: .signIn,
            expectedTitle: "Could Not Sign In",
            expectedMessageFragment: "Apple Keychain",
            forbiddenFragment: "-25308",
            expectedRetryable: false
        ),
        AuthMappingCase(
            name: "unauthenticated maps to Session Expired",
            error: .unauthenticated,
            context: .updateConsent,
            expectedTitle: "Session Expired",
            expectedMessageFragment: "Sign in again",
            forbiddenFragment: nil,
            expectedRetryable: false
        ),
    ]

    private static let rawMessageCases: [RawMessageCase] = [
        RawMessageCase(
            name: "microphone permission denial enables Open Settings action",
            rawMessage: "Allow microphone access in Settings to record voice thoughts.",
            context: .recordVoice,
            expectedMessageFragment: "Allow microphone access in Settings",
            expectedOpensSettings: true
        ),
        RawMessageCase(
            name: "regular playback failure does not show Open Settings",
            rawMessage: "Could not resume audio playback.",
            context: .playAudio,
            expectedMessageFragment: "Could not resume audio playback.",
            expectedOpensSettings: false
        ),
        RawMessageCase(
            name: "raw NSError domain text is replaced with clean fallback",
            rawMessage: "The operation could not be completed. (SKErrorDomain error 2.)",
            context: .billing,
            expectedMessageFragment: "Could not connect to the billing service right now",
            expectedOpensSettings: false
        ),
        RawMessageCase(
            name: "raw lowercase backend message falls back cleanly",
            rawMessage: "ai service is temporarily unavailable",
            context: .generateReflection,
            expectedMessageFragment: "The AI service is unavailable right now",
            expectedOpensSettings: false
        ),
    ]

    @Test(arguments: Self.apiMappingCases)
    private func mapsAPIErrorsToHIGPresentations(_ testCase: APIMappingCase) {
        let presentation = AppErrorMapper.map(testCase.error, context: testCase.context)

        #expect(presentation.title == testCase.expectedTitle)
        #expect(presentation.message.localizedStandardContains(testCase.expectedMessageFragment))
        if let forbidden = testCase.forbiddenFragment {
            #expect(presentation.message.localizedStandardContains(forbidden) == false)
        }
        #expect(presentation.isRetryable == testCase.expectedRetryable)
        #expect(presentation.opensPaywall == testCase.expectedOpensPaywall)
    }

    @Test(arguments: Self.authMappingCases)
    private func mapsAuthErrorsToHIGPresentations(_ testCase: AuthMappingCase) {
        let presentation = AppErrorMapper.map(testCase.error, context: testCase.context)

        #expect(presentation.title == testCase.expectedTitle)
        #expect(presentation.message.localizedStandardContains(testCase.expectedMessageFragment))
        if let forbidden = testCase.forbiddenFragment {
            #expect(presentation.message.localizedStandardContains(forbidden) == false)
        }
        #expect(presentation.isRetryable == testCase.expectedRetryable)
    }

    @Test(arguments: Self.rawMessageCases)
    private func mapsRawMessagesAndSettingsAction(_ testCase: RawMessageCase) {
        let presentation = AppErrorMapper.fromMessage(testCase.rawMessage, context: testCase.context)

        #expect(presentation.message.localizedStandardContains(testCase.expectedMessageFragment))
        #expect(presentation.opensSettings == testCase.expectedOpensSettings)
    }

    @Test
    func mapsOfflineAndTimeoutURLErrorsAsRetryable() {
        let offline = AppErrorMapper.map(URLError(.notConnectedToInternet), context: .generateReflection)
        #expect(offline.isRetryable)
        #expect(offline.message.localizedStandardContains("offline"))

        let timedOut = AppErrorMapper.map(URLError(.timedOut), context: .generateInsight)
        #expect(timedOut.isRetryable)
        #expect(timedOut.message.localizedStandardContains("timed out"))
    }

    @Test
    func mapsVaultErrorsWithRetryableKeychainOnly() {
        let keychain = AppErrorMapper.map(VaultError.keychainFailure(-25300), context: .vault)
        #expect(keychain.isRetryable)
        #expect(keychain.message.localizedStandardContains("Keychain"))
        #expect(keychain.message.localizedStandardContains("-25300") == false)

        let typo = AppErrorMapper.map(VaultError.invalidRecoveryKeyChecksum, context: .vault)
        #expect(typo.isRetryable == false)
        #expect(typo.message.localizedStandardContains("typo"))
    }

    @Test
    func identifiesCancellationErrorsAcrossDomains() {
        #expect(AppErrorMapper.isCancellation(CancellationError()))
        #expect(AppErrorMapper.isCancellation(APIError.cancelled))
        #expect(AppErrorMapper.isCancellation(AuthError.cancelled))
        #expect(AppErrorMapper.isCancellation(URLError(.cancelled)))
        #expect(AppErrorMapper.isCancellation(APIError.unavailable("offline")) == false)
    }
}
