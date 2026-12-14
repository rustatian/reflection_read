import ReflectionReadCore
import SwiftUI

struct SubscriptionAndUsageCardView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let entitlement: EntitlementInfo
    let voiceMinutesUsed: Double
    let voiceMinutesLimit: Int
    let reflectionsUsed: Int
    let reflectionsLimit: Int
    let insightsUsed: Int
    let insightsLimit: Int
    let isSyncPausedForPro: Bool
    let billingCoordinator: BillingCoordinator
    let onManageSubscription: () -> Void
    let onRedeemOfferCode: () -> Void

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)
        let isPro = entitlement.isActivePro(at: Date())
        let isBillingBusy =
            billingCoordinator.isRestoring
            || billingCoordinator.isPurchasing
            || billingCoordinator.isRedeemingOfferCode

        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Subscription & Usage")
                    .font(AppTypography.cardTitle)
                    .foregroundStyle(palette.textPrimary)

                Spacer()

                Text(isPro ? "Pro" : "Free")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(isPro ? palette.onAccent : palette.textPrimary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background {
                        Capsule()
                            .fill(
                                isPro ? AnyShapeStyle(palette.accentGradient) : AnyShapeStyle(palette.surfaceSecondary))
                    }
            }

            if isPro {
                if entitlement.status == .gracePeriod {
                    InlineErrorBannerView(
                        message: "Billing issue. Update your payment method in App Store settings.",
                        style: .error
                    )
                } else if let expiresAt = entitlement.expiresAt {
                    let formattedDate = expiresAt.formatted(.dateTime.month(.abbreviated).day().year())
                    Text(entitlement.willRenew ? "Renews \(formattedDate)" : "Pro access until \(formattedDate)")
                        .font(AppTypography.footnote)
                        .foregroundStyle(palette.textSecondary)
                }
            }

            QuotaUsageRow(
                label: "Voice transcription",
                value: "\(voiceMinutesUsed.formatted(.number.precision(.fractionLength(1)))) / \(voiceMinutesLimit) min"
            )
            QuotaUsageRow(
                label: "Book reflections",
                value: "\(reflectionsUsed) / \(reflectionsLimit)"
            )
            QuotaUsageRow(
                label: "Reading insights",
                value: "\(insightsUsed) / \(insightsLimit)"
            )

            if !isPro && isSyncPausedForPro {
                Text("Cloud sync is paused. Renew Pro to upload pending changes.")
                    .font(AppTypography.footnote)
                    .foregroundStyle(palette.accent)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let billingStatus = billingCoordinator.statusMessage {
                InlineErrorBannerView(message: billingStatus, style: .notice)
            }

            if let billingError = billingCoordinator.errorMessage {
                InlineErrorBannerView(
                    message: billingError,
                    style: .error,
                    onDismiss: { billingCoordinator.clearError() }
                )
            }

            if isPro {
                Button("Manage subscription", action: onManageSubscription)
                    .buttonStyle(SecondaryButtonStyle())

                OfferCodeRedeemButton(
                    isRedeeming: billingCoordinator.isRedeemingOfferCode,
                    isDisabled: isBillingBusy,
                    action: onRedeemOfferCode
                )
            } else {
                Button("Upgrade to Pro") {
                    billingCoordinator.presentPaywall()
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(isBillingBusy)

                let actionsLayout =
                    dynamicTypeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(spacing: 4))
                    : AnyLayout(HStackLayout(spacing: 12))
                actionsLayout {
                    OfferCodeRedeemButton(
                        isRedeeming: billingCoordinator.isRedeemingOfferCode,
                        isDisabled: isBillingBusy,
                        action: onRedeemOfferCode
                    )

                    if !dynamicTypeSize.isAccessibilitySize {
                        Divider()
                            .frame(height: 18)
                            .overlay(palette.border)
                    }

                    Button {
                        Task {
                            await billingCoordinator.restorePurchases()
                        }
                    } label: {
                        if billingCoordinator.isRestoring {
                            ProgressView()
                                .controlSize(.small)
                                .tint(palette.accent)
                                .frame(maxWidth: .infinity, minHeight: 44)
                        } else {
                            Text("Restore purchases")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(palette.accent)
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                    }
                    .contentShape(.rect)
                    .buttonStyle(.plain)
                    .disabled(isBillingBusy)
                    .accessibilityLabel(billingCoordinator.isRestoring ? "Restoring purchases" : "Restore purchases")
                }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .editorialCard(cornerRadius: 20)
    }
}

private struct QuotaUsageRow: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let label: String
    let value: String

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)
        let layout =
            dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
            : AnyLayout(HStackLayout())

        layout {
            Text(label)
                .font(AppTypography.subheadline)
                .foregroundStyle(palette.textSecondary)
            if !dynamicTypeSize.isAccessibilitySize {
                Spacer()
            }
            Text(value)
                .font(.subheadline.weight(.medium).monospacedDigit())
                .foregroundStyle(palette.textPrimary)
        }
    }
}

private struct OfferCodeRedeemButton: View {
    @Environment(\.colorScheme) private var colorScheme

    let isRedeeming: Bool
    let isDisabled: Bool
    let action: () -> Void

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)

        Button(action: action) {
            if isRedeeming {
                ProgressView()
                    .controlSize(.small)
                    .tint(palette.accent)
                    .frame(maxWidth: .infinity, minHeight: 44)
            } else {
                Text("Redeem offer code")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(palette.accent)
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
        }
        .contentShape(.rect)
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .accessibilityLabel(isRedeeming ? "Redeeming offer code" : "Redeem offer code")
    }
}
