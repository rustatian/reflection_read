import SwiftData

/// SwiftData schema (6.0.0) adding per-book Ask My Notes threads (`LocalAskNoteThread`) and `LocalAskNoteMessage.threadID`.
public enum ReflectionReadSchemaV6: VersionedSchema {
    public static let versionIdentifier = Schema.Version(6, 0, 0)

    public static var models: [any PersistentModel.Type] {
        [
            LocalBook.self,
            LocalSkill.self,
            LocalNote.self,
            LocalQuote.self,
            LocalAskNoteThread.self,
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
