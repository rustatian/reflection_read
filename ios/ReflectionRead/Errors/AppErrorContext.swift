import Foundation

enum AppErrorContext: Sendable, Equatable {
    case generateReflection
    case generateReflectQuestion
    case suggestActionOptions
    case generateInsight
    case summarizeNote
    case askBookNotes
    case transcribeVoice
    case recordVoice
    case playAudio
    case saveNote
    case deleteNote
    case saveReflectAnswer
    case deleteReflectAnswer
    case saveAction
    case deleteAction
    case saveQuote
    case deleteQuote
    case updateBook
    case deleteBook
    case addBook
    case searchBooks
    case updateProfile
    case exportData
    case updateConsent
    case deleteAccount
    case signIn
    case billing
    case vault

    var defaultTitle: String {
        switch self {
        case .generateReflection: "Could Not Generate Reflection"
        case .generateReflectQuestion: "Could Not Generate Question"
        case .suggestActionOptions: "Could Not Suggest Actions"
        case .generateInsight: "Could Not Refresh Insights"
        case .summarizeNote: "Could Not Summarize Note"
        case .askBookNotes: "Could Not Answer Question"
        case .transcribeVoice: "Could Not Transcribe Voice Note"
        case .recordVoice: "Could Not Record Voice Note"
        case .playAudio: "Could Not Play Voice Note"
        case .saveNote: "Could Not Save Note"
        case .deleteNote: "Could Not Delete Note"
        case .saveReflectAnswer: "Could Not Save Answer"
        case .deleteReflectAnswer: "Could Not Delete Answer"
        case .saveAction: "Could Not Save Action"
        case .deleteAction: "Could Not Delete Action"
        case .saveQuote: "Could Not Save Quote"
        case .deleteQuote: "Could Not Delete Quote"
        case .updateBook: "Could Not Update Book"
        case .deleteBook: "Could Not Delete Book"
        case .addBook: "Could Not Add Book"
        case .searchBooks: "Could Not Search Books"
        case .updateProfile: "Could Not Update Profile"
        case .exportData: "Could Not Export Data"
        case .updateConsent: "Could Not Update AI Setting"
        case .deleteAccount: "Could Not Delete Account"
        case .signIn: "Could Not Sign In"
        case .billing: "Subscription Unavailable"
        case .vault: "Library Sync Unavailable"
        }
    }
}
