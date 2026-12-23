public enum OutboxEntityType: String, Codable, Sendable, Equatable {
    case book
    case note
    case quote
    case askNoteThread = "ask_note_thread"
    case askNoteMessage = "ask_note_message"
    case reflection
    case action
    case reflectAnswer = "reflect_answer"
    case insightSnapshot = "insight_snapshot"
    case profile
    case skill
    case blob
}
