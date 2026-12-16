import Foundation
import ReflectionReadCore

struct AskMyNotesMessage: Identifiable, Sendable, Equatable {
    let id: String
    let threadID: String?
    let role: ChatRoleValue
    let text: String
    let directQuotes: [AskBookNotesQuote]
    let relatedNoteIDs: [String]
    let insufficientNotes: Bool
    let createdAt: Date

    init(
        id: String = UUID().uuidString,
        threadID: String? = nil,
        role: ChatRoleValue,
        text: String,
        directQuotes: [AskBookNotesQuote] = [],
        relatedNoteIDs: [String] = [],
        insufficientNotes: Bool = false,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.threadID = threadID
        self.role = role
        self.text = text
        self.directQuotes = directQuotes
        self.relatedNoteIDs = relatedNoteIDs
        self.insufficientNotes = insufficientNotes
        self.createdAt = createdAt
    }

    init(localMessage: LocalAskNoteMessage) {
        self.init(
            id: localMessage.id,
            threadID: localMessage.threadID,
            role: localMessage.role,
            text: localMessage.text,
            directQuotes: localMessage.directQuotes,
            relatedNoteIDs: localMessage.relatedNoteIDs,
            insufficientNotes: localMessage.insufficientNotes,
            createdAt: localMessage.createdAt
        )
    }
}
