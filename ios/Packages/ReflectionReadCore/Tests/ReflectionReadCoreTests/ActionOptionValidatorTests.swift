import Foundation
import Testing
@testable import ReflectionReadCore

struct ActionOptionValidatorTests {
    private struct TextSanitizeCase: Sendable, CustomTestStringConvertible {
        let name: String
        let input: [String]
        let expected: [String]

        var testDescription: String { name }
    }

    private static let optionCases: [TextSanitizeCase] = [
        TextSanitizeCase(
            name: "trims skips blank and deduplicates case insensitively",
            input: ["  ", "Ask first", "ask first", "  Listen  "], expected: ["Ask first", "Listen"]),
        TextSanitizeCase(
            name: "caps returned options at three", input: ["One", "Two", "Three", "Four"],
            expected: ["One", "Two", "Three"]),
        TextSanitizeCase(
            name: "clips option text at 500 Unicode scalars",
            input: ["e\u{0301}" + String(repeating: "a", count: ActionOptionValidator.maxActionScalars)],
            expected: ["e\u{0301}" + String(repeating: "a", count: ActionOptionValidator.maxActionScalars - 2)]
        ),
    ]

    @Test(arguments: Self.optionCases)
    private func sanitizesReturnedOptions(_ testCase: TextSanitizeCase) {
        #expect(ActionOptionValidator.sanitizeReturnedOptions(testCase.input) == testCase.expected)
    }

    @Test
    func sanitizesExistingActionsWith500CapAndDeduplication() {
        var raw: [String] = ["  ", "Keep this", "keep this"]
        for index in 1...510 {
            raw.append("Action \(index)")
        }
        let cleaned = ActionOptionValidator.sanitizeExistingActions(raw)
        #expect(cleaned.count == ActionOptionValidator.maxExistingActionsForDedup)
        #expect(cleaned.first == "Keep this")
        #expect(cleaned.last == "Action 499")
    }

    @Test
    func sanitizesProfileFieldsAndSkillsAndCountsTrimmedScalars() {
        let longName = String(repeating: "n", count: 250)
        let longBio = String(repeating: "b", count: 1_100)
        var skills: [String] = ["   ", String(repeating: "s", count: 70)]
        for index in 1...25 {
            skills.append("Skill \(index)")
        }
        let cleaned = ActionOptionValidator.sanitizeProfile(
            StatelessReaderProfileInput(
                displayName: "  \(longName)  ",
                roleHeadline: "  Lead  ",
                bio: "  \(longBio)  ",
                focusSkills: skills
            )
        )
        #expect(cleaned.displayName.unicodeScalars.count == ActionOptionValidator.maxProfileFieldScalars)
        #expect(cleaned.roleHeadline == "Lead")
        #expect(cleaned.bio.unicodeScalars.count == ActionOptionValidator.maxProfileBioScalars)
        #expect(cleaned.focusSkills.count == ActionOptionValidator.maxFocusSkills)
        #expect(cleaned.focusSkills.first?.unicodeScalars.count == ActionOptionValidator.maxSkillNameScalars)
        #expect(ActionOptionValidator.trimmedScalarCount("  e\u{0301}ą  ") == 3)
    }
}
