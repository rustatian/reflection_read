import SwiftData

public enum ReflectionReadMigrationPlan: SchemaMigrationPlan {
    public static var schemas: [any VersionedSchema.Type] {
        [
            ReflectionReadSchemaV1.self,
            ReflectionReadSchemaV2.self,
        ]
    }

    public static var stages: [MigrationStage] {
        [migrateV1toV2]
    }

    public static let migrateV1toV2 = MigrationStage.lightweight(
        fromVersion: ReflectionReadSchemaV1.self,
        toVersion: ReflectionReadSchemaV2.self
    )
}
