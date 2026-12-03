import SwiftData

public enum ReflectionReadMigrationPlan: SchemaMigrationPlan {
    public static var schemas: [any VersionedSchema.Type] {
        [ReflectionReadSchemaV1.self]
    }

    public static var stages: [MigrationStage] {
        []
    }
}
