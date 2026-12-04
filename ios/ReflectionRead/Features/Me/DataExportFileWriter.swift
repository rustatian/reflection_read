import Foundation
import ReflectionReadCore

enum DataExportFileWriter {
    private static let defaultFilename = "reflection-read-export.json"
    private static let tempDirectoryPrefix = "reflection-read-export-"

    static func sanitizedFilename(_ rawFilename: String) -> String {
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

        let cleaned = baseName
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        guard !cleaned.isEmpty else { return defaultFilename }

        if cleaned.lowercased().hasSuffix(".json") {
            return cleaned
        }
        return cleaned + ".json"
    }

    static func writeTemporaryFile(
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

    static func removeTemporaryFile(at fileURL: URL) {
        let exportDirectory = fileURL.deletingLastPathComponent()
        if exportDirectory.lastPathComponent.hasPrefix(tempDirectoryPrefix) {
            try? FileManager.default.removeItem(at: exportDirectory)
        } else {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    static func wipeAllTemporaryExports(in baseDirectory: URL = FileManager.default.temporaryDirectory) {
        let fileManager = FileManager.default
        guard let entries = try? fileManager.contentsOfDirectory(
            at: baseDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsSubdirectoryDescendants]
        ) else {
            return
        }
        for url in entries where url.lastPathComponent.hasPrefix(tempDirectoryPrefix) {
            try? fileManager.removeItem(at: url)
        }
    }
}
