import Foundation
import Testing

@testable import ReflectionReadCore

struct ReflectionThemeDiffTests {
    @Test(
        arguments: [
            ("", "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"),
            ("   \n\t ", "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"),
            ("  First thought.\n", "ba5e3da11ee39377179387dfdbcfaab9860a266b682512cf0dbed2d67eb45519"),
            ("First thought.", "ba5e3da11ee39377179387dfdbcfaab9860a266b682512cf0dbed2d67eb45519"),
        ]
    )
    func `Note fingerprint matches SHA-256 hex after trimming whitespace`(content: String, expectedDigest: String) {
        let fingerprint = ReflectionThemeDiff.noteFingerprint(for: content)
        #expect(fingerprint == expectedDigest)
    }

    @Test func `Builds incremental themes forwarding fields and marking affected states`() {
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
                explanation: "Unchanged explanation.",
                sourceNoteIDs: ["n1"]
            ),
            ReflectionTheme(
                id: "t-edited",
                title: "Edited",
                headline: "Needs refresh.",
                explanation: "Edited explanation.",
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
            ReflectionTheme(
                id: "t-missing-saved",
                title: "Missing saved",
                headline: "No prior fingerprint.",
                sourceNoteIDs: ["n4"]
            ),
            ReflectionTheme(
                id: "t-multi-edited",
                title: "Multi edited",
                headline: "One note edited.",
                sourceNoteIDs: ["n1", "n2"]
            ),
            ReflectionTheme(
                id: "t-empty-sources",
                title: "Empty sources",
                headline: "Dropped.",
                sourceNoteIDs: []
            ),
        ]

        let savedFingerprints = ["n1": fp1, "n2": fp2, "n3": fp3]
        let currentFingerprints = [
            "n1": ReflectionThemeDiff.noteFingerprint(for: "  Note one\n"),
            "n2": fp2Edited,
            "n4": fpNew,
        ]

        let inputs = ReflectionThemeDiff.buildExistingThemes(
            existingThemes: existingThemes,
            savedNoteFingerprints: savedFingerprints,
            currentNoteFingerprints: currentFingerprints
        )

        #expect(
            inputs.map(\.id) == ["t-unchanged", "t-edited", "t-partial-delete", "t-missing-saved", "t-multi-edited"]
        )
        #expect(inputs[0].title == "Unchanged")
        #expect(inputs[0].headline == "Kept.")
        #expect(inputs[0].explanation == "Unchanged explanation.")
        #expect(inputs[0].sourceNoteIDs == ["n1"])
        #expect(inputs[0].affected == false)
        #expect(inputs[1].affected == true)
        #expect(inputs[1].explanation == "Edited explanation.")
        #expect(inputs[2].affected == true)
        #expect(inputs[3].affected == true)
        #expect(inputs[4].affected == true)

        #expect(
            ReflectionThemeDiff.buildExistingThemes(
                existingThemes: [],
                savedNoteFingerprints: savedFingerprints,
                currentNoteFingerprints: currentFingerprints
            ).isEmpty
        )
        #expect(
            ReflectionThemeDiff.buildExistingThemes(
                existingThemes: existingThemes,
                savedNoteFingerprints: savedFingerprints,
                currentNoteFingerprints: [:]
            ).isEmpty
        )
    }

    @Test func `Reflection helper checks usesStructuredThemes flag`() {
        let noteFP = ReflectionThemeDiff.noteFingerprint(for: "Note")
        let theme = ReflectionTheme(id: "t1", title: "Focus", headline: "Protect mornings.", sourceNoteIDs: ["n1"])
        let legacy = LocalReflection(
            id: "r-legacy",
            userBookID: "b-1",
            version: 1,
            status: .ready,
            whatStayed: "Legacy prose",
            usesStructuredThemes: false,
            themes: [theme],
            sourceNoteFingerprints: ["n1": noteFP]
        )
        let structured = LocalReflection(
            id: "r-structured",
            userBookID: "b-1",
            version: 2,
            status: .ready,
            usesStructuredThemes: true,
            themes: [theme],
            sourceNoteFingerprints: ["n1": noteFP]
        )

        #expect(ReflectionThemeDiff.buildExistingThemes(from: legacy, currentNoteFingerprints: ["n1": noteFP]).isEmpty)
        #expect(ReflectionThemeDiff.buildExistingThemes(from: nil, currentNoteFingerprints: ["n1": noteFP]).isEmpty)

        let structuredInputs = ReflectionThemeDiff.buildExistingThemes(
            from: structured,
            currentNoteFingerprints: ["n1": noteFP]
        )
        #expect(structuredInputs.count == 1)
        #expect(structuredInputs[0].id == "t1")
        #expect(structuredInputs[0].title == "Focus")
        #expect(structuredInputs[0].headline == "Protect mornings.")
        #expect(structuredInputs[0].sourceNoteIDs == ["n1"])
        #expect(structuredInputs[0].affected == false)
    }
}
