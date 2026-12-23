import SwiftData

/// SwiftData schema (7.0.0) adding structured reflection themes, reflect answers, and action confirmation state.
public enum ReflectionReadSchemaV7: VersionedSchema {
    public static let versionIdentifier = Schema.Version(7, 0, 0)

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
            LocalReflectAnswer.self,
            LocalInsightSnapshot.self,
            LocalEntitlement.self,
            LocalReaderProfile.self,
            LocalOutboxEntry.self,
            LocalSyncState.self,
        ]
    }
}
