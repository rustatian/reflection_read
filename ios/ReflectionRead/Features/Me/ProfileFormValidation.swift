import Foundation

enum ProfileValidationError: Error, Equatable, Sendable, LocalizedError {
    case emptyDisplayName
    case displayNameTooLong
    case headlineTooLong
    case bioTooLong
    case tooManyFocusSkills
    case emptyFocusSkill
    case focusSkillTooLong

    var errorDescription: String? {
        switch self {
        case .emptyDisplayName:
            "Enter your display name."
        case .displayNameTooLong:
            "Display name must be 120 characters or fewer."
        case .headlineTooLong:
            "Headline must be 160 characters or fewer."
        case .bioTooLong:
            "About me must be 1,000 characters or fewer."
        case .tooManyFocusSkills:
            "You can add up to 20 reading focus skills."
        case .emptyFocusSkill:
            "Enter a reading focus skill."
        case .focusSkillTooLong:
            "Each skill must be 60 characters or fewer."
        }
    }
}

struct ValidatedProfileForm: Sendable, Equatable {
    let displayName: String
    let roleHeadline: String?
    let bio: String?
    let focusSkills: [String]
}

enum ProfileFormValidator {
    static let maxDisplayNameLength = 120
    static let maxHeadlineLength = 160
    static let maxBioLength = 1000
    static let maxFocusSkills = 20
    static let maxSkillLength = 60

    static func validate(
        displayName: String,
        roleHeadline: String,
        bio: String,
        focusSkills: [String]
    ) -> Result<ValidatedProfileForm, ProfileValidationError> {
        let trimmedName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedName.isEmpty {
            return .failure(.emptyDisplayName)
        }
        if trimmedName.count > maxDisplayNameLength {
            return .failure(.displayNameTooLong)
        }

        let trimmedHeadline = roleHeadline.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedHeadline.count > maxHeadlineLength {
            return .failure(.headlineTooLong)
        }

        let trimmedBio = bio.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedBio.count > maxBioLength {
            return .failure(.bioTooLong)
        }

        let normalizedSkills: [String]
        switch normalizeFocusSkills(focusSkills) {
        case let .success(validSkills):
            normalizedSkills = validSkills
        case let .failure(error):
            return .failure(error)
        }

        return .success(
            ValidatedProfileForm(
                displayName: trimmedName,
                roleHeadline: trimmedHeadline.isEmpty ? nil : trimmedHeadline,
                bio: trimmedBio.isEmpty ? nil : trimmedBio,
                focusSkills: normalizedSkills
            )
        )
    }

    static func normalizeFocusSkills(_ rawSkills: [String]) -> Result<[String], ProfileValidationError> {
        var seen: Set<String> = []
        var result: [String] = []
        for raw in rawSkills {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                return .failure(.emptyFocusSkill)
            }
            if trimmed.count > maxSkillLength {
                return .failure(.focusSkillTooLong)
            }
            let lower = trimmed.lowercased()
            if seen.insert(lower).inserted {
                result.append(trimmed)
            }
        }
        if result.count > maxFocusSkills {
            return .failure(.tooManyFocusSkills)
        }
        return .success(result)
    }

    static func appendFocusSkill(_ raw: String, to existing: [String]) -> Result<[String], ProfileValidationError> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return .failure(.emptyFocusSkill)
        }
        if trimmed.count > maxSkillLength {
            return .failure(.focusSkillTooLong)
        }
        let lower = trimmed.lowercased()
        if existing.contains(where: { $0.lowercased() == lower }) {
            return .success(existing)
        }
        if existing.count >= maxFocusSkills {
            return .failure(.tooManyFocusSkills)
        }
        return .success(existing + [trimmed])
    }
}
