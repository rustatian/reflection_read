public enum OutboxOperation: Codable, Sendable, Equatable {
    case addBook(AddBookMutation)
    case updateBook(UpdateBookMutation)
    case deleteBook(bookID: String)
    case uploadBookCover(BookCoverUploadMutation)
    case createTextNote(CreateTextNoteMutation)
    case uploadVoiceNote(VoiceNoteUploadMutation)
    case updateNote(noteID: String, content: String)
    case deleteNote(noteID: String)
    case createBookAction(CreateBookActionMutation)
    case updateAction(UpdateActionMutation)
    case deleteAction(actionID: String)
    case updateMe(UpdateMeMutation)
}
