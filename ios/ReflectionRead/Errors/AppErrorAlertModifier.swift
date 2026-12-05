import SwiftUI
import UIKit

struct AppErrorAlertModifier: ViewModifier {
    @Environment(\.openURL) private var openURL

    @Binding var presentation: AppErrorPresentation?
    var onUpgrade: ((String?) -> Void)?

    func body(content: Content) -> some View {
        content
            .sensoryFeedback(.error, trigger: presentation?.id) { _, newValue in
                newValue != nil
            }
            .alert(
                presentation?.title ?? "",
                item: $presentation
            ) { item in
                if item.opensSettings {
                    Button("Open Settings") {
                        if let settingsURL = URL(string: UIApplication.openSettingsURLString) {
                            openURL(settingsURL)
                        }
                    }
                    .keyboardShortcut(.defaultAction)

                    Button("Cancel", role: .cancel) {}
                } else if item.opensPaywall, let onUpgrade {
                    Button("View Pro") {
                        onUpgrade(item.message)
                    }
                    .keyboardShortcut(.defaultAction)

                    Button("Cancel", role: .cancel) {}
                } else if item.isRetryable, let retryAction = item.retryAction {
                    Button(item.retryTitle) {
                        Task {
                            await retryAction()
                        }
                    }
                    .keyboardShortcut(.defaultAction)

                    Button("Cancel", role: .cancel) {}
                }
            } message: { item in
                Text(item.message)
            }
    }
}

extension View {
    func appErrorAlert(
        _ presentation: Binding<AppErrorPresentation?>,
        onUpgrade: ((String?) -> Void)? = nil
    ) -> some View {
        modifier(
            AppErrorAlertModifier(
                presentation: presentation,
                onUpgrade: onUpgrade
            )
        )
    }
}
