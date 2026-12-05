import SwiftData

/// E2EE sync SwiftData schema (2.0.0) adding recordVersion and encrypted blob identifiers.
public enum ReflectionReadSchemaV2: VersionedSchema {
    public static let versionIdentifier = Schema.Version(2, 0, 0)

    public static var models: [any PersistentModel.Type] {
        [
            LocalBook.self,
            LocalSkill.self,
            LocalNote.self,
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
