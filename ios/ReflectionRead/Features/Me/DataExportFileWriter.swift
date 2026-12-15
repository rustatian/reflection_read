import Foundation
import ReflectionReadCore
import SwiftData

enum DataExportFileWriter {
    private static let defaultFilename = "reflection-read-export.json"
    private static let tempDirectoryPrefix = "reflection-read-export-"

    nonisolated static func sanitizedFilename(_ rawFilename: String) -> String {
        let trimmed = rawFilename.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return defaultFilename }

        let components = trimmed.split(whereSeparator: { $0 == "/" || $0 == "\\" })
        guard let lastComponent = components.last else {
            return defaultFilename
        }

        let baseName = String(lastComponent)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !baseName.isEmpty, baseName != ".", baseName != ".." else {
            return defaultFilename
        }

        let cleaned =
            baseName
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        guard !cleaned.isEmpty else { return defaultFilename }

        if cleaned.lowercased().hasSuffix(".json") {
            return cleaned
        }
        return cleaned + ".json"
    }

    nonisolated static func writeTemporaryFile(
        for archive: DataExportArchive,
        baseDirectory: URL = FileManager.default.temporaryDirectory
    ) throws -> URL {
        let exportDirectory = baseDirectory.appending(
            path: "\(tempDirectoryPrefix)\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(at: exportDirectory, withIntermediateDirectories: true)

        let fileURL = exportDirectory.appending(path: sanitizedFilename(archive.filename))
        do {
            try archive.jsonData.write(
                to: fileURL,
                options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
            )
            return fileURL
        } catch {
            try? FileManager.default.removeItem(at: exportDirectory)
            throw error
        }
    }

    nonisolated static func writeTemporaryFile(
        from container: ModelContainer,
        fallbackProfile: ReaderProfile,
        now: Date = Date(),
        baseDirectory: URL = FileManager.default.temporaryDirectory
    ) async throws -> URL {
        let task = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let backgroundContext = ModelContext(container)
            let archive = try LocalDataExportBuilder.buildArchive(
                from: backgroundContext,
                fallbackProfile: fallbackProfile,
                now: now
            )
            try Task.checkCancellation()
            let fileURL = try writeTemporaryFile(for: archive, baseDirectory: baseDirectory)
            if Task.isCancelled {
                removeTemporaryFile(at: fileURL)
                throw CancellationError()
            }
            return fileURL
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    nonisolated static func removeTemporaryFile(at fileURL: URL) {
        let exportDirectory = fileURL.deletingLastPathComponent()
        if exportDirectory.lastPathComponent.hasPrefix(tempDirectoryPrefix) {
            try? FileManager.default.removeItem(at: exportDirectory)
        } else {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    nonisolated static func wipeAllTemporaryExports(in baseDirectory: URL = FileManager.default.temporaryDirectory) {
        let fileManager = FileManager.default
        guard
            let entries = try? fileManager.contentsOfDirectory(
                at: baseDirectory,
                includingPropertiesForKeys: nil,
                options: [.skipsSubdirectoryDescendants]
            )
        else {
            return
        }
        for url in entries where url.lastPathComponent.hasPrefix(tempDirectoryPrefix) {
            try? fileManager.removeItem(at: url)
        }
    }
}
