import Foundation
import ReflectionReadCore
import Testing
@testable import ReflectionRead

struct DataExportFileWriterTests {
    struct SanitizeFilenameCase: Sendable, CustomTestStringConvertible {
        let name: String
        let input: String
        let expected: String

        var testDescription: String { name }
    }

    private static let sanitizeCases: [SanitizeFilenameCase] = [
        SanitizeFilenameCase(
            name: "preserves clean dated json filename",
            input: "reflection-read-export-2026-12-04.json",
            expected: "reflection-read-export-2026-12-04.json"
        ),
        SanitizeFilenameCase(
            name: "strips path traversal components",
            input: "../../etc/evil-export.json",
            expected: "evil-export.json"
        ),
        SanitizeFilenameCase(
            name: "falls back when filename is blank",
            input: "   ",
            expected: "reflection-read-export.json"
        ),
        SanitizeFilenameCase(
            name: "appends json extension when missing",
            input: "my-archive",
            expected: "my-archive.json"
        ),
        SanitizeFilenameCase(
            name: "falls back when filename is dot segments",
            input: "..",
            expected: "reflection-read-export.json"
        ),
    ]

    @Test(arguments: sanitizeCases)
    func sanitizesExportFilename(_ tc: SanitizeFilenameCase) {
        #expect(DataExportFileWriter.sanitizedFilename(tc.input) == tc.expected)
    }

    @Test
    func writesProtectedTemporaryFileAndCleansUpDirectory() throws {
        let baseDir = FileManager.default.temporaryDirectory
            .appending(path: "export-writer-test-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let payload = Data(#"{"profile":{"display_name":"Ada"}}"#.utf8)
        let archive = DataExportArchive(
            jsonData: payload,
            filename: "../reflection-read-export-2026-12-04.json",
            exportedAt: Date(timeIntervalSince1970: 1_800_000_000),
            schemaVersion: "2026-12-v1"
        )

        let fileURL = try DataExportFileWriter.writeTemporaryFile(for: archive, baseDirectory: baseDir)
        #expect(fileURL.lastPathComponent == "reflection-read-export-2026-12-04.json")
        #expect(try Data(contentsOf: fileURL) == payload)

        let exportDir = fileURL.deletingLastPathComponent()
        #expect(exportDir.deletingLastPathComponent().standardizedFileURL == baseDir.standardizedFileURL)

        DataExportFileWriter.removeTemporaryFile(at: fileURL)
        #expect(FileManager.default.fileExists(atPath: fileURL.path) == false)
        #expect(FileManager.default.fileExists(atPath: exportDir.path) == false)
    }

    @Test
    func wipeAllTemporaryExportsRemovesOnlyExportDirectories() throws {
        let baseDir = FileManager.default.temporaryDirectory
            .appending(path: "export-wipe-test-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let archive = DataExportArchive(
            jsonData: Data("{}".utf8),
            filename: "reflection-read-export-2026-12-04.json",
            exportedAt: Date(timeIntervalSince1970: 1_800_000_000),
            schemaVersion: "2026-12-v1"
        )
        let firstExport = try DataExportFileWriter.writeTemporaryFile(for: archive, baseDirectory: baseDir)
        let secondExport = try DataExportFileWriter.writeTemporaryFile(for: archive, baseDirectory: baseDir)

        let unrelatedFile = baseDir.appending(path: "keep-me.txt")
        try Data("keep".utf8).write(to: unrelatedFile)

        DataExportFileWriter.wipeAllTemporaryExports(in: baseDir)

        #expect(FileManager.default.fileExists(atPath: firstExport.path) == false)
        #expect(FileManager.default.fileExists(atPath: secondExport.path) == false)
        #expect(FileManager.default.fileExists(atPath: unrelatedFile.path) == true)
    }
}
