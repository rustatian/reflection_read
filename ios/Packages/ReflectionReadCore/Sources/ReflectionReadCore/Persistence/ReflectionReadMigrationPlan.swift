import SwiftData

public enum ReflectionReadMigrationPlan: SchemaMigrationPlan {
    public static var schemas: [any VersionedSchema.Type] {
        [
            ReflectionReadSchemaV1.self,
            ReflectionReadSchemaV2.self,
            ReflectionReadSchemaV3.self,
            ReflectionReadSchemaV4.self,
            ReflectionReadSchemaV5.self,
            ReflectionReadSchemaV6.self,
            ReflectionReadSchemaV7.self,
        ]
    }

    public static var stages: [MigrationStage] {
        [migrateV1toV2, migrateV2toV3, migrateV3toV4, migrateV4toV5, migrateV5toV6, migrateV6toV7]
    }

    public static let migrateV1toV2 = MigrationStage.lightweight(
        fromVersion: ReflectionReadSchemaV1.self,
        toVersion: ReflectionReadSchemaV2.self
    )

    public static let migrateV2toV3 = MigrationStage.lightweight(
        fromVersion: ReflectionReadSchemaV2.self,
        toVersion: ReflectionReadSchemaV3.self
    )

    public static let migrateV3toV4 = MigrationStage.lightweight(
        fromVersion: ReflectionReadSchemaV3.self,
        toVersion: ReflectionReadSchemaV4.self
    )

    public static let migrateV4toV5 = MigrationStage.lightweight(
        fromVersion: ReflectionReadSchemaV4.self,
        toVersion: ReflectionReadSchemaV5.self
    )

    public static let migrateV5toV6 = MigrationStage.lightweight(
        fromVersion: ReflectionReadSchemaV5.self,
        toVersion: ReflectionReadSchemaV6.self
    )

    public static let migrateV6toV7 = MigrationStage.lightweight(
        fromVersion: ReflectionReadSchemaV6.self,
        toVersion: ReflectionReadSchemaV7.self
    )
}
