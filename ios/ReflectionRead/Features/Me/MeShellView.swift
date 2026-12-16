import PhotosUI
import ReflectionReadCore
import StoreKit
import SwiftData
import SwiftUI
import UIKit

struct MeShellView: View {
    @Environment(\.libraryTransfersEnabled) private var transfersEnabled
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
    @State private var avatarLocalFileMissing = false
    @State private var isUploadingAvatar = false
    @State private var showEditProfileSheet = false
    @State private var showAddFocusSkill = false
    @State private var newFocusSkillText = ""
    @State private var showDeleteAccountSheet = false
    @State private var showOfferCodeRedemption = false
    @State private var showManageSubscriptions = false
    @State private var speechSupportStatus: SpeechLocaleSupportStatus?
    @State private var speechCheckTrigger = 0
    @State private var confirmSignOut = false
    @State private var isExportingData = false
    @State private var exportTask: Task<Void, Never>?
    @State private var exportShareItem: ExportShareItem?
    @State private var pendingExportCleanupURL: URL?
    @State private var focusSkillValidationError: String?
    @State private var activeError: AppErrorPresentation?

    private nonisolated static let avatarMaxPixelSize = 288

    private var localProfile: LocalReaderProfile? { storedProfiles.first { $0.id == profile.id } }
    private var displayName: String { localProfile?.displayName ?? "" }
    private var roleHeadline: String? { localProfile?.roleHeadline }
    private var bio: String? { localProfile?.bio }
    private var focusSkills: [String] { localProfile?.focusSkillNames ?? [] }

    struct AvatarLoadKey: Equatable {
        let localPath: String
        let remoteBlobID: String?

        init(localPath: String?, blobID: String?, transfersEnabled: Bool, localFileMissing: Bool = false) {
            let normalizedLocalPath = localPath ?? ""
            let normalizedBlobID = blobID ?? ""
            self.localPath = normalizedLocalPath
            if (normalizedLocalPath.isEmpty || localFileMissing) && transfersEnabled && !normalizedBlobID.isEmpty {
                self.remoteBlobID = normalizedBlobID
            } else {
                self.remoteBlobID = nil
            }
        }
    }

    private var avatarLoadKey: AvatarLoadKey {
        AvatarLoadKey(
            localPath: localProfile?.avatarLocalPath,
            blobID: localProfile?.avatarBlobID,
            transfersEnabled: transfersEnabled,
            localFileMissing: avatarLocalFileMissing
        )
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
            List {
                headerBar(palette: palette)
                    .buttonStyle(.plain)
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)

                VStack(alignment: .leading, spacing: 20) {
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
                }
                .buttonStyle(.plain)
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)

                EncryptionVaultCardView(
                    userID: profile.id,
                    isPro: isPro,
                    vaultCoordinator: vaultCoordinator,
                    billingCoordinator: billingCoordinator,
                    syncCoordinator: syncCoordinator
                )
                .listRowBackground(palette.surface)

                PrivacyAndDataCardView(
                    hasAIConsent: profile.hasAIConsent,
                    isSavingConsent: sessionStore.isSavingConsent,
                    speechSupportStatus: speechSupportStatus,
                    preferOnDeviceSpeech: $preferOnDeviceSpeech,
                    onRequestAIConsent: sessionStore.presentAIConsent,
                    onRevokeAIConsent: { Task { await handleRevokeAIConsent() } }
                )
                .listRowBackground(palette.surface)

                Section {
                    appearanceCard(palette: palette)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                }

                DataAndAccountSectionView(
                    isExportingData: isExportingData,
                    onExport: startExportMyData,
                    onDeleteAccount: { showDeleteAccountSheet = true }
                )
                .listRowBackground(palette.surface)

                Section {
                    signOutButton(palette: palette)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .tint(palette.accent)
            .scrollIndicators(.hidden)
            .refreshable {
                await syncCoordinator?.syncNow(ignoreBackoff: true, refreshAccountIfPaused: true)
            }
            .background(palette.canvas.ignoresSafeArea())
            .toolbarVisibility(.hidden, for: .navigationBar)
            .task(id: avatarLoadKey) {
                let localPath = avatarLoadKey.localPath
                if !localPath.isEmpty {
                    if let loaded = await BookCoverFileStore.shared.loadOrFetchCoverImage(
                        localPath: localPath,
                        remoteURL: nil,
                        maxPixelSize: Self.avatarMaxPixelSize
                    ) {
                        guard !Task.isCancelled else { return }
                        avatarLocalFileMissing = false
                        avatarImage = loaded
                        return
                    }
                    guard !Task.isCancelled else { return }
                    if !avatarLocalFileMissing {
                        avatarLocalFileMissing = true
                        if transfersEnabled && !(localProfile?.avatarBlobID?.isEmpty ?? true) {
                            return
                        }
                    }
                } else if avatarLocalFileMissing {
                    avatarLocalFileMissing = false
                }
                guard !Task.isCancelled else { return }
                if let blobID = avatarLoadKey.remoteBlobID,
                    let syncCoordinator,
                    let downloaded = try? await syncCoordinator.downloadAvatar(userID: profile.id, blobID: blobID)
                {
                    let loaded = await BookCoverFileStore.shared.loadOrFetchCoverImage(
                        localPath: downloaded.path,
                        remoteURL: nil,
                        maxPixelSize: Self.avatarMaxPixelSize
                    )
                    guard !Task.isCancelled else { return }
                    avatarLocalFileMissing = false
                    avatarImage = loaded
                    return
                }
                guard !Task.isCancelled else { return }
                if localProfile?.avatarBlobID?.isEmpty ?? true {
                    avatarImage = nil
                }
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
                speechCheckTrigger += 1
            }
            .onDisappear {
                exportTask?.cancel()
                exportTask = nil
                if exportShareItem == nil {
                    cleanupExportFile()
                }
            }
            .sheet(item: $exportShareItem, onDismiss: cleanupExportFile) { item in
                ShareActivitySheet(fileURL: item.fileURL)
            }
            .appErrorAlert($activeError)
        }
    }

    private func headerBar(palette: AppPalette) -> some View {
        HStack {
            Text("Me")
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
            confirmSignOut = true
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
        .disabled(sessionStore.isSigningOut || vaultCoordinator.isWorking)
        .confirmationDialog("Sign out of Reflection Read?", isPresented: $confirmSignOut, titleVisibility: .visible) {
            Button("Sign out", role: .destructive) {
                Task { await sessionStore.signOut() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "Signing out removes saved data from this iPhone. You will lose changes that have not synced. To restore a synced library, you need iCloud Keychain or your recovery code."
            )
        }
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

        if let updatedProfile = await sessionStore.revokeAIConsent() {
            await syncCoordinator?.applyAccountMetadata(updatedProfile)
        } else {
            guard case .signedIn = sessionStore.state else { return }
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

private struct DataAndAccountSectionView: View {
    let isExportingData: Bool
    let onExport: () -> Void
    let onDeleteAccount: () -> Void

    var body: some View {
        Section("Data and account") {
            Button(action: onExport) {
                if isExportingData {
                    ProgressView("Preparing data export…")
                } else {
                    Label("Export my data", systemImage: "square.and.arrow.up")
                }
            }
            .disabled(isExportingData)
            Link("Privacy Policy", destination: GDPRConsentPolicy.privacyPolicyURL)
            Link("Terms of Use", destination: GDPRConsentPolicy.termsOfUseURL)
            Button("Delete account", role: .destructive, action: onDeleteAccount)
        }
    }
}
