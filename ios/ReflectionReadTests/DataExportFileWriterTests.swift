import Foundation
import ReflectionReadCore
import SwiftData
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

    @Test
    @MainActor
    func backgroundModelContainerExportMatchesSynchronousContextArchive() async throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let context = ModelContext(container)
        let fixedDate = Date(timeIntervalSince1970: 1_796_472_000)

        let baseDir = FileManager.default.temporaryDirectory
            .appending(path: "export-container-test-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let tempAudioURL = baseDir.appending(path: "note-audio.m4a")
        try Data("audio-bytes".utf8).write(to: tempAudioURL)

        context.insert(
            LocalReaderProfile(
                id: "user-bg-1",
                displayName: "Ada",
                roleHeadline: "Reader",
                bio: "Focus on systems",
                focusSkillNames: ["Architecture"],
                aiConsentAt: fixedDate,
                updatedAt: fixedDate
            )
        )
        context.insert(
            LocalEntitlement(
                tier: .pro,
                status: .active,
                expiresAt: fixedDate.addingTimeInterval(86_400),
                willRenew: true,
                updatedAt: fixedDate
            )
        )
        context.insert(LocalSkill(id: "skill-1", name: "Architecture", updatedAt: fixedDate))
        context.insert(
            LocalBook(
                id: "book-1",
                title: "Designing Data-Intensive Applications",
                author: "Martin Kleppmann",
                pageCount: 616,
                currentPage: 200,
                progressPercent: 32,
                status: .reading,
                skillNames: ["Architecture"],
                notesCount: 1,
                createdAt: fixedDate,
                updatedAt: fixedDate
            )
        )
        context.insert(
            LocalNote(
                id: "note-1",
                userBookID: "book-1",
                kind: .voice,
                content: "Replication trade-offs.",
                audioDurationSec: 18,
                audioSizeBytes: 11,
                localAudioPath: tempAudioURL.path,
                transcriptionStatus: .ready,
                createdAt: fixedDate,
                updatedAt: fixedDate
            )
        )
        context.insert(
            LocalQuote(
                id: "quote-1",
                userBookID: "book-1",
                text: "Reliability is continuing to work correctly.",
                location: "ch. 1",
                createdAt: fixedDate,
                updatedAt: fixedDate
            )
        )
        context.insert(
            LocalReflection(
                id: "ref-1",
                userBookID: "book-1",
                version: 1,
                status: .ready,
                whatStayed: "Trade-offs define distributed design.",
                summaryShort: "Trade-offs matter.",
                generatedAt: fixedDate,
                updatedAt: fixedDate
            )
        )
        context.insert(
            LocalReflectionAction(
                id: "act-1",
                userBookID: "book-1",
                reflectionID: "ref-1",
                text: "Review replication guarantees.",
                sortOrder: 0,
                updatedAt: fixedDate
            )
        )
        context.insert(
            LocalInsightSnapshot(
                id: "ins-1",
                period: .year,
                status: .ready,
                keyInsight: "Consistent deep technical reading.",
                generatedAt: fixedDate,
                updatedAt: fixedDate
            )
        )
        try context.save()

        let fallback = ReaderProfile(id: "user-bg-1", updatedAt: fixedDate)
        let syncArchive = try LocalDataExportBuilder.buildArchive(
            from: context,
            fallbackProfile: fallback,
            now: fixedDate
        )

        let fileURL = try await DataExportFileWriter.writeTemporaryFile(
            from: container,
            fallbackProfile: fallback,
            now: fixedDate,
            baseDirectory: baseDir
        )
        #expect(fileURL.lastPathComponent == syncArchive.filename)
        #expect(try Data(contentsOf: fileURL) == syncArchive.jsonData)
    }
}
