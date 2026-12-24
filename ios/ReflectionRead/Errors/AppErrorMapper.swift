import Foundation
import ReflectionReadCore

enum AppErrorMapper {
    static func isCancellation(_ error: any Error) -> Bool {
        if error is CancellationError {
            return true
        }
        if let apiError = error as? APIError, apiError == .cancelled {
            return true
        }
        if let authError = error as? AuthError, authError == .cancelled {
            return true
        }
        if let urlError = error as? URLError, urlError.code == .cancelled {
            return true
        }
        return false
    }

    static func map(_ error: any Error, context: AppErrorContext) -> AppErrorPresentation {
        if let apiError = error as? APIError {
            return mapAPIError(apiError, context: context)
        }
        if let authError = error as? AuthError {
            return mapAuthError(authError, context: context)
        }
        if let vaultError = error as? VaultError {
            let isKeychainError: Bool
            if case .keychainFailure = vaultError {
                isKeychainError = true
            } else {
                isKeychainError = false
            }
            return AppErrorPresentation(
                title: context.defaultTitle,
                message: VaultCoordinator.describeVaultError(vaultError),
                isRetryable: isKeychainError
            )
        }
        if let urlError = error as? URLError {
            return mapURLError(urlError, context: context)
        }

        let clean = sanitizeRawMessage(
            error.localizedDescription,
            fallback: fallbackMessage(for: context),
            context: context
        )
        return AppErrorPresentation(
            title: context.defaultTitle,
            message: clean,
            isRetryable: isLikelyTransient(context: context),
            opensSettings: mentionsSettingsPermission(clean)
        )
    }

    static func message(for error: any Error, context: AppErrorContext) -> String {
        map(error, context: context).message
    }

    static func fromMessage(
        _ rawMessage: String,
        context: AppErrorContext,
        isRetryable: Bool = false,
        opensSettings: Bool? = nil
    ) -> AppErrorPresentation {
        let clean = sanitizeRawMessage(
            rawMessage,
            fallback: fallbackMessage(for: context),
            context: context
        )
        return AppErrorPresentation(
            title: context.defaultTitle,
            message: clean,
            isRetryable: isRetryable,
            opensSettings: opensSettings ?? mentionsSettingsPermission(clean)
        )
    }

    private static func mapAPIError(_ error: APIError, context: AppErrorContext) -> AppErrorPresentation {
        switch error {
        case .unauthenticated:
            return AppErrorPresentation(
                title: "Session Expired",
                message: "Sign in again to continue."
            )

        case .consentRequired:
            return AppErrorPresentation(
                title: "Cloud AI Is Off",
                message: "Turn on Cloud AI in Settings to use cloud transcription, reflections, and insights."
            )

        case let .proRequired(raw):
            let clean = sanitizeRawMessage(
                raw,
                fallback: "Upgrade to Reflection Read Pro to unlock unlimited books and encrypted cloud sync.",
                context: context
            )
            return AppErrorPresentation(
                title: "Reflection Read Pro Required",
                message: clean,
                opensPaywall: true
            )

        case let .resourceExhausted(raw):
            if error.isMonthlyQuotaExceeded {
                return AppErrorPresentation(
                    title: "Monthly AI Limit Reached",
                    message: quotaMessage(for: context),
                    opensPaywall: true
                )
            }
            if error.isStorageQuotaExceeded {
                return AppErrorPresentation(
                    title: context.defaultTitle,
                    message: "Cloud storage limit reached. Delete old recordings or covers to free space."
                )
            }
            return sanitizedPresentation(
                raw,
                fallback: "Too many requests right now. Wait a moment and try again.",
                context: context,
                isRetryable: true
            )

        case .unavailable:
            return AppErrorPresentation(
                title: context.defaultTitle,
                message: unavailableMessage(for: context),
                isRetryable: true
            )

        case .mediaTransferFailed:
            return AppErrorPresentation(
                title: context.defaultTitle,
                message: "Could not transfer the encrypted media file right now. Check your connection and try again.",
                isRetryable: error.isRetryable
            )

        case let .localStorageFailed(raw):
            let isKeychainError =
                raw.localizedStandardContains("keychain")
                || context == .vault
                || context == .signIn
            if isKeychainError {
                return AppErrorPresentation(
                    title: context.defaultTitle,
                    message: "Could not access secure storage on this device. Unlock your iPhone and try again."
                )
            }
            return AppErrorPresentation(
                title: context.defaultTitle,
                message: fallbackMessage(for: context),
                isRetryable: isLikelyTransient(context: context)
            )

        case let .invalidArgument(raw):
            return sanitizedPresentation(
                raw,
                fallback: "Check the entered details and try again.",
                context: context
            )

        case let .notFound(raw):
            return sanitizedPresentation(
                raw,
                fallback: "The requested item could not be found.",
                context: context
            )

        case let .alreadyExists(raw):
            return sanitizedPresentation(
                raw,
                fallback: "This item already exists.",
                context: context
            )

        case let .failedPrecondition(raw):
            return sanitizedPresentation(
                raw,
                fallback: "Refresh and try again.",
                context: context,
                isRetryable: raw.localizedStandardContains("conflict")
            )

        case .cancelled:
            return AppErrorPresentation(
                title: context.defaultTitle,
                message: "The request was cancelled."
            )
        }
    }

    private static func mapAuthError(_ error: AuthError, context: AppErrorContext) -> AppErrorPresentation {
        switch error {
        case .unauthenticated:
            return AppErrorPresentation(
                title: "Session Expired",
                message: "Sign in again to continue."
            )
        case .invalidEndpoint, .invalidNonce, .missingGoogleClientID:
            return AppErrorPresentation(
                title: context.defaultTitle,
                message: "Sign-in is not available in this build right now. Try again later."
            )
        case let .invalidRequest(raw):
            return sanitizedPresentation(
                raw,
                fallback: "Check your account details and try again.",
                context: context
            )
        case let .unavailable(raw):
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let isSpecificSignInMessage =
                trimmed.hasPrefix("Apple ")
                || trimmed.hasPrefix("Sign in with Apple ")
                || trimmed.hasPrefix("Google ")
                || trimmed.hasPrefix("Sign in with Google ")
                || trimmed.hasPrefix("Could not find an active window for Google Sign-In")
            let message = isSpecificSignInMessage ? trimmed : unavailableMessage(for: context)
            return AppErrorPresentation(
                title: context.defaultTitle,
                message: message,
                isRetryable: true
            )
        case .keychainFailure:
            return AppErrorPresentation(
                title: context.defaultTitle,
                message: "Could not access Apple Keychain on this device. Unlock your iPhone and try again."
            )
        case .cancelled:
            return AppErrorPresentation(
                title: context.defaultTitle,
                message: "The request was cancelled."
            )
        }
    }

    private static func mapURLError(_ error: URLError, context: AppErrorContext) -> AppErrorPresentation {
        switch error.code {
        case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed:
            AppErrorPresentation(
                title: context.defaultTitle,
                message: "You appear to be offline. Check your internet connection and try again.",
                isRetryable: true
            )
        case .timedOut:
            AppErrorPresentation(
                title: context.defaultTitle,
                message: "The request timed out. Check your connection and try again.",
                isRetryable: true
            )
        default:
            AppErrorPresentation(
                title: context.defaultTitle,
                message: unavailableMessage(for: context),
                isRetryable: true
            )
        }
    }

    private static func unavailableMessage(for context: AppErrorContext) -> String {
        switch context {
        case .generateReflection:
            "The AI service is unavailable right now. Your notes stay saved on this device. Try again in a moment."
        case .generateReflectQuestion:
            "The AI service is unavailable right now. Your notes stay saved on this device. Try again in a moment."
        case .suggestActionOptions:
            "The AI service is unavailable right now. You can still write your own action."
        case .saveAction:
            "Could not save your action on this device. Try again."
        case .deleteAction:
            "Could not delete your action on this device. Try again."
        case .saveReflectAnswer:
            "Could not save your answer on this device. Try again."
        case .deleteReflectAnswer:
            "Could not delete your answer on this device. Try again."
        case .generateInsight:
            "The AI service is unavailable right now. Your reading totals stay up to date. Try again in a moment."
        case .summarizeNote:
            "The AI service is unavailable right now. Your note stays saved on this device. Try again in a moment."
        case .askBookNotes:
            "The AI service is unavailable right now. Your notes stay saved on this device. Try again in a moment."
        case .transcribeVoice:
            "Transcription is unavailable right now. Your audio stays saved on this device. Tap Retry in a moment."
        case .searchBooks:
            "Book search is unavailable right now. Enter the details manually below, or try again in a moment."
        case .signIn:
            "The sign-in service is unavailable right now. Check your connection and try again."
        case .updateConsent:
            "Could not update your AI preference right now. Check your connection and try again."
        case .billing:
            "Could not connect to the billing service right now. Check your connection and try again."
        case .vault:
            "Library sync is unavailable. Check your connection and try again."
        case .deleteAccount:
            "Could not reach the server to delete your account. Your data was not changed. Try again in a moment."
        default:
            "The server is unavailable right now. Check your connection and try again."
        }
    }

    private static func quotaMessage(for context: AppErrorContext) -> String {
        let limitName =
            switch context {
            case .generateReflection: "reflection"
            case .generateReflectQuestion: "Reflect with me"
            case .suggestActionOptions: "action suggestion"
            case .generateInsight: "insight"
            case .summarizeNote: "note summary"
            case .askBookNotes: "Ask My Notes"
            case .transcribeVoice: "voice transcription"
            default: "AI"
            }
        return "You reached your monthly \(limitName) limit. Upgrade to Pro for higher limits, or try again next month."
    }

    private static func sanitizedPresentation(
        _ raw: String,
        fallback: String,
        context: AppErrorContext,
        isRetryable: Bool = false
    ) -> AppErrorPresentation {
        AppErrorPresentation(
            title: context.defaultTitle,
            message: sanitizeRawMessage(raw, fallback: fallback, context: context),
            isRetryable: isRetryable
        )
    }

    private static func fallbackMessage(for context: AppErrorContext) -> String {
        switch context {
        case .exportData:
            "Could not prepare your local data export file. Try again."
        case .recordVoice:
            "Could not record audio right now. Try again."
        case .playAudio:
            "Could not play this voice note right now. Try again."
        case .updateProfile:
            "Could not save your profile changes right now. Try again."
        default:
            unavailableMessage(for: context)
        }
    }

    private static func isLikelyTransient(context: AppErrorContext) -> Bool {
        switch context {
        case .generateReflection, .generateReflectQuestion, .suggestActionOptions, .generateInsight, .summarizeNote,
            .askBookNotes, .transcribeVoice, .searchBooks, .updateConsent, .billing, .vault, .exportData:
            true
        default:
            false
        }
    }

    private static func mentionsSettingsPermission(_ message: String) -> Bool {
        message.localizedStandardContains("Settings")
            && (message.localizedStandardContains("microphone")
                || message.localizedStandardContains("camera")
                || message.localizedStandardContains("permission")
                || message.localizedStandardContains("access"))
    }

    private static func sanitizeRawMessage(
        _ raw: String,
        fallback: String,
        context: AppErrorContext
    ) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return fallback }

        let lowered = trimmed.lowercased()
        switch lowered {
        case "ai service is temporarily unavailable",
            "consent check is temporarily unavailable",
            "consent check is not configured",
            "profile service is temporarily unavailable",
            "sync service is temporarily unavailable",
            "book catalog service is temporarily unavailable":
            return unavailableMessage(for: context)
        case "vault service is temporarily unavailable":
            return unavailableMessage(for: .vault)
        case "billing service is temporarily unavailable":
            return unavailableMessage(for: .billing)
        case "authentication service is temporarily unavailable":
            return unavailableMessage(for: .signIn)
        case "vault not found":
            return "This account has no synced library yet."
        case "vault already exists":
            return "This account already has a synced library. Check iCloud Keychain or use your recovery code."
        case "recovery key version conflict":
            return "Another device changed your recovery code. Refresh and try again."
        case "user not found":
            return "Your account could not be found. Sign in again to continue."
        default:
            break
        }

        // Reject raw technical backend or system diagnostic strings.
        let technicalMarkers = [
            "invalid ai request",
            "invalid vault input",
            "invalid input:",
            "http status",
            "osstatus",
            "keychain storage failed with status",
        ]
        if technicalMarkers.contains(where: { lowered.contains($0) }) {
            return fallback
        }
        if trimmed.contains(/\b[A-Za-z]+ErrorDomain\b/)
            || trimmed.contains(/\berror -?\d+\b/.ignoresCase())
            || trimmed.contains(/\b[a-z]+_[a-z0-9_]+\b/)
        {
            return fallback
        }

        // Reject unpunctuated lowercase raw gRPC messages.
        if let first = trimmed.first, first.isLowercase {
            return fallback
        }

        return trimmed
    }
}
