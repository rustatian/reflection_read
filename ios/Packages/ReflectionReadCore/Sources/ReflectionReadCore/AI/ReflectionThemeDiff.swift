import CryptoKit
import Foundation

public enum ReflectionThemeDiff {
    public static func noteFingerprint(for content: String) -> String {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        let digest = SHA256.hash(data: Data(trimmed.utf8))
        return digest.map { byte in
            let hex = String(byte, radix: 16)
            return hex.count == 1 ? "0" + hex : hex
        }.joined()
    }

    public static func buildExistingThemes(
        existingThemes: [ReflectionTheme],
        savedNoteFingerprints: [String: String],
        currentNoteFingerprints: [String: String]
    ) -> [ExistingReflectionThemeInput] {
        existingThemes.compactMap { theme in
            let hasRemainingSource = theme.sourceNoteIDs.contains { currentNoteFingerprints[$0] != nil }
            guard hasRemainingSource else { return nil }

            let isAffected = !theme.sourceNoteIDs.allSatisfy { noteID in
                guard let current = currentNoteFingerprints[noteID],
                    let saved = savedNoteFingerprints[noteID]
                else {
                    return false
                }
                return current == saved
            }

            return ExistingReflectionThemeInput(
                id: theme.id,
                title: theme.title,
                headline: theme.headline,
                explanation: theme.explanation,
                sourceNoteIDs: theme.sourceNoteIDs,
                affected: isAffected
            )
        }
    }

    public static func buildExistingThemes(
        from reflection: LocalReflection?,
        currentNoteFingerprints: [String: String]
    ) -> [ExistingReflectionThemeInput] {
        guard let reflection, reflection.usesStructuredThemes else { return [] }
        return buildExistingThemes(
            existingThemes: reflection.themes,
            savedNoteFingerprints: reflection.sourceNoteFingerprints,
            currentNoteFingerprints: currentNoteFingerprints
        )
    }
}
