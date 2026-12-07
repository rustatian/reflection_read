import PhotosUI
import ReflectionReadCore
import StoreKit
import SwiftData
import SwiftUI
import UIKit

struct MeShellView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.modelContext) private var modelContext
    @AppStorage("preferOnDeviceSpeech") private var preferOnDeviceSpeech = false

    @Query private var storedProfiles: [LocalReaderProfile]
    @Query private var storedEntitlements: [LocalEntitlement]

    let profile: ReaderProfile
    let sessionStore: AuthSessionStore
    let billingCoordinator: BillingCoordinator
    let vaultCoordinator: VaultCoordinator
    let syncCoordinator: AppSyncCoordinator?
    @Binding var themeMode: AppThemeMode

    @State private var selectedAvatarPhoto: PhotosPickerItem?
    @State private var avatarImage: UIImage?
    @State private var isUploadingAvatar = false
    @State private var showEditProfileSheet = false
    @State private var showAddFocusSkill = false
    @State private var newFocusSkillText = ""
    @State private var showDeleteAccountSheet = false
    @State private var showOfferCodeRedemption = false
    @State private var showManageSubscriptions = false
    @State private var aiConsentEnabled = false
    @State private var speechSupportStatus: SpeechLocaleSupportStatus?
    @State private var speechCheckTrigger = 0
    @State private var vaultICloudSyncEnabled = false
    @State private var showRevokeConsentDialog = false
    @State private var isConfirmingConsentRevoke = false
    @State private var isExportingData = false
    @State private var exportTask: Task<Void, Never>?
    @State private var exportShareItem: ExportShareItem?
    @State private var pendingExportCleanupURL: URL?
    @State private var focusSkillValidationError: String?
    @State private var activeError: AppErrorPresentation?

    private nonisolated static let avatarMaxPixelSize = 288

    private var localProfile: LocalReaderProfile? {
        storedProfiles.first
    }

    private var displayName: String {
        localProfile?.displayName ?? ""
    }

    private var roleHeadline: String? {
        localProfile?.roleHeadline
    }

    private var bio: String? {
        localProfile?.bio
    }

    private var focusSkills: [String] {
        localProfile?.focusSkillNames ?? []
    }

    private var avatarLoadKey: String {
        "\(localProfile?.avatarLocalPath ?? "")|\(localProfile?.avatarBlobID ?? "")"
    }

    private var activeEntitlement: EntitlementInfo {
        storedEntitlements.first?.entitlementInfo ?? profile.entitlement
    }

    private var voiceMinutesUsed: Double {
        localProfile?.voiceMinutesUsed ?? profile.quota.voiceMinutesUsed
    }

    private var voiceMinutesLimit: Int {
        localProfile?.voiceMinutesLimit ?? profile.quota.voiceMinutesLimit
    }

    private var reflectionsUsed: Int {
        localProfile?.reflectionsUsed ?? profile.quota.reflectionsUsed
    }

    private var reflectionsLimit: Int {
        localProfile?.reflectionsLimit ?? profile.quota.reflectionsLimit
    }

    private var insightsUsed: Int {
        localProfile?.insightsUsed ?? profile.quota.insightsUsed
    }

    private var insightsLimit: Int {
        localProfile?.insightsLimit ?? profile.quota.insightsLimit
    }

    private var isVaultUnavailable: Bool {
        if case .unavailable = vaultCoordinator.state {
            return true
        }
        return false
    }

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)

        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    headerBar(palette: palette)
                    avatarAndIdentitySection(palette: palette)
                    aboutMeCard(palette: palette)
                    readingFocusSection(palette: palette)
                    subscriptionCard(palette: palette)
                    appearanceCard(palette: palette)
                    encryptionVaultCard(palette: palette)
                    privacyAndAccountCard(palette: palette)
                    signOutButton(palette: palette)
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 28)
            }
            .scrollIndicators(.hidden)
            .refreshable {
                await syncCoordinator?.syncNow(ignoreBackoff: true)
            }
            .background(palette.canvas.ignoresSafeArea())
            .toolbarVisibility(.hidden, for: .navigationBar)
            .task(id: avatarLoadKey) {
                if let localPath = localProfile?.avatarLocalPath, !localPath.isEmpty {
                    if let cached = BookCoverFileStore.shared.cachedCoverImage(
                        localPath: localPath,
                        remoteURL: nil,
                        maxPixelSize: Self.avatarMaxPixelSize
                    ) {
                        avatarImage = cached
                        return
                    }
                    if let loaded = await BookCoverFileStore.shared.loadOrFetchCoverImage(
                        localPath: localPath,
                        remoteURL: nil,
                        maxPixelSize: Self.avatarMaxPixelSize
                    ) {
                        guard !Task.isCancelled else { return }
                        avatarImage = loaded
                        return
                    }
                }
                guard !Task.isCancelled else { return }
                if let blobID = localProfile?.avatarBlobID,
                   !blobID.isEmpty,
                   let syncCoordinator,
                   let downloaded = try? await syncCoordinator.downloadAvatar(userID: profile.id, blobID: blobID) {
                    let loaded = await BookCoverFileStore.shared.loadOrFetchCoverImage(
                        localPath: downloaded.path,
                        remoteURL: nil,
                        maxPixelSize: Self.avatarMaxPixelSize
                    )
                    guard !Task.isCancelled else { return }
                    avatarImage = loaded
                    return
                }
                guard !Task.isCancelled else { return }
                avatarImage = nil
            }
            .task(id: selectedAvatarPhoto) {
                guard let selectedAvatarPhoto else { return }
                await handlePickedAvatar(selectedAvatarPhoto)
            }
            .task(id: speechCheckTrigger) {
                speechSupportStatus = await AppleSpeechAnalyzerTranscriber.shared.checkSupport(for: .current)
            }
            .sheet(isPresented: $showEditProfileSheet) {
                EditProfileSheetView(
                    displayName: displayName,
                    roleHeadline: roleHeadline,
                    bio: bio,
                    focusSkills: focusSkills
                ) { validated in
                    await saveProfileEdits(validated)
                }
            }
            .sheet(isPresented: $showDeleteAccountSheet) {
                DeleteAccountSheetView(
                    isActivePro: activeEntitlement.isActivePro(at: Date()),
                    isDeleting: sessionStore.isDeletingAccount
                ) {
                    await sessionStore.deleteAccount { () async throws(APIError) in
                        guard let syncCoordinator else { return }
                        try await syncCoordinator.deleteAccount()
                        vaultCoordinator.handleAccountDeleted(userID: profile.id)
                    }
                }
                .interactiveDismissDisabled(sessionStore.isDeletingAccount)
            }
            .offerCodeRedemption(options: [], isPresented: $showOfferCodeRedemption) { result in
                Task {
                    await billingCoordinator.handleOfferCodeRedemption(result)
                }
            }
            .manageSubscriptionsSheet(isPresented: $showManageSubscriptions)
            .onAppear {
                aiConsentEnabled = profile.hasAIConsent
                vaultICloudSyncEnabled = vaultCoordinator.state.isSyncedToICloud
                speechCheckTrigger += 1
            }
            .onDisappear {
                exportTask?.cancel()
                exportTask = nil
                if exportShareItem == nil {
                    cleanupExportFile()
                }
            }
            .onChange(of: profile.hasAIConsent) { _, newValue in
                aiConsentEnabled = newValue
            }
            .onChange(of: vaultCoordinator.state) { _, newState in
                vaultICloudSyncEnabled = newState.isSyncedToICloud
            }
            .onChange(of: vaultICloudSyncEnabled) { _, newValue in
                guard vaultCoordinator.state.isUnlocked,
                      newValue != vaultCoordinator.state.isSyncedToICloud else { return }
                let updated = vaultCoordinator.setICloudKeychainSync(userID: profile.id, enabled: newValue)
                if !updated {
                    vaultICloudSyncEnabled = vaultCoordinator.state.isSyncedToICloud
                }
            }
            .onChange(of: aiConsentEnabled) { _, newValue in
                guard newValue != profile.hasAIConsent else { return }
                if newValue {
                    sessionStore.presentAIConsent()
                } else {
                    showRevokeConsentDialog = true
                }
            }
            .onChange(of: showRevokeConsentDialog) { _, isPresented in
                if !isPresented && !isConfirmingConsentRevoke && !sessionStore.isSavingConsent {
                    aiConsentEnabled = profile.hasAIConsent
                }
            }
            .onChange(of: sessionStore.showAIConsentSheet) { _, isPresented in
                if !isPresented && !sessionStore.isSavingConsent {
                    aiConsentEnabled = profile.hasAIConsent
                }
            }
            .confirmationDialog(
                "Withdraw AI consent?",
                isPresented: $showRevokeConsentDialog,
                titleVisibility: .visible
            ) {
                Button("Withdraw consent", role: .destructive) {
                    isConfirmingConsentRevoke = true
                    Task {
                        await handleRevokeAIConsent()
                    }
                }
                Button("Cancel", role: .cancel) {
                    aiConsentEnabled = profile.hasAIConsent
                }
            } message: {
                Text("Cloud AI voice transcription, book reflections, and reading insights will stop immediately. Your local library and text notes stay available, and you can allow AI again anytime.")
            }
            .sheet(item: $exportShareItem, onDismiss: cleanupExportFile) { item in
                ShareActivitySheet(fileURL: item.fileURL)
            }
            .appErrorAlert($activeError)
        }
    }

    private func headerBar(palette: AppPalette) -> some View {
        HStack {
            Text("My Reader Profile")
                .font(AppTypography.screenTitle)
                .foregroundStyle(palette.textPrimary)

            Spacer()

            Button("Edit profile", systemImage: "square.and.pencil") {
                showEditProfileSheet = true
            }
            .labelStyle(.iconOnly)
            .font(.title3)
            .foregroundStyle(palette.textPrimary)
            .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
            .contentShape(.rect)
        }
        .padding(.top, 12)
    }

    private func avatarAndIdentitySection(palette: AppPalette) -> some View {
        let currentInitials = initials(for: displayName)
        let currentAvatarImage = avatarImage
        let uploading = isUploadingAvatar

        return VStack(spacing: 10) {
            PhotosPicker(selection: $selectedAvatarPhoto, matching: .images, photoLibrary: .shared()) {
                ZStack(alignment: .bottomTrailing) {
                    Group {
                        if let currentAvatarImage {
                            Image(uiImage: currentAvatarImage)
                                .resizable()
                                .scaledToFill()
                        } else {
                            Circle()
                                .fill(palette.surfaceSecondary)
                                .overlay {
                                    Text(currentInitials)
                                        .font(AppTypography.sectionTitle)
                                        .foregroundStyle(palette.accent)
                                }
                        }
                    }
                    .frame(width: 96, height: 96)
                    .clipShape(Circle())
                    .overlay {
                        Circle()
                            .stroke(palette.accent, lineWidth: 2)
                    }

                    Group {
                        if uploading {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(palette.onAccent)
                        } else {
                            Image(systemName: "pencil")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(palette.onAccent)
                        }
                    }
                    .frame(width: 28, height: 28)
                    .background(palette.accent, in: Circle())
                    .overlay {
                        Circle().stroke(palette.canvas, lineWidth: 2)
                    }
                }
            }
            .disabled(isUploadingAvatar)
            .accessibilityLabel("Change profile photo")

            Text(displayName)
                .font(AppTypography.sectionTitle)
                .foregroundStyle(palette.textPrimary)

            if let roleHeadline, !roleHeadline.isEmpty {
                Text(roleHeadline)
                    .font(AppTypography.footnote)
                    .foregroundStyle(palette.textSecondary)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
    }

    private func aboutMeCard(palette: AppPalette) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("About me")
                    .font(AppTypography.cardTitle)
                    .foregroundStyle(palette.textPrimary)

                Spacer()

                Button("Edit") {
                    showEditProfileSheet = true
                }
                .font(AppTypography.footnote)
                .foregroundStyle(palette.accent)
                .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                .contentShape(.rect)
                .buttonStyle(.plain)
            }

            if let bio, !bio.isEmpty {
                Text(bio)
                    .font(AppTypography.subheadline)
                    .foregroundStyle(palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Add a short note about what you read and reflect on so AI reflections feel more personal.")
                    .font(AppTypography.subheadline)
                    .foregroundStyle(palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 10)
        .padding(.bottom, 18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .editorialCard(cornerRadius: 20)
    }

    private func readingFocusSection(palette: AppPalette) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("My reading focus")
                .font(AppTypography.cardTitle)
                .foregroundStyle(palette.textPrimary)

            FlowLayout(horizontalSpacing: 8, verticalSpacing: 8) {
                ForEach(focusSkills, id: \.self) { skill in
                    RemovableSkillChipView(title: skill) {
                        Task {
                            await removeFocusSkill(skill)
                        }
                    }
                }

                Button {
                    showAddFocusSkill.toggle()
                } label: {
                    Label("Add", systemImage: "plus")
                        .font(AppTypography.chip)
                        .foregroundStyle(palette.textPrimary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .frame(minHeight: 36)
                        .background {
                            Capsule()
                                .fill(palette.surface)
                                .stroke(palette.border, lineWidth: 1)
                        }
                        .frame(minHeight: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }

            if showAddFocusSkill {
                HStack(spacing: 8) {
                    TextField("Leadership, Psychology, Habits...", text: $newFocusSkillText)
                        .font(AppTypography.subheadline)
                        .foregroundStyle(palette.textPrimary)
                        .accessibilityLabel("New reading focus skill")
                        .submitLabel(.done)
                        .onSubmit {
                            Task {
                                await addInlineFocusSkill()
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .editorialCard(cornerRadius: 12)

                    Button("Add") {
                        Task {
                            await addInlineFocusSkill()
                        }
                    }
                    .font(.system(.subheadline, design: .default, weight: .semibold))
                    .foregroundStyle(palette.onAccent)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 44)
                    .background(palette.accentGradient, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .buttonStyle(.plain)
                }

                if let focusSkillValidationError {
                    InlineErrorBannerView(
                        message: focusSkillValidationError,
                        style: .error,
                        onDismiss: { self.focusSkillValidationError = nil }
                    )
                }
            }
        }
    }

    private func subscriptionCard(palette: AppPalette) -> some View {
        let isPro = activeEntitlement.isActivePro(at: Date())

        return VStack(alignment: .leading, spacing: 12) {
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
                            .fill(isPro ? AnyShapeStyle(palette.accentGradient) : AnyShapeStyle(palette.surfaceSecondary))
                    }
            }

            if isPro {
                if activeEntitlement.status == .gracePeriod {
                    InlineErrorBannerView(
                        message: "Billing issue. Update your payment method in App Store settings.",
                        style: .error
                    )
                } else if let expiresAt = activeEntitlement.expiresAt {
                    let formattedDate = expiresAt.formatted(.dateTime.month(.abbreviated).day().year())
                    Text(activeEntitlement.willRenew ? "Renews \(formattedDate)" : "Pro access until \(formattedDate)")
                        .font(AppTypography.footnote)
                        .foregroundStyle(palette.textSecondary)
                }
            }

            let usageRowLayout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
                : AnyLayout(HStackLayout())

            usageRowLayout {
                Text("Voice transcription")
                    .font(AppTypography.subheadline)
                    .foregroundStyle(palette.textSecondary)
                if !dynamicTypeSize.isAccessibilitySize {
                    Spacer()
                }
                Text("\(voiceMinutesUsed.formatted(.number.precision(.fractionLength(1)))) / \(voiceMinutesLimit) min")
                    .font(.subheadline.weight(.medium).monospacedDigit())
                    .foregroundStyle(palette.textPrimary)
            }

            usageRowLayout {
                Text("Book reflections")
                    .font(AppTypography.subheadline)
                    .foregroundStyle(palette.textSecondary)
                if !dynamicTypeSize.isAccessibilitySize {
                    Spacer()
                }
                Text("\(reflectionsUsed) / \(reflectionsLimit)")
                    .font(.subheadline.weight(.medium).monospacedDigit())
                    .foregroundStyle(palette.textPrimary)
            }

            usageRowLayout {
                Text("Reading insights")
                    .font(AppTypography.subheadline)
                    .foregroundStyle(palette.textSecondary)
                if !dynamicTypeSize.isAccessibilitySize {
                    Spacer()
                }
                Text("\(insightsUsed) / \(insightsLimit)")
                    .font(.subheadline.weight(.medium).monospacedDigit())
                    .foregroundStyle(palette.textPrimary)
            }

            if !isPro && syncCoordinator?.isSyncPausedForPro == true {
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

            let isBillingBusy = billingCoordinator.isRestoring
                || billingCoordinator.isPurchasing
                || billingCoordinator.isRedeemingOfferCode

            if isPro {
                Button("Manage subscription") {
                    showManageSubscriptions = true
                }
                .buttonStyle(SecondaryButtonStyle())

                Button {
                    showOfferCodeRedemption = true
                } label: {
                    if billingCoordinator.isRedeemingOfferCode {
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
                .disabled(isBillingBusy)
                .accessibilityLabel(billingCoordinator.isRedeemingOfferCode ? "Redeeming offer code" : "Redeem offer code")
            } else {
                Button("Upgrade to Pro") {
                    billingCoordinator.presentPaywall()
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(isBillingBusy)

                let billingActionsLayout = dynamicTypeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(spacing: 4))
                    : AnyLayout(HStackLayout(spacing: 12))
                billingActionsLayout {
                    Button {
                        showOfferCodeRedemption = true
                    } label: {
                        if billingCoordinator.isRedeemingOfferCode {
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
                    .disabled(isBillingBusy)
                    .accessibilityLabel(billingCoordinator.isRedeemingOfferCode ? "Redeeming offer code" : "Redeem offer code")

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

    private func appearanceCard(palette: AppPalette) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Appearance")
                .font(AppTypography.cardTitle)
                .foregroundStyle(palette.textPrimary)

            Picker("Appearance", selection: $themeMode) {
                ForEach(AppThemeMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)
        }
        .padding(18)
        .editorialCard(cornerRadius: 20)
    }

    private func encryptionVaultCard(palette: AppPalette) -> some View {
        let isPro = activeEntitlement.isActivePro(at: Date())

        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: vaultCoordinator.state.isUnlocked ? "lock.shield.fill" : "lock.shield")
                    .foregroundStyle(palette.accent)
                    .accessibilityHidden(true)

                Text("Encryption Vault")
                    .font(AppTypography.cardTitle)
                    .foregroundStyle(palette.textPrimary)
            }

            switch vaultCoordinator.state {
            case .unknown:
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(palette.accent)
                    Text("Checking encryption vault status...")
                        .font(AppTypography.footnote)
                        .foregroundStyle(palette.textSecondary)
                }

            case let .unavailable(message):
                InlineErrorBannerView(
                    message: message,
                    style: .error,
                    retryTitle: "Try Again",
                    onRetry: {
                        vaultCoordinator.startRefresh(userID: profile.id, allowAutoPresentUnlock: false)
                    }
                )

            case .needsSetup:
                if isPro {
                    Text("Set up a client-side encryption key so only your devices can decrypt your synced library and voice recordings.")
                        .font(AppTypography.footnote)
                        .foregroundStyle(palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)

                    Button("Set up encryption vault") {
                        vaultCoordinator.presentSheet(.setup)
                    }
                    .buttonStyle(SecondaryButtonStyle())
                } else {
                    Text("Your library stays private on this device. Upgrade to Pro for zero-knowledge E2EE cloud sync and 5 GB encrypted backup across devices.")
                        .font(AppTypography.footnote)
                        .foregroundStyle(palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)

                    Button("Upgrade to Pro") {
                        billingCoordinator.presentPaywall(
                            reason: "Upgrade to Reflection Read Pro to enable end-to-end encrypted cloud sync and 5 GB media backup."
                        )
                    }
                    .buttonStyle(SecondaryButtonStyle())
                }

            case .needsUnlock:
                Text("Your account has an encrypted vault. Enter your Recovery Key to unlock it on this device.")
                    .font(AppTypography.footnote)
                    .foregroundStyle(palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                Button("Unlock with Recovery Key") {
                    vaultCoordinator.presentSheet(.unlock)
                }
                .buttonStyle(PrimaryButtonStyle())

            case let .unlocked(info, _):
                Text(
                    info.map { "Unlocked on this device (Recovery Key v\($0.recoveryKeyVersion))." }
                        ?? "Unlocked on this device."
                )
                .font(AppTypography.footnote)
                .foregroundStyle(palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

                if !isPro {
                    Text("Cloud sync uploads are paused until you renew Pro. Your existing encrypted backup remains readable.")
                        .font(AppTypography.footnote)
                        .foregroundStyle(palette.accent)
                        .fixedSize(horizontal: false, vertical: true)

                    Button("Renew Pro") {
                        billingCoordinator.presentPaywall(
                            reason: "Renew Reflection Read Pro to resume encrypted cloud sync uploads."
                        )
                    }
                    .buttonStyle(SecondaryButtonStyle())
                }

                Toggle(isOn: $vaultICloudSyncEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("iCloud Keychain key sync")
                            .font(AppTypography.subheadline)
                            .foregroundStyle(palette.textPrimary)
                        Text("Syncs your vault key across your Apple devices.")
                            .font(AppTypography.footnote)
                            .foregroundStyle(palette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .tint(palette.accent)

                Divider()
                    .overlay(palette.border)

                Button {
                    if isPro {
                        vaultCoordinator.presentSheet(.rotate)
                    } else {
                        billingCoordinator.presentPaywall(
                            reason: "Renew Reflection Read Pro to rotate your Recovery Key."
                        )
                    }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .foregroundStyle(palette.accent)
                            .accessibilityHidden(true)
                        Text("Rotate Recovery Key")
                            .font(.system(.subheadline, design: .default, weight: .semibold))
                            .foregroundStyle(palette.textPrimary)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.textSecondary)
                            .accessibilityHidden(true)
                    }
                    .frame(minHeight: 44)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }

            if let vaultNotice = vaultCoordinator.noticeMessage {
                InlineErrorBannerView(
                    message: vaultNotice,
                    style: .notice,
                    onDismiss: { vaultCoordinator.clearNotice() }
                )
            }

            if !isVaultUnavailable, let vaultError = vaultCoordinator.errorMessage {
                InlineErrorBannerView(
                    message: vaultError,
                    style: .error,
                    onDismiss: { vaultCoordinator.clearError() }
                )
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .editorialCard(cornerRadius: 20)
    }

    private func privacyAndAccountCard(palette: AppPalette) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Privacy & Data")
                .font(AppTypography.cardTitle)
                .foregroundStyle(palette.textPrimary)

            Toggle(isOn: $aiConsentEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Cloud AI features")
                        .font(AppTypography.subheadline)
                        .foregroundStyle(palette.textPrimary)
                    Text(
                        profile.hasAIConsent
                            ? "Requests go ephemerally to EU Vertex AI without server storage or logging."
                            : "Off. Local-only mode. Your library and text notes remain available."
                    )
                    .font(AppTypography.footnote)
                    .foregroundStyle(palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            .tint(palette.accent)
            .disabled(sessionStore.isSavingConsent)

            Toggle(isOn: $preferOnDeviceSpeech) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Prefer on-device voice transcription")
                        .font(AppTypography.subheadline)
                        .foregroundStyle(palette.textPrimary)
                    Text(
                        speechSupportStatus?.caption
                            ?? "0 MB app download via Apple SpeechAnalyzer for supported device languages."
                    )
                    .font(AppTypography.footnote)
                    .foregroundStyle(palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            .tint(palette.accent)

            if sessionStore.isSavingConsent {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(palette.accent)
                    Text("Updating AI consent...")
                        .font(AppTypography.footnote)
                        .foregroundStyle(palette.textSecondary)
                }
            }

            Divider()
                .overlay(palette.border)

            Button {
                startExportMyData()
            } label: {
                HStack(spacing: 10) {
                    if isExportingData {
                        ProgressView()
                            .controlSize(.small)
                            .tint(palette.accent)
                    } else {
                        Image(systemName: "square.and.arrow.up")
                            .foregroundStyle(palette.accent)
                            .accessibilityHidden(true)
                    }
                    Text(isExportingData ? "Preparing data export..." : "Export my data")
                        .font(.system(.subheadline, design: .default, weight: .semibold))
                        .foregroundStyle(palette.accent)
                    Spacer()
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(isExportingData)

            Link("Privacy Policy", destination: GDPRConsentPolicy.privacyPolicyURL)
                .font(.system(.subheadline, design: .default, weight: .semibold))
                .foregroundStyle(palette.accent)
                .frame(minHeight: 44, alignment: .leading)

            Link("Terms of Use", destination: GDPRConsentPolicy.termsOfUseURL)
                .font(.system(.subheadline, design: .default, weight: .semibold))
                .foregroundStyle(palette.accent)
                .frame(minHeight: 44, alignment: .leading)

            Divider()
                .overlay(palette.border)

            Button("Delete account", role: .destructive) {
                showDeleteAccountSheet = true
            }
            .font(.system(.subheadline, design: .default, weight: .semibold))
            .foregroundStyle(palette.destructive)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(.rect)
            .buttonStyle(.plain)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .editorialCard(cornerRadius: 20)
    }

    private func signOutButton(palette: AppPalette) -> some View {
        Button {
            Task {
                await sessionStore.signOut()
            }
        } label: {
            if sessionStore.isSigningOut {
                ProgressView()
                    .tint(palette.textPrimary)
                    .accessibilityLabel("Signing out")
            } else {
                Text("Sign out")
            }
        }
        .buttonStyle(SecondaryButtonStyle())
        .disabled(sessionStore.isSigningOut)
    }

    private func handlePickedAvatar(_ item: PhotosPickerItem) async {
        activeError = nil
        isUploadingAvatar = true
        defer { isUploadingAvatar = false }

        do {
            guard let rawData = try await item.loadTransferable(type: Data.self) else {
                if !Task.isCancelled {
                    activeError = AppErrorMapper.fromMessage(
                        "Could not load the selected photo. Choose another photo.",
                        context: .updateProfile
                    )
                }
                return
            }
            guard !Task.isCancelled else { return }

            let processed: (jpegData: Data, previewImage: UIImage?)? = await Task.detached(priority: .userInitiated) {
                guard let jpegData = BookCoverFileStore.normalizeCoverJPEG(
                    from: rawData,
                    maxDimension: 512,
                    compressionQuality: 0.85
                ) else {
                    return nil
                }
                let previewImage = BookCoverFileStore.decodeThumbnail(
                    from: jpegData,
                    maxPixelSize: Self.avatarMaxPixelSize
                )
                return (jpegData, previewImage)
            }.value
            guard !Task.isCancelled else { return }
            guard let (jpegData, previewImage) = processed else {
                activeError = AppErrorMapper.fromMessage(
                    "Selected image could not be processed. Choose another photo.",
                    context: .updateProfile
                )
                return
            }

            if let syncCoordinator {
                _ = try await syncCoordinator.uploadAvatar(
                    userID: profile.id,
                    jpegData: jpegData,
                    fallbackProfile: profile
                )
                if let previewImage {
                    avatarImage = previewImage
                }
            } else if let previewImage {
                avatarImage = previewImage
            }
        } catch {
            if !Task.isCancelled, !AppErrorMapper.isCancellation(error) {
                activeError = AppErrorMapper.map(error, context: .updateProfile)
            }
        }
        selectedAvatarPhoto = nil
    }

    private func saveProfileEdits(_ validated: ValidatedProfileForm) async -> String? {
        let mutation = UpdateMeMutation(
            displayName: validated.displayName,
            roleHeadline: validated.roleHeadline.map(PatchValue.set) ?? .clear,
            bio: validated.bio.map(PatchValue.set) ?? .clear,
            focusSkills: validated.focusSkills
        )
        return await applyProfileMutation(mutation)
    }

    private func addInlineFocusSkill() async {
        focusSkillValidationError = nil
        switch ProfileFormValidator.appendFocusSkill(newFocusSkillText, to: focusSkills) {
        case let .success(updated):
            newFocusSkillText = ""
            showAddFocusSkill = false
            if let saveError = await applyProfileMutation(UpdateMeMutation(focusSkills: updated)) {
                activeError = AppErrorMapper.fromMessage(saveError, context: .updateProfile)
            }
        case let .failure(error):
            focusSkillValidationError = error.localizedDescription
        }
    }

    private func removeFocusSkill(_ skill: String) async {
        let updated = focusSkills.filter { $0 != skill }
        if let saveError = await applyProfileMutation(UpdateMeMutation(focusSkills: updated)) {
            activeError = AppErrorMapper.fromMessage(saveError, context: .updateProfile, isRetryable: true)
                .withRetry { await removeFocusSkill(skill) }
        }
    }

    private func applyProfileMutation(_ mutation: UpdateMeMutation) async -> String? {
        if let syncCoordinator {
            do {
                try await syncCoordinator.updateProfile(mutation, userID: profile.id, fallbackProfile: profile)
                return nil
            } catch {
                return AppErrorMapper.message(for: error, context: .updateProfile)
            }
        }

        let target = localProfile ?? {
            let created = LocalReaderProfile(id: profile.id, displayName: "")
            modelContext.insert(created)
            return created
        }()
        if let name = mutation.displayName { target.displayName = name }
        switch mutation.roleHeadline {
        case .unchanged: break
        case let .set(headline): target.roleHeadline = headline
        case .clear: target.roleHeadline = nil
        }
        switch mutation.bio {
        case .unchanged: break
        case let .set(bio): target.bio = bio
        case .clear: target.bio = nil
        }
        if let skills = mutation.focusSkills { target.focusSkillNames = skills }
        target.updatedAt = Date()
        try? modelContext.save()
        return nil
    }

    private func handleRevokeAIConsent() async {
        activeError = nil
        defer { isConfirmingConsentRevoke = false }

        if let updatedProfile = await sessionStore.revokeAIConsent() {
            aiConsentEnabled = updatedProfile.hasAIConsent
            await syncCoordinator?.applyAccountMetadata(updatedProfile)
        } else {
            aiConsentEnabled = profile.hasAIConsent
            if let sessionError = sessionStore.errorMessage {
                sessionStore.clearError()
                activeError = AppErrorMapper.fromMessage(
                    sessionError,
                    context: .updateConsent,
                    isRetryable: true
                )
                .withRetry { await handleRevokeAIConsent() }
            }
        }
    }

    private func startExportMyData() {
        guard !isExportingData, exportTask == nil else { return }
        activeError = nil
        isExportingData = true
        exportTask = Task {
            await handleExportMyData()
        }
    }

    private func handleExportMyData() async {
        defer {
            isExportingData = false
            exportTask = nil
        }

        do {
            try modelContext.save()
            guard !Task.isCancelled, case .signedIn = sessionStore.state else { return }
            cleanupExportFile()
            let container = modelContext.container
            let fileURL = try await DataExportFileWriter.writeTemporaryFile(
                from: container,
                fallbackProfile: profile
            )
            guard !Task.isCancelled, case .signedIn = sessionStore.state else {
                Task.detached(priority: .utility) {
                    DataExportFileWriter.removeTemporaryFile(at: fileURL)
                }
                return
            }
            pendingExportCleanupURL = fileURL
            exportShareItem = ExportShareItem(fileURL: fileURL)
        } catch APIError.cancelled {
            return
        } catch {
            if !Task.isCancelled, !AppErrorMapper.isCancellation(error) {
                activeError = AppErrorMapper.map(error, context: .exportData)
                    .withRetry { startExportMyData() }
            }
        }
    }

    private func cleanupExportFile() {
        guard let urlToRemove = pendingExportCleanupURL else { return }
        pendingExportCleanupURL = nil
        Task.detached(priority: .utility) {
            DataExportFileWriter.removeTemporaryFile(at: urlToRemove)
        }
    }

    private func initials(for name: String) -> String {
        let parts = name.split(separator: " ")
        let letters = parts.prefix(2).compactMap(\.first)
        return letters.isEmpty ? "R" : String(letters).uppercased()
    }
}
