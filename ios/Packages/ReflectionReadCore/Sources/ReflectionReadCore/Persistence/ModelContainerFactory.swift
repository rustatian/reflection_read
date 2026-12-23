import Foundation
import SwiftData

public enum ModelContainerFactory: Sendable {
    public static var schema: Schema {
        Schema(versionedSchema: ReflectionReadSchemaV7.self)
    }

    public static func makeInMemoryContainer() throws -> ModelContainer {
        let configuration = ModelConfiguration(
            schema: schema,
            isStoredInMemoryOnly: true,
            cloudKitDatabase: .none
        )
        return try ModelContainer(
            for: schema,
            migrationPlan: ReflectionReadMigrationPlan.self,
            configurations: [configuration]
        )
    }

    public static func makePersistentContainer(storeURL: URL? = nil) throws -> ModelContainer {
        let targetURL = try storeURL ?? defaultStoreURL()
        let directory = targetURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: dataProtectionAttributes()
        )

        let configuration = ModelConfiguration(
            schema: schema,
            url: targetURL,
            cloudKitDatabase: .none
        )
        let container = try ModelContainer(
            for: schema,
            migrationPlan: ReflectionReadMigrationPlan.self,
            configurations: [configuration]
        )

        #if os(iOS)
            try? FileManager.default.setAttributes(dataProtectionAttributes(), ofItemAtPath: targetURL.path)
        #endif
        return container
    }

    private static func defaultStoreURL() throws -> URL {
        let appSupport = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        return
            appSupport
            .appending(path: "ReflectionRead", directoryHint: .isDirectory)
            .appending(path: "reflection_read.store", directoryHint: .notDirectory)
    }

    private static func dataProtectionAttributes() -> [FileAttributeKey: Any] {
        #if os(iOS)
            return [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        #else
            return [:]
        #endif
    }
}
