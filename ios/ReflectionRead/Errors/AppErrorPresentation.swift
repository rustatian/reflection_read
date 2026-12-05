import Foundation

struct AppErrorPresentation: Equatable, Sendable {
    let id: UUID
    let title: String
    let message: String
    let isRetryable: Bool
    let opensSettings: Bool
    let opensPaywall: Bool
    let retryTitle: String
    let retryAction: (@MainActor @Sendable () async -> Void)?

    init(
        id: UUID = UUID(),
        title: String,
        message: String,
        isRetryable: Bool = false,
        opensSettings: Bool = false,
        opensPaywall: Bool = false,
        retryTitle: String = "Try Again",
        retryAction: (@MainActor @Sendable () async -> Void)? = nil
    ) {
        self.id = id
        self.title = title
        self.message = message
        self.isRetryable = isRetryable
        self.opensSettings = opensSettings
        self.opensPaywall = opensPaywall
        self.retryTitle = retryTitle
        self.retryAction = retryAction
    }

    func withRetry(_ action: (@MainActor @Sendable () async -> Void)?) -> AppErrorPresentation {
        AppErrorPresentation(
            id: id,
            title: title,
            message: message,
            isRetryable: isRetryable,
            opensSettings: opensSettings,
            opensPaywall: opensPaywall,
            retryTitle: retryTitle,
            retryAction: action
        )
    }

    static func == (lhs: AppErrorPresentation, rhs: AppErrorPresentation) -> Bool {
        lhs.id == rhs.id
            && lhs.title == rhs.title
            && lhs.message == rhs.message
            && lhs.isRetryable == rhs.isRetryable
            && lhs.opensSettings == rhs.opensSettings
            && lhs.opensPaywall == rhs.opensPaywall
            && lhs.retryTitle == rhs.retryTitle
    }
}
