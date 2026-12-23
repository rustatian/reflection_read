import Foundation
import Testing

@testable import ReflectionReadCore

struct ReflectionThemeDiffTests {
    @Test func `Note fingerprint is deterministic after trimming whitespace`() {
        let first = ReflectionThemeDiff.noteFingerprint(for: "  First thought.\n")
        let second = ReflectionThemeDiff.noteFingerprint(for: "First thought.")
        let different = ReflectionThemeDiff.noteFingerprint(for: "Second thought.")

        #expect(first.count == 64)
        #expect(first == second)
        #expect(first != different)
    }

    @Test func `Builds incremental themes marking unchanged, edited, partially deleted, and dropped topics`() {
        let fp1 = ReflectionThemeDiff.noteFingerprint(for: "Note one")
        let fp2 = ReflectionThemeDiff.noteFingerprint(for: "Note two")
        let fp3 = ReflectionThemeDiff.noteFingerprint(for: "Note three")
        let fp2Edited = ReflectionThemeDiff.noteFingerprint(for: "Note two updated")
        let fpNew = ReflectionThemeDiff.noteFingerprint(for: "New note four")

        let existingThemes = [
            ReflectionTheme(
                id: "t-unchanged",
                title: "Unchanged",
                headline: "Kept.",
                sourceNoteIDs: ["n1"]
            ),
            ReflectionTheme(
                id: "t-edited",
                title: "Edited",
                headline: "Needs refresh.",
                sourceNoteIDs: ["n2"]
            ),
            ReflectionTheme(
                id: "t-partial-delete",
                title: "Partial delete",
                headline: "One source left.",
                sourceNoteIDs: ["n1", "n3"]
            ),
            ReflectionTheme(
                id: "t-all-deleted",
                title: "All deleted",
                headline: "Removed.",
                sourceNoteIDs: ["n3"]
            ),
        ]

        let savedFingerprints = ["n1": fp1, "n2": fp2, "n3": fp3]
        let currentFingerprints = ["n1": fp1, "n2": fp2Edited, "n4": fpNew]

        let inputs = ReflectionThemeDiff.buildExistingThemes(
            existingThemes: existingThemes,
            savedNoteFingerprints: savedFingerprints,
            currentNoteFingerprints: currentFingerprints
        )

        #expect(inputs.count == 3)
        #expect(inputs[0].id == "t-unchanged")
        #expect(inputs[0].affected == false)
        #expect(inputs[1].id == "t-edited")
        #expect(inputs[1].affected == true)
        #expect(inputs[2].id == "t-partial-delete")
        #expect(inputs[2].affected == true)
    }

    @Test func `Legacy non-structured reflection returns empty existing themes`() {
        let legacy = LocalReflection(
            id: "r-legacy",
            userBookID: "b-1",
            version: 1,
            status: .ready,
            whatStayed: "Legacy prose",
            usesStructuredThemes: false,
            themes: [ReflectionTheme(id: "t1", title: "Ignored", headline: "Ignored", sourceNoteIDs: ["n1"])],
            sourceNoteFingerprints: ["n1": ReflectionThemeDiff.noteFingerprint(for: "Note")]
        )

        let inputs = ReflectionThemeDiff.buildExistingThemes(
            from: legacy,
            currentNoteFingerprints: ["n1": ReflectionThemeDiff.noteFingerprint(for: "Note")]
        )
        #expect(inputs.isEmpty)
        #expect(
            ReflectionThemeDiff.buildExistingThemes(
                from: nil,
                currentNoteFingerprints: ["n1": ReflectionThemeDiff.noteFingerprint(for: "Note")]
            ).isEmpty
        )
    }
}
