import Foundation
import Observation
import ReflectionReadCore

@MainActor
@Observable
final class ActionPossibilitiesSession {
    enum LoadState: Equatable, Sendable {
        case loading
        case ready([String])
        case insufficientNotes
        case failed(String)
    }

    let bookID: String
    let bookTitle: String

    private let syncCoordinator: AppSyncCoordinator?
    private let onRequestAIConsent: () -> Void
    private let onUpgradeToPro: (String?) -> Void

    private(set) var loadTrigger = 0
    private(set) var loadState: LoadState = .loading

    init(
        bookID: String,
        bookTitle: String,
        syncCoordinator: AppSyncCoordinator?,
        onRequestAIConsent: @escaping () -> Void,
        onUpgradeToPro: @escaping (String?) -> Void
    ) {
        self.bookID = bookID
        self.bookTitle = bookTitle
        self.syncCoordinator = syncCoordinator
        self.onRequestAIConsent = onRequestAIConsent
        self.onUpgradeToPro = onUpgradeToPro
    }

    func loadOptionsIfNeeded(hasAIConsent: Bool, isReadOnly: Bool) async {
        guard loadState == .loading else { return }
        guard !isReadOnly else {
            loadState = .failed("This library is read-only right now.")
            return
        }
        guard hasAIConsent else {
            onRequestAIConsent()
            return
        }
        guard let syncCoordinator else {
            loadState = .failed(
                AppErrorMapper.message(for: APIError.unavailable("AI unavailable."), context: .suggestActionOptions)
            )
            return
        }

        do {
            let result = try await syncCoordinator.suggestActionOptions(userBookID: bookID)
            guard !Task.isCancelled else { return }
            if result.insufficientNotes || result.options.isEmpty {
                loadState = .insufficientNotes
            } else {
                loadState = .ready(result.options)
            }
        } catch APIError.consentRequired {
            guard !Task.isCancelled else { return }
            onRequestAIConsent()
        } catch {
            guard !Task.isCancelled, !AppErrorMapper.isCancellation(error) else { return }
            if error.isMonthlyQuotaExceeded {
                onUpgradeToPro(AppErrorMapper.message(for: error, context: .suggestActionOptions))
            } else {
                loadState = .failed(AppErrorMapper.message(for: error, context: .suggestActionOptions))
            }
        }
    }

    func retryLoad(hasAIConsent: Bool, isReadOnly: Bool) {
        guard !isReadOnly else { return }
        guard hasAIConsent else {
            onRequestAIConsent()
            return
        }
        loadState = .loading
        loadTrigger &+= 1
    }
}
