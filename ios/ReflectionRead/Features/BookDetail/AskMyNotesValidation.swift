import Foundation
import ReflectionReadCore

struct AskMyNotesNoteItem: Sendable, Equatable {
    let id: String
    let kind: NoteKindValue
    let content: String
    let createdAt: Date
}

enum AskMyNotesValidation {
    static let maxQuestionLength = 1_000
    static let maxNotesPerRequest = 200
    static let maxTotalNoteCharacters = 80_000
    static let maxHistoryTurns = 8
    static let maxHistoryTurnCharacters = 2_000
    static let maxTotalHistoryCharacters = 10_000

    static let suggestedQuestions: [String] = [
        "What did I note about the core ideas?",
        "Where did I feel stuck or uncertain?",
        "What concrete habits or actions stood out?",
    ]

    enum ValidationError: LocalizedError, Equatable {
        case emptyQuestion
        case questionTooLong(max: Int)

        var errorDescription: String? {
            switch self {
            case .emptyQuestion:
                "Ask a question about your notes first."
            case let .questionTooLong(max):
                "Keep your question within \(max) characters."
            }
        }
    }

    static func validateQuestion(_ raw: String) -> Result<String, ValidationError> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failure(.emptyQuestion)
        }
        guard trimmed.count <= maxQuestionLength else {
            return .failure(.questionTooLong(max: maxQuestionLength))
        }
        return .success(trimmed)
    }

    static func selectNotesWithinBudget(
        _ notes: [AskMyNotesNoteItem],
        maxCount: Int = maxNotesPerRequest,
        maxTotalCharacters: Int = maxTotalNoteCharacters
    ) -> [AskMyNotesNoteItem] {
        guard maxCount > 0, maxTotalCharacters > 0 else { return [] }

        let usable = notes.compactMap { item -> AskMyNotesNoteItem? in
            let trimmed = item.content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return AskMyNotesNoteItem(
                id: item.id,
                kind: item.kind,
                content: trimmed,
                createdAt: item.createdAt
            )
        }
        let chronological = usable.sorted { lhs, rhs in
            if lhs.createdAt != rhs.createdAt {
                return lhs.createdAt < rhs.createdAt
            }
            return lhs.id < rhs.id
        }

        var selectedReversed: [AskMyNotesNoteItem] = []
        selectedReversed.reserveCapacity(min(chronological.count, maxCount))
        var totalChars = 0

        for item in chronological.reversed() {
            guard selectedReversed.count < maxCount else { break }
            let length = item.content.count
            if totalChars + length > maxTotalCharacters {
                if selectedReversed.isEmpty {
                    let prefix = String(item.content.prefix(maxTotalCharacters))
                    selectedReversed.append(
                        AskMyNotesNoteItem(
                            id: item.id,
                            kind: item.kind,
                            content: prefix,
                            createdAt: item.createdAt
                        )
                    )
                    break
                }
                continue
            }
            totalChars += length
            selectedReversed.append(item)
        }

        return Array(selectedReversed.reversed())
    }

    static func buildHistory(
        from messages: [AskMyNotesMessage],
        maxTurns: Int = maxHistoryTurns,
        maxTurnCharacters: Int = maxHistoryTurnCharacters,
        maxTotalCharacters: Int = maxTotalHistoryCharacters
    ) -> [StatelessChatTurnInput] {
        let rawTurns = messages.map {
            StatelessChatTurnInput(role: $0.role, content: $0.text)
        }
        return normalizeHistory(
            rawTurns,
            maxTurns: maxTurns,
            maxTurnCharacters: maxTurnCharacters,
            maxTotalCharacters: maxTotalCharacters
        )
    }

    static func normalizeHistory(
        _ turns: [StatelessChatTurnInput],
        maxTurns: Int = maxHistoryTurns,
        maxTurnCharacters: Int = maxHistoryTurnCharacters,
        maxTotalCharacters: Int = maxTotalHistoryCharacters
    ) -> [StatelessChatTurnInput] {
        guard maxTurns > 0, maxTurnCharacters > 0, maxTotalCharacters > 0 else { return [] }

        var selectedReversed: [StatelessChatTurnInput] = []
        var totalChars = 0

        for turn in turns.reversed() {
            guard selectedReversed.count < maxTurns else { break }
            let trimmed = turn.content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let clipped = String(trimmed.prefix(maxTurnCharacters))
            guard totalChars + clipped.count <= maxTotalCharacters else { break }
            totalChars += clipped.count
            selectedReversed.append(StatelessChatTurnInput(role: turn.role, content: clipped))
        }

        return Array(selectedReversed.reversed())
    }

    static func formattedTimestamp(for date: Date) -> String {
        let datePart = date.formatted(.dateTime.month(.abbreviated).day().year())
        let timePart = date.formatted(.dateTime.hour().minute())
        return "\(datePart) · \(timePart)"
    }
}
