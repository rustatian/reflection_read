import Foundation
import SwiftData

@Model
public final class LocalAskNoteMessage {
    #Unique<LocalAskNoteMessage>([\.id])
    #Index<LocalAskNoteMessage>([\.userBookID, \.createdAt], [\.threadID, \.createdAt], [\.deletedAt])

    public var id: String
    public var userBookID: String
    public var threadID: String? = nil
    public var roleRaw: String
    public var text: String
    public var directQuotesData: Data
    public var relatedNoteIDs: [String]
    public var insufficientNotes: Bool
    public var createdAt: Date
    public var updatedAt: Date
    public var deletedAt: Date?
    public var syncSeq: Int64
    public var recordVersion: Int64 = 0

    public init(
        id: String,
        userBookID: String,
        threadID: String? = nil,
        role: ChatRoleValue,
        text: String,
        directQuotes: [AskBookNotesQuote] = [],
        relatedNoteIDs: [String] = [],
        insufficientNotes: Bool = false,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        deletedAt: Date? = nil,
        syncSeq: Int64 = 0,
        recordVersion: Int64 = 0
    ) {
        self.id = id
        self.userBookID = userBookID
        self.threadID = threadID
        self.roleRaw = role.rawValue
        self.text = text
        self.directQuotesData = Self.encodeDirectQuotes(directQuotes)
        self.relatedNoteIDs = relatedNoteIDs
        self.insufficientNotes = insufficientNotes
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
        self.syncSeq = syncSeq
        self.recordVersion = recordVersion
    }

    public var role: ChatRoleValue {
        get { ChatRoleValue(rawValue: roleRaw) ?? .assistant }
        set { roleRaw = newValue.rawValue }
    }

    public var directQuotes: [AskBookNotesQuote] {
        get { Self.decodeDirectQuotes(from: directQuotesData) }
        set { directQuotesData = Self.encodeDirectQuotes(newValue) }
    }

    private static func encodeDirectQuotes(_ quotes: [AskBookNotesQuote]) -> Data {
        guard !quotes.isEmpty else { return Data() }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(quotes)) ?? Data()
    }

    private static func decodeDirectQuotes(from data: Data) -> [AskBookNotesQuote] {
        guard !data.isEmpty else { return [] }
        return (try? JSONDecoder().decode([AskBookNotesQuote].self, from: data)) ?? []
    }
}
