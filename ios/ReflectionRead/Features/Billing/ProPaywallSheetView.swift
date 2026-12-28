import ReflectionReadCore
import StoreKit
import SwiftUI

struct ProPaywallSheetView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @Bindable var billingCoordinator: BillingCoordinator
    @State private var showOfferCodeRedemption = false

    private var isBusy: Bool {
        billingCoordinator.isPurchasing
            || billingCoordinator.isRestoring
            || billingCoordinator.isRedeemingOfferCode
    }

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)

        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 15) {
                    headerSection(palette: palette)

                    if let trigger = billingCoordinator.paywallTriggerMessage, !trigger.isEmpty {
                        triggerBanner(trigger, palette: palette)
                    }

                    comparisonCard(palette: palette)

                    planSelectorSection(palette: palette)

                    if !billingCoordinator.plans.isEmpty, let errorMessage = billingCoordinator.errorMessage {
                        InlineErrorBannerView(
                            message: errorMessage,
                            style: .error,
                            onDismiss: { billingCoordinator.clearError() }
                        )
                    }

                    if let statusMessage = billingCoordinator.statusMessage {
                        InlineErrorBannerView(
                            message: statusMessage,
                            style: .notice
                        )
                    }

                    ctaSection(palette: palette)
                    footerDisclosures(palette: palette)
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 24)
            }
            .scrollIndicators(.hidden)
            .background(palette.canvas.ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark") {
                        dismiss()
                    }
                    .labelStyle(.iconOnly)
                    .disabled(isBusy)
                }
            }
            .task {
                await billingCoordinator.loadPlans()
            }
            .offerCodeRedemption(options: [], isPresented: $showOfferCodeRedemption) { result in
                Task {
                    await billingCoordinator.handleOfferCodeRedemption(result)
                }
            }
            .sensoryFeedback(.error, trigger: billingCoordinator.errorMessage) { _, newValue in
                newValue != nil
            }
        }
        .interactiveDismissDisabled(isBusy)
    }

    private func headerSection(palette: AppPalette) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                BrandBookMarkView(size: 28)

                Text("PRO")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(palette.onAccent)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(palette.accentGradient, in: Capsule())
            }

            Text("Unlock Reflection Read Pro")
                .font(AppTypography.screenTitle)
                .foregroundStyle(palette.textPrimary)

            Text(
                "Sync your encrypted library across devices with 5 GB media backup, unlimited books, and generous monthly Cloud AI quotas."
            )
            .font(AppTypography.subheadline)
            .foregroundStyle(palette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func triggerBanner(_ message: String, palette: AppPalette) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "sparkles")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(palette.accent)
                .padding(.top, 2)
                .accessibilityHidden(true)

            Text(message)
                .font(AppTypography.footnote)
                .foregroundStyle(palette.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .editorialCard(cornerRadius: 16, background: palette.reflectionAha)
    }

    private var useStackedComparison: Bool {
        dynamicTypeSize >= .xxLarge
    }

    private func comparisonCard(palette: AppPalette) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if useStackedComparison {
                Text("What is included")
                    .font(AppTypography.cardTitle)
                    .foregroundStyle(palette.textPrimary)
            } else {
                HStack(spacing: 8) {
                    Text("What is included")
                        .font(AppTypography.cardTitle)
                        .foregroundStyle(palette.textPrimary)
                    Spacer()
                    Text("Free")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.textSecondary)
                        .frame(minWidth: 74, alignment: .trailing)
                    Text("Pro")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.accent)
                        .frame(minWidth: 84, alignment: .trailing)
                }
            }

            Divider()
                .overlay(palette.border)

            ForEach(SubscriptionProductCatalog.comparisonRows) { row in
                if useStackedComparison {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(row.feature)
                            .font(AppTypography.subheadline)
                            .foregroundStyle(palette.textPrimary)
                        Text("Free: \(row.freeValue) · Pro: \(row.proValue)")
                            .font(AppTypography.footnote)
                            .foregroundStyle(palette.accent)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .combine)
                } else {
                    HStack(spacing: 8) {
                        Text(row.feature)
                            .font(AppTypography.footnote)
                            .foregroundStyle(palette.textPrimary)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        Text(row.freeValue)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(palette.textSecondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .frame(minWidth: 74, alignment: .trailing)

                        Text(row.proValue)
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(palette.accent)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .frame(minWidth: 84, alignment: .trailing)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .padding(16)
        .editorialCard(cornerRadius: 20)
    }

    private func planSelectorSection(palette: AppPalette) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if billingCoordinator.isLoadingPlans && billingCoordinator.plans.isEmpty {
                HStack(spacing: 10) {
                    ProgressView()
                        .tint(palette.accent)
                    Text("Loading App Store plans...")
                        .font(AppTypography.subheadline)
                        .foregroundStyle(palette.textSecondary)
                }
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(20)
                .editorialCard(cornerRadius: 18)
            } else if billingCoordinator.plans.isEmpty {
                ContentUnavailableView {
                    Label("Could Not Load Plans", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(
                        billingCoordinator.errorMessage
                            ?? "Could not connect to the App Store right now. Check your connection and try again."
                    )
                } actions: {
                    Button("Try Again") {
                        Task {
                            await billingCoordinator.loadPlans(force: true)
                        }
                    }
                    .buttonStyle(SecondaryButtonStyle())
                }
                .padding(.vertical, 8)
                .editorialCard(cornerRadius: 18)
            } else {
                ForEach(billingCoordinator.plans) { plan in
                    let isSelected = billingCoordinator.selectedPlan?.productID == plan.productID
                    Button {
                        billingCoordinator.selectedProductID = plan.productID
                    } label: {
                        planCard(plan: plan, isSelected: isSelected, palette: palette)
                    }
                    .buttonStyle(.plain)
                    .disabled(isBusy)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
        }
    }

    private func planCard(plan: SubscriptionPlan, isSelected: Bool, palette: AppPalette) -> some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                            .foregroundStyle(isSelected ? palette.accent : palette.textSecondary)
                            .accessibilityHidden(true)

                        Text(plan.title)
                            .font(AppTypography.cardTitle)
                            .foregroundStyle(palette.textPrimary)
                    }

                    if let badge = plan.savingsBadgeText {
                        Text(badge)
                            .font(.footnote.weight(.bold))
                            .foregroundStyle(palette.onAccent)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(palette.accentGradient, in: Capsule())
                    }

                    Text("\(plan.localizedPrice) per \(plan.period.unitSuffix)")
                        .font(.system(.headline, design: .serif, weight: .semibold).monospacedDigit())
                        .foregroundStyle(palette.textPrimary)

                    Text(plan.renewalSummary)
                        .font(AppTypography.footnote)
                        .foregroundStyle(palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack(spacing: 12) {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(isSelected ? palette.accent : palette.textSecondary)
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text(plan.title)
                                .font(AppTypography.cardTitle)
                                .foregroundStyle(palette.textPrimary)

                            if let badge = plan.savingsBadgeText {
                                Text(badge)
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(palette.onAccent)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(palette.accentGradient, in: Capsule())
                            }
                        }

                        Text(plan.renewalSummary)
                            .font(AppTypography.footnote)
                            .foregroundStyle(palette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Spacer(minLength: 8)

                    VStack(alignment: .trailing, spacing: 2) {
                        Text(plan.localizedPrice)
                            .font(.system(.headline, design: .serif, weight: .semibold).monospacedDigit())
                            .foregroundStyle(palette.textPrimary)
                        Text("per \(plan.period.unitSuffix)")
                            .font(AppTypography.footnote)
                            .foregroundStyle(palette.textSecondary)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }
            }
        }
        .padding(16)
        .frame(minHeight: 72)
        .background {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(isSelected ? palette.reflectionStay : palette.surface)
                .stroke(isSelected ? palette.accent : palette.border, lineWidth: isSelected ? 2 : 1)
        }
    }

    private func ctaSection(palette: AppPalette) -> some View {
        VStack(spacing: 10) {
            Button {
                Task {
                    await billingCoordinator.purchaseSelectedPlan()
                }
            } label: {
                if billingCoordinator.isPurchasing {
                    ProgressView()
                        .tint(palette.onAccent)
                } else {
                    Text(billingCoordinator.selectedPlan?.ctaTitle ?? "Continue with Pro")
                }
            }
            .buttonStyle(PrimaryButtonStyle())
            .disabled(isBusy || billingCoordinator.selectedPlan == nil)
            .accessibilityLabel(
                billingCoordinator.isPurchasing
                    ? "Completing purchase" : (billingCoordinator.selectedPlan?.ctaTitle ?? "Continue with Pro"))

            if let selected = billingCoordinator.selectedPlan {
                Text("\(selected.renewalSummary). Cancel anytime in App Store settings.")
                    .font(AppTypography.footnote)
                    .foregroundStyle(palette.textSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func footerDisclosures(palette: AppPalette) -> some View {
        let actionStack =
            dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 4))
            : AnyLayout(HStackLayout(spacing: 14))

        return VStack(spacing: 8) {
            actionStack {
                Button {
                    showOfferCodeRedemption = true
                } label: {
                    if billingCoordinator.isRedeemingOfferCode {
                        ProgressView()
                            .controlSize(.small)
                            .tint(palette.accent)
                    } else {
                        Text("Redeem offer code")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(palette.accent)
                    }
                }
                .frame(minHeight: 44)
                .contentShape(.rect)
                .buttonStyle(.plain)
                .disabled(isBusy)
                .accessibilityLabel(
                    billingCoordinator.isRedeemingOfferCode ? "Redeeming offer code" : "Redeem offer code")

                if !dynamicTypeSize.isAccessibilitySize {
                    Text("·")
                        .foregroundStyle(palette.textSecondary)
                        .accessibilityHidden(true)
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
                    } else {
                        Text("Restore purchases")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(palette.accent)
                    }
                }
                .frame(minHeight: 44)
                .contentShape(.rect)
                .buttonStyle(.plain)
                .disabled(isBusy)
                .accessibilityLabel(billingCoordinator.isRestoring ? "Restoring purchases" : "Restore purchases")
            }
            .frame(maxWidth: .infinity)

            actionStack {
                Link("Privacy Policy", destination: GDPRConsentPolicy.privacyPolicyURL)
                    .font(.footnote)
                    .foregroundStyle(palette.textSecondary)
                    .frame(minHeight: 44)

                if !dynamicTypeSize.isAccessibilitySize {
                    Text("·")
                        .foregroundStyle(palette.textSecondary)
                        .accessibilityHidden(true)
                }

                Link("Terms of Use", destination: GDPRConsentPolicy.termsOfUseURL)
                    .font(.footnote)
                    .foregroundStyle(palette.textSecondary)
                    .frame(minHeight: 44)
            }
            .frame(maxWidth: .infinity)

            Text(
                "Subscriptions automatically renew unless canceled at least 24 hours before the end of the current period. Payment is charged to your Apple Account at confirmation of purchase or at the end of any free trial. You can manage or cancel your subscription at any time in App Store Account Settings."
            )
            .font(.caption)
            .foregroundStyle(palette.textSecondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}
