import PhotosUI
import ReflectionReadCore
import StoreKit
import SwiftData
import SwiftUI
import UIKit

struct MeShellView: View {
    @Environment(\.colorScheme) private var colorScheme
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

    private var localProfile: LocalReaderProfile? { storedProfiles.first }
    private var displayName: String { localProfile?.displayName ?? "" }
    private var roleHeadline: String? { localProfile?.roleHeadline }
    private var bio: String? { localProfile?.bio }
    private var focusSkills: [String] { localProfile?.focusSkillNames ?? [] }

    private var avatarLoadKey: String {
        "\(localProfile?.avatarLocalPath ?? "")|\(localProfile?.avatarBlobID ?? "")"
    }

    private var activeEntitlement: EntitlementInfo {
        storedEntitlements.first?.entitlementInfo ?? profile.entitlement
    }

    private var voiceMinutesUsed: Double { localProfile?.voiceMinutesUsed ?? profile.quota.voiceMinutesUsed }
    private var voiceMinutesLimit: Int { localProfile?.voiceMinutesLimit ?? profile.quota.voiceMinutesLimit }
    private var reflectionsUsed: Int { localProfile?.reflectionsUsed ?? profile.quota.reflectionsUsed }
    private var reflectionsLimit: Int { localProfile?.reflectionsLimit ?? profile.quota.reflectionsLimit }
    private var insightsUsed: Int { localProfile?.insightsUsed ?? profile.quota.insightsUsed }
    private var insightsLimit: Int { localProfile?.insightsLimit ?? profile.quota.insightsLimit }

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)
        let isPro = activeEntitlement.isActivePro(at: Date())

        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    headerBar(palette: palette)
                    avatarAndIdentitySection(palette: palette)
                    aboutMeCard(palette: palette)
                    readingFocusSection(palette: palette)
                    SubscriptionAndUsageCardView(
                        entitlement: activeEntitlement,
                        voiceMinutesUsed: voiceMinutesUsed,
                        voiceMinutesLimit: voiceMinutesLimit,
                        reflectionsUsed: reflectionsUsed,
                        reflectionsLimit: reflectionsLimit,
                        insightsUsed: insightsUsed,
                        insightsLimit: insightsLimit,
                        isSyncPausedForPro: syncCoordinator?.isSyncPausedForPro == true,
                        billingCoordinator: billingCoordinator,
                        onManageSubscription: { showManageSubscriptions = true },
                        onRedeemOfferCode: { showOfferCodeRedemption = true }
                    )
                    appearanceCard(palette: palette)
                    EncryptionVaultCardView(
                        userID: profile.id,
                        isPro: isPro,
                        vaultCoordinator: vaultCoordinator,
                        billingCoordinator: billingCoordinator,
                        vaultICloudSyncEnabled: $vaultICloudSyncEnabled
                    )
                    PrivacyAndDataCardView(
                        hasAIConsent: profile.hasAIConsent,
                        isSavingConsent: sessionStore.isSavingConsent,
                        speechSupportStatus: speechSupportStatus,
                        isExportingData: isExportingData,
                        aiConsentEnabled: $aiConsentEnabled,
                        preferOnDeviceSpeech: $preferOnDeviceSpeech,
                        onExportData: startExportMyData,
                        onDeleteAccount: { showDeleteAccountSheet = true }
                    )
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
                if let localPath = localProfile?.avatarLocalPath,
                    !localPath.isEmpty,
                    let loaded = await BookCoverFileStore.shared.loadOrFetchCoverImage(
                        localPath: localPath,
                        remoteURL: nil,
                        maxPixelSize: Self.avatarMaxPixelSize
                    )
                {
                    guard !Task.isCancelled else { return }
                    avatarImage = loaded
                    return
                }
                guard !Task.isCancelled else { return }
                if let blobID = localProfile?.avatarBlobID,
                    !blobID.isEmpty,
                    let syncCoordinator,
                    let downloaded = try? await syncCoordinator.downloadAvatar(userID: profile.id, blobID: blobID)
                {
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
                    isActivePro: isPro,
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
                    newValue != vaultCoordinator.state.isSyncedToICloud
                else { return }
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
                Text(
                    "Cloud AI voice transcription, book reflections, and reading insights will stop immediately. Your local library and text notes stay available, and you can allow AI again anytime."
                )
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

            SkillTagsEditorView(
                skills: focusSkills,
                placeholder: "Leadership, Psychology, Habits...",
                textFieldAccessibilityLabel: "New reading focus skill",
                isAdding: $showAddFocusSkill,
                newSkillText: $newFocusSkillText,
                errorMessage: focusSkillValidationError,
                onDismissError: { focusSkillValidationError = nil },
                onToggleAdding: { isAdding in
                    if !isAdding {
                        focusSkillValidationError = nil
                    }
                },
                onRemove: { skill in
                    Task {
                        await removeFocusSkill(skill)
                    }
                },
                onSubmit: {
                    Task {
                        await addInlineFocusSkill()
                    }
                }
            )
        }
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
        defer {
            isUploadingAvatar = false
            selectedAvatarPhoto = nil
        }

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
                guard
                    let jpegData = BookCoverFileStore.normalizeCoverJPEG(
                        from: rawData,
                        maxDimension: 512,
                        compressionQuality: 0.85
                    )
                else {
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

        let target =
            localProfile
            ?? {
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
            guard case .signedIn = sessionStore.state else { return }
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
