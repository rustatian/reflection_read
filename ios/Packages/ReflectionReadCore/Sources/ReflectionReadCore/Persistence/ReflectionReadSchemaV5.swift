import SwiftData

/// SwiftData schema (5.0.0) adding persisted Ask My Notes chat messages (`LocalAskNoteMessage`).
public enum ReflectionReadSchemaV5: VersionedSchema {
    public static let versionIdentifier = Schema.Version(5, 0, 0)

    public static var models: [any PersistentModel.Type] {
        [
            LocalBook.self,
            LocalSkill.self,
            LocalNote.self,
            LocalQuote.self,
            LocalAskNoteMessage.self,
            LocalReflection.self,
            LocalReflectionAction.self,
            LocalInsightSnapshot.self,
            LocalEntitlement.self,
            LocalReaderProfile.self,
            LocalOutboxEntry.self,
            LocalSyncState.self,
        ]
    }
}
