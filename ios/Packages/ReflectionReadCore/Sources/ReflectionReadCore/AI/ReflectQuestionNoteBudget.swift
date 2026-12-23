import Foundation

public enum ReflectQuestionNoteBudget {
    public static let maxNotesPerRequest = 200
    public static let maxTotalNoteScalars = 80_000
    public static let maxNoteIDScalars = 64

    public static func selectBalancedNotes(
        _ notes: [StatelessBookNoteInput],
        maxCount: Int = maxNotesPerRequest,
        maxTotalScalars: Int = maxTotalNoteScalars
    ) -> [StatelessBookNoteInput] {
        guard maxCount > 0, maxTotalScalars > 0 else { return [] }

        let usable = notes.compactMap { note -> StatelessBookNoteInput? in
            let trimmed = note.content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let cleanID = ReflectAnswerValidator.clipScalars(
                note.id.trimmingCharacters(in: .whitespacesAndNewlines),
                limit: maxNoteIDScalars
            )
            return StatelessBookNoteInput(
                id: cleanID,
                kind: note.kind,
                content: trimmed,
                createdAt: note.createdAt
            )
        }

        let chronological = usable.sorted { lhs, rhs in
            let lhsDate = lhs.createdAt ?? .distantPast
            let rhsDate = rhs.createdAt ?? .distantPast
            if lhsDate != rhsDate {
                return lhsDate < rhsDate
            }
            return lhs.id < rhs.id
        }

        var seenIDs: Set<String> = []
        var deduped: [StatelessBookNoteInput] = []
        deduped.reserveCapacity(chronological.count)
        for note in chronological {
            if !note.id.isEmpty, !seenIDs.insert(note.id).inserted {
                continue
            }
            deduped.append(note)
        }

        guard !deduped.isEmpty else { return [] }

        // Alternate earliest and newest notes so long books retain both ends within the scalar budget.
        var left = 0
        var right = deduped.count - 1
        var pickFromLeft = true
        var selectedIndices: [Int] = []
        selectedIndices.reserveCapacity(min(deduped.count, maxCount))
        var totalScalars = 0

        while left <= right, selectedIndices.count < maxCount {
            let index = pickFromLeft ? left : right
            if pickFromLeft {
                left += 1
            } else {
                right -= 1
            }
            pickFromLeft.toggle()

            let length = deduped[index].content.unicodeScalars.count
            guard totalScalars + length <= maxTotalScalars else { continue }
            totalScalars += length
            selectedIndices.append(index)
        }

        if selectedIndices.isEmpty, let earliest = deduped.first {
            let clipped = ReflectAnswerValidator.clipScalars(earliest.content, limit: maxTotalScalars)
            return [
                StatelessBookNoteInput(
                    id: earliest.id,
                    kind: earliest.kind,
                    content: clipped,
                    createdAt: earliest.createdAt
                )
            ]
        }

        return selectedIndices.sorted().map { deduped[$0] }
    }
}
