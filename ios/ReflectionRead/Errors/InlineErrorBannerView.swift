import SwiftUI

struct InlineErrorBannerView: View {
    @Environment(\.colorScheme) private var colorScheme

    let message: String
    var style: InlineFeedbackStyle = .error
    var retryTitle: String?
    var onRetry: (() -> Void)?
    var onDismiss: (() -> Void)?

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)
        let isError = style == .error
        let iconName = isError ? "exclamationmark.triangle.fill" : "info.circle.fill"
        let iconColor = isError ? palette.destructive : palette.accent
        let fillColor =
            isError
            ? palette.destructive.opacity(colorScheme == .dark ? 0.16 : 0.08)
            : palette.reflectionAha
        let strokeColor = isError ? palette.destructive.opacity(0.42) : palette.border
        let shape = RoundedRectangle(cornerRadius: 12)

        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: iconName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(iconColor)
                    .padding(.top, 1)
                    .accessibilityHidden(true)

                Text(message)
                    .font(AppTypography.footnote)
                    .foregroundStyle(palette.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityLabel(isError ? "Error: \(message)" : "Notice: \(message)")

                if let onDismiss {
                    Button("Dismiss", systemImage: "xmark", action: onDismiss)
                        .labelStyle(.iconOnly)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.textSecondary)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(.rect)
                        .buttonStyle(.borderless)
                        .padding(.top, -12)
                        .padding(.trailing, -10)
                        .padding(.bottom, -12)
                }
            }

            if let retryTitle, let onRetry {
                Button(retryTitle, action: onRetry)
                    .buttonStyle(SecondaryButtonStyle())
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            shape
                .fill(fillColor)
                .stroke(strokeColor, lineWidth: 1)
        }
        .clipShape(shape)
        .accessibilityElement(children: .contain)
    }
}
