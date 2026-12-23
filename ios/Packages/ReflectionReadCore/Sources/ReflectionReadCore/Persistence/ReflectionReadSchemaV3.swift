import SwiftData

/// SwiftData schema (3.0.0) adding optional derived AI summary storage on LocalNote.
public enum ReflectionReadSchemaV3: VersionedSchema {
    public static let versionIdentifier = Schema.Version(3, 0, 0)

    public static var models: [any PersistentModel.Type] {
        [
            LocalBook.self,
            LocalSkill.self,
            LocalNote.self,
            ReflectionReadSchemaV6.LocalReflection.self,
            ReflectionReadSchemaV6.LocalReflectionAction.self,
            LocalInsightSnapshot.self,
            LocalEntitlement.self,
            LocalReaderProfile.self,
            LocalOutboxEntry.self,
            LocalSyncState.self,
        ]
    }
}
