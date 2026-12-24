import Foundation

public enum ActionOptionValidator {
    public static let maxActionScalars = 500
    public static let actionWarningThreshold = 420
    public static let maxSuggestedOptions = 3
    public static let maxExistingActionsForDedup = 500
    public static let maxProfileFieldScalars = 200
    public static let maxProfileBioScalars = 1_000
    public static let maxFocusSkills = 20
    public static let maxSkillNameScalars = 60

    public static func trimmedScalarCount(_ raw: String) -> Int {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars.count
    }

    public static func sanitizeExistingActions(_ rawActions: [String]) -> [String] {
        sanitizeUniqueTexts(rawActions, maxCount: maxExistingActionsForDedup)
    }

    public static func sanitizeReturnedOptions(_ rawOptions: [String]) -> [String] {
        sanitizeUniqueTexts(rawOptions, maxCount: maxSuggestedOptions)
    }

    public static func sanitizeProfile(_ profile: StatelessReaderProfileInput) -> StatelessReaderProfileInput {
        let displayName = ReflectAnswerValidator.clipScalars(
            profile.displayName.trimmingCharacters(in: .whitespacesAndNewlines),
            limit: maxProfileFieldScalars
        )
        let roleHeadline = ReflectAnswerValidator.clipScalars(
            profile.roleHeadline.trimmingCharacters(in: .whitespacesAndNewlines),
            limit: maxProfileFieldScalars
        )
        let bio = ReflectAnswerValidator.clipScalars(
            profile.bio.trimmingCharacters(in: .whitespacesAndNewlines),
            limit: maxProfileBioScalars
        )
        var skills: [String] = []
        for rawSkill in profile.focusSkills {
            guard skills.count < maxFocusSkills else { break }
            let trimmed = rawSkill.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            skills.append(ReflectAnswerValidator.clipScalars(trimmed, limit: maxSkillNameScalars))
        }
        return StatelessReaderProfileInput(
            displayName: displayName,
            roleHeadline: roleHeadline,
            bio: bio,
            focusSkills: skills
        )
    }

    private static func sanitizeUniqueTexts(_ rawItems: [String], maxCount: Int) -> [String] {
        var result: [String] = []
        var seen: Set<String> = []
        for raw in rawItems {
            guard result.count < maxCount else { break }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let clipped = ReflectAnswerValidator.clipScalars(trimmed, limit: maxActionScalars)
            guard seen.insert(clipped.lowercased()).inserted else { continue }
            result.append(clipped)
        }
        return result
    }
}
