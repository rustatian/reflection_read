import SwiftData

extension SyncEngine {
    public func localProfile(for userID: String) throws -> ReaderProfile? {
        guard !userID.isEmpty, try fetchLibraryProfile()?.id == userID else { return nil }
        // Only a verified server response can establish cloud access and consent.
        return ReaderProfile(id: userID)
    }

    public func prepareLocalStore(for userID: String, allowLegacyOwnership: Bool = false) throws {
        guard !userID.isEmpty else {
            throw AuthError.invalidRequest("The app cannot verify who owns the saved library.")
        }
        if let profile = try fetchLibraryProfile() {
            if profile.id == userID {
                return
            }
            if allowLegacyOwnership && profile.id == "me" {
                profile.id = userID
                try saveContext()
                return
            }
            throw AuthError.invalidRequest("Sign in to the account that owns this library first.")
        }

        guard try allowLegacyOwnership || !hasUnownedContent() else {
            throw AuthError.invalidRequest("The app cannot verify who owns the saved library.")
        }
        try seedInitialProfileIfNeeded(userID: userID, displayName: nil)
    }

    func fetchLibraryProfile(for userID: String? = nil) throws(APIError) -> LocalReaderProfile? {
        var query = FetchDescriptor<LocalReaderProfile>()
        query.fetchLimit = 2
        let profiles: [LocalReaderProfile]
        do {
            profiles = try modelContext.fetch(query)
        } catch {
            throw .localStorageFailed("Could not fetch the saved profile.")
        }
        guard profiles.count <= 1 else {
            throw .failedPrecondition("More than one account is associated with this library.")
        }
        guard let profile = profiles.first else { return nil }
        if let userID, profile.id != userID {
            throw .failedPrecondition("The saved library belongs to another account.")
        }
        return profile
    }

    private func hasUnownedContent() throws -> Bool {
        try modelContext.fetchCount(FetchDescriptor<LocalBook>()) > 0
            || modelContext.fetchCount(FetchDescriptor<LocalNote>()) > 0
            || modelContext.fetchCount(FetchDescriptor<LocalQuote>()) > 0
            || modelContext.fetchCount(FetchDescriptor<LocalAskNoteThread>()) > 0
            || modelContext.fetchCount(FetchDescriptor<LocalAskNoteMessage>()) > 0
            || modelContext.fetchCount(FetchDescriptor<LocalReflection>()) > 0
            || modelContext.fetchCount(FetchDescriptor<LocalReflectionAction>()) > 0
            || modelContext.fetchCount(FetchDescriptor<LocalReflectAnswer>()) > 0
            || modelContext.fetchCount(FetchDescriptor<LocalSkill>()) > 0
            || modelContext.fetchCount(FetchDescriptor<LocalInsightSnapshot>()) > 0
            || modelContext.fetchCount(FetchDescriptor<LocalOutboxEntry>()) > 0
    }
}
