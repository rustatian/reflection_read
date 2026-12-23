import Foundation

public enum EncryptedRecordType: String, Codable, Sendable, Equatable, CaseIterable {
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

    public var outboxEntityType: OutboxEntityType {
        switch self {
        case .book: .book
        case .note: .note
        case .quote: .quote
        case .askNoteThread: .askNoteThread
        case .askNoteMessage: .askNoteMessage
        case .reflection: .reflection
        case .action: .action
        case .reflectAnswer: .reflectAnswer
        case .insightSnapshot: .insightSnapshot
        case .profile: .profile
        case .skill: .skill
        }
    }
}

public struct BookRecordPayload: Codable, Sendable, Equatable {
    public let id: String
    public let catalogBookID: String?
    public let title: String
    public let author: String
    public let publishedYear: Int?
    public let pageCount: Int?
    public let currentPage: Int
    public let progressPercent: Int
    public let statusRaw: String
    public let coverURLString: String?
    public let customCoverBlobID: String?
    public let skillNames: [String]
    public let startedAt: Date?
    public let finishedAt: Date?
    public let createdAt: Date

    enum CodingKeys: String, CodingKey {
        case id
        case catalogBookID = "catalog_book_id"
        case title
        case author
        case publishedYear = "published_year"
        case pageCount = "page_count"
        case currentPage = "current_page"
        case progressPercent = "progress_percent"
        case statusRaw = "status"
        case coverURLString = "cover_url"
        case customCoverBlobID = "custom_cover_blob_id"
        case skillNames = "skill_names"
        case startedAt = "started_at"
        case finishedAt = "finished_at"
        case createdAt = "created_at"
    }

    public init(
        id: String,
        catalogBookID: String? = nil,
        title: String,
        author: String,
        publishedYear: Int? = nil,
        pageCount: Int? = nil,
        currentPage: Int = 0,
        progressPercent: Int = 0,
        statusRaw: String,
        coverURLString: String? = nil,
        customCoverBlobID: String? = nil,
        skillNames: [String] = [],
        startedAt: Date? = nil,
        finishedAt: Date? = nil,
        createdAt: Date
    ) {
        self.id = id
        self.catalogBookID = catalogBookID
        self.title = title
        self.author = author
        self.publishedYear = publishedYear
        self.pageCount = pageCount
        self.currentPage = currentPage
        self.progressPercent = progressPercent
        self.statusRaw = statusRaw
        self.coverURLString = coverURLString
        self.customCoverBlobID = customCoverBlobID
        self.skillNames = skillNames
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.createdAt = createdAt
    }
}

public struct NoteRecordPayload: Codable, Sendable, Equatable {
    public let id: String
    public let userBookID: String
    public let kindRaw: String
    public let content: String
    public let aiSummary: String?
    public let waveformPeaks: [Float]
    public let audioDurationSec: Int?
    public let audioSizeBytes: Int?
    public let audioBlobID: String?
    public let transcriptionStatusRaw: String
    public let transcriptionError: String?
    public let createdAt: Date
    public let contentUpdatedAt: Date?

    enum CodingKeys: String, CodingKey {
        case id
        case userBookID = "user_book_id"
        case kindRaw = "kind"
        case content
        case aiSummary = "ai_summary"
        case waveformPeaks = "waveform_peaks"
        case audioDurationSec = "audio_duration_sec"
        case audioSizeBytes = "audio_size_bytes"
        case audioBlobID = "audio_blob_id"
        case transcriptionStatusRaw = "transcription_status"
        case transcriptionError = "transcription_error"
        case createdAt = "created_at"
        case contentUpdatedAt = "content_updated_at"
    }

    public init(
        id: String,
        userBookID: String,
        kindRaw: String,
        content: String,
        aiSummary: String? = nil,
        waveformPeaks: [Float] = [],
        audioDurationSec: Int? = nil,
        audioSizeBytes: Int? = nil,
        audioBlobID: String? = nil,
        transcriptionStatusRaw: String,
        transcriptionError: String? = nil,
        createdAt: Date,
        contentUpdatedAt: Date? = nil
    ) {
        self.id = id
        self.userBookID = userBookID
        self.kindRaw = kindRaw
        self.content = content
        self.aiSummary = aiSummary
        self.waveformPeaks = waveformPeaks
        self.audioDurationSec = audioDurationSec
        self.audioSizeBytes = audioSizeBytes
        self.audioBlobID = audioBlobID
        self.transcriptionStatusRaw = transcriptionStatusRaw
        self.transcriptionError = transcriptionError
        self.createdAt = createdAt
        self.contentUpdatedAt = contentUpdatedAt
    }
}

public struct QuoteRecordPayload: Codable, Sendable, Equatable {
    public let id: String
    public let userBookID: String
    public let text: String
    public let location: String?
    public let note: String?
    public let createdAt: Date

    enum CodingKeys: String, CodingKey {
        case id
        case userBookID = "user_book_id"
        case text
        case location
        case note
        case createdAt = "created_at"
    }

    public init(
        id: String,
        userBookID: String,
        text: String,
        location: String? = nil,
        note: String? = nil,
        createdAt: Date
    ) {
        self.id = id
        self.userBookID = userBookID
        self.text = text
        self.location = location
        self.note = note
        self.createdAt = createdAt
    }
}

public struct AskNoteThreadRecordPayload: Codable, Sendable, Equatable {
    public let id: String
    public let userBookID: String
    public let title: String
    public let createdAt: Date

    enum CodingKeys: String, CodingKey {
        case id
        case userBookID = "user_book_id"
        case title
        case createdAt = "created_at"
    }

    public init(
        id: String,
        userBookID: String,
        title: String,
        createdAt: Date
    ) {
        self.id = id
        self.userBookID = userBookID
        self.title = title
        self.createdAt = createdAt
    }
}

public struct AskNoteMessageRecordPayload: Codable, Sendable, Equatable {
    public let id: String
    public let userBookID: String
    public let threadID: String?
    public let roleRaw: String
    public let text: String
    public let directQuotes: [AskBookNotesQuote]
    public let relatedNoteIDs: [String]
    public let insufficientNotes: Bool
    public let createdAt: Date

    enum CodingKeys: String, CodingKey {
        case id
        case userBookID = "user_book_id"
        case threadID = "thread_id"
        case roleRaw = "role"
        case text
        case directQuotes = "direct_quotes"
        case relatedNoteIDs = "related_note_ids"
        case insufficientNotes = "insufficient_notes"
        case createdAt = "created_at"
    }

    public init(
        id: String,
        userBookID: String,
        threadID: String? = nil,
        roleRaw: String,
        text: String,
        directQuotes: [AskBookNotesQuote] = [],
        relatedNoteIDs: [String] = [],
        insufficientNotes: Bool = false,
        createdAt: Date
    ) {
        self.id = id
        self.userBookID = userBookID
        self.threadID = threadID
        self.roleRaw = roleRaw
        self.text = text
        self.directQuotes = directQuotes
        self.relatedNoteIDs = relatedNoteIDs
        self.insufficientNotes = insufficientNotes
        self.createdAt = createdAt
    }
}

public struct ReflectionRecordPayload: Codable, Sendable, Equatable {
    public let id: String
    public let userBookID: String
    public let version: Int
    public let statusRaw: String
    public let whatStayed: String?
    public let whereStuck: String?
    public let ahaMoments: String?
    public let personalConnections: String?
    public let summaryShort: String?
    public let usesStructuredThemes: Bool?
    public let themes: [ReflectionTheme]?
    public let personalConnectionsAnswerID: String?
    public let sourceNoteFingerprints: [String: String]?
    public let stale: Bool?
    public let generatedAt: Date?

    enum CodingKeys: String, CodingKey {
        case id
        case userBookID = "user_book_id"
        case version
        case statusRaw = "status"
        case whatStayed = "what_stayed"
        case whereStuck = "where_stuck"
        case ahaMoments = "aha_moments"
        case personalConnections = "personal_connections"
        case summaryShort = "summary_short"
        case usesStructuredThemes = "uses_structured_themes"
        case themes
        case personalConnectionsAnswerID = "personal_connections_answer_id"
        case sourceNoteFingerprints = "source_note_fingerprints"
        case stale
        case generatedAt = "generated_at"
    }

    public init(
        id: String,
        userBookID: String,
        version: Int,
        statusRaw: String,
        whatStayed: String? = nil,
        whereStuck: String? = nil,
        ahaMoments: String? = nil,
        personalConnections: String? = nil,
        summaryShort: String? = nil,
        usesStructuredThemes: Bool? = nil,
        themes: [ReflectionTheme]? = nil,
        personalConnectionsAnswerID: String? = nil,
        sourceNoteFingerprints: [String: String]? = nil,
        stale: Bool? = nil,
        generatedAt: Date? = nil
    ) {
        self.id = id
        self.userBookID = userBookID
        self.version = version
        self.statusRaw = statusRaw
        self.whatStayed = whatStayed
        self.whereStuck = whereStuck
        self.ahaMoments = ahaMoments
        self.personalConnections = personalConnections
        self.summaryShort = summaryShort
        self.usesStructuredThemes = usesStructuredThemes
        self.themes = themes
        self.personalConnectionsAnswerID = personalConnectionsAnswerID
        self.sourceNoteFingerprints = sourceNoteFingerprints
        self.stale = stale
        self.generatedAt = generatedAt
    }
}

public struct ActionRecordPayload: Codable, Sendable, Equatable {
    public let id: String
    public let userBookID: String
    public let reflectionID: String?
    public let text: String
    public let isCompleted: Bool
    public let completedAt: Date?
    public let isUserEdited: Bool
    public let confirmationStateRaw: String?
    public let sortOrder: Int

    enum CodingKeys: String, CodingKey {
        case id
        case userBookID = "user_book_id"
        case reflectionID = "reflection_id"
        case text
        case isCompleted = "is_completed"
        case completedAt = "completed_at"
        case isUserEdited = "is_user_edited"
        case confirmationStateRaw = "confirmation_state"
        case sortOrder = "sort_order"
    }

    public init(
        id: String,
        userBookID: String,
        reflectionID: String? = nil,
        text: String,
        isCompleted: Bool = false,
        completedAt: Date? = nil,
        isUserEdited: Bool = false,
        confirmationStateRaw: String? = nil,
        sortOrder: Int = 0
    ) {
        self.id = id
        self.userBookID = userBookID
        self.reflectionID = reflectionID
        self.text = text
        self.isCompleted = isCompleted
        self.completedAt = completedAt
        self.isUserEdited = isUserEdited
        self.confirmationStateRaw = confirmationStateRaw
        self.sortOrder = sortOrder
    }
}

public struct ReflectAnswerRecordPayload: Codable, Sendable, Equatable {
    public let id: String
    public let userBookID: String
    public let question: String
    public let answer: String
    public let relatedNoteIDs: [String]
    public let answeredAt: Date

    enum CodingKeys: String, CodingKey {
        case id
        case userBookID = "user_book_id"
        case question
        case answer
        case relatedNoteIDs = "related_note_ids"
        case answeredAt = "answered_at"
    }

    public init(
        id: String,
        userBookID: String,
        question: String,
        answer: String,
        relatedNoteIDs: [String] = [],
        answeredAt: Date
    ) {
        self.id = id
        self.userBookID = userBookID
        self.question = question
        self.answer = answer
        self.relatedNoteIDs = relatedNoteIDs
        self.answeredAt = answeredAt
    }
}

public struct InsightSnapshotRecordPayload: Codable, Sendable, Equatable {
    public let id: String
    public let periodRaw: String
    public let statusRaw: String
    public let keyInsight: String?
    public let generatedAt: Date?

    enum CodingKeys: String, CodingKey {
        case id
        case periodRaw = "period"
        case statusRaw = "status"
        case keyInsight = "key_insight"
        case generatedAt = "generated_at"
    }

    public init(
        id: String,
        periodRaw: String,
        statusRaw: String,
        keyInsight: String? = nil,
        generatedAt: Date? = nil
    ) {
        self.id = id
        self.periodRaw = periodRaw
        self.statusRaw = statusRaw
        self.keyInsight = keyInsight
        self.generatedAt = generatedAt
    }
}

public struct ProfileRecordPayload: Codable, Sendable, Equatable {
    public let displayName: String
    public let roleHeadline: String?
    public let bio: String?
    public let avatarBlobID: String?
    public let focusSkillNames: [String]

    enum CodingKeys: String, CodingKey {
        case displayName = "display_name"
        case roleHeadline = "role_headline"
        case bio
        case avatarBlobID = "avatar_blob_id"
        case focusSkillNames = "focus_skill_names"
    }

    public init(
        displayName: String,
        roleHeadline: String? = nil,
        bio: String? = nil,
        avatarBlobID: String? = nil,
        focusSkillNames: [String] = []
    ) {
        self.displayName = displayName
        self.roleHeadline = roleHeadline
        self.bio = bio
        self.avatarBlobID = avatarBlobID
        self.focusSkillNames = focusSkillNames
    }
}

public struct SkillRecordPayload: Codable, Sendable, Equatable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

public enum EncryptedRecordPayload: Sendable, Equatable {
    case book(BookRecordPayload)
    case note(NoteRecordPayload)
    case quote(QuoteRecordPayload)
    case askNoteThread(AskNoteThreadRecordPayload)
    case askNoteMessage(AskNoteMessageRecordPayload)
    case reflection(ReflectionRecordPayload)
    case action(ActionRecordPayload)
    case reflectAnswer(ReflectAnswerRecordPayload)
    case insightSnapshot(InsightSnapshotRecordPayload)
    case profile(ProfileRecordPayload)
    case skill(SkillRecordPayload)
    case unknown
}

public struct EncryptedRecordEnvelope: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 1
    public static let maxCiphertextBytes = 256 * 1024

    public let schemaVersion: Int
    public let entityTypeRaw: String
    public let updatedAt: Date
    public let deletedAt: Date?
    public let payload: EncryptedRecordPayload?

    public var entityType: EncryptedRecordType? {
        EncryptedRecordType(rawValue: entityTypeRaw)
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case entityTypeRaw = "entity_type"
        case updatedAt = "updated_at"
        case deletedAt = "deleted_at"
        case payload
    }

    public init(
        schemaVersion: Int = currentSchemaVersion,
        entityType: EncryptedRecordType,
        updatedAt: Date,
        deletedAt: Date? = nil,
        payload: EncryptedRecordPayload?
    ) {
        self.schemaVersion = schemaVersion
        self.entityTypeRaw = entityType.rawValue
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
        self.payload = payload
    }

    public static func tombstone(
        entityType: EncryptedRecordType,
        deletedAt: Date,
        updatedAt: Date? = nil
    ) -> EncryptedRecordEnvelope {
        EncryptedRecordEnvelope(
            entityType: entityType,
            updatedAt: updatedAt ?? deletedAt,
            deletedAt: deletedAt,
            payload: nil
        )
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        self.entityTypeRaw = try container.decode(String.self, forKey: .entityTypeRaw)
        self.updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        self.deletedAt = try container.decodeIfPresent(Date.self, forKey: .deletedAt)

        guard container.contains(.payload), !(try container.decodeNil(forKey: .payload)) else {
            self.payload = nil
            return
        }

        switch EncryptedRecordType(rawValue: entityTypeRaw) {
        case .book:
            self.payload = .book(try container.decode(BookRecordPayload.self, forKey: .payload))
        case .note:
            self.payload = .note(try container.decode(NoteRecordPayload.self, forKey: .payload))
        case .quote:
            self.payload = .quote(try container.decode(QuoteRecordPayload.self, forKey: .payload))
        case .askNoteThread:
            self.payload = .askNoteThread(try container.decode(AskNoteThreadRecordPayload.self, forKey: .payload))
        case .askNoteMessage:
            self.payload = .askNoteMessage(try container.decode(AskNoteMessageRecordPayload.self, forKey: .payload))
        case .reflection:
            self.payload = .reflection(try container.decode(ReflectionRecordPayload.self, forKey: .payload))
        case .action:
            self.payload = .action(try container.decode(ActionRecordPayload.self, forKey: .payload))
        case .reflectAnswer:
            self.payload = .reflectAnswer(try container.decode(ReflectAnswerRecordPayload.self, forKey: .payload))
        case .insightSnapshot:
            self.payload = .insightSnapshot(try container.decode(InsightSnapshotRecordPayload.self, forKey: .payload))
        case .profile:
            self.payload = .profile(try container.decode(ProfileRecordPayload.self, forKey: .payload))
        case .skill:
            self.payload = .skill(try container.decode(SkillRecordPayload.self, forKey: .payload))
        case nil:
            self.payload = .unknown
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(entityTypeRaw, forKey: .entityTypeRaw)
        try container.encode(updatedAt, forKey: .updatedAt)
        try container.encodeIfPresent(deletedAt, forKey: .deletedAt)

        switch payload {
        case let .book(value):
            try container.encode(value, forKey: .payload)
        case let .note(value):
            try container.encode(value, forKey: .payload)
        case let .quote(value):
            try container.encode(value, forKey: .payload)
        case let .askNoteThread(value):
            try container.encode(value, forKey: .payload)
        case let .askNoteMessage(value):
            try container.encode(value, forKey: .payload)
        case let .reflection(value):
            try container.encode(value, forKey: .payload)
        case let .action(value):
            try container.encode(value, forKey: .payload)
        case let .reflectAnswer(value):
            try container.encode(value, forKey: .payload)
        case let .insightSnapshot(value):
            try container.encode(value, forKey: .payload)
        case let .profile(value):
            try container.encode(value, forKey: .payload)
        case let .skill(value):
            try container.encode(value, forKey: .payload)
        case .unknown, nil:
            break
        }
    }

    public func encrypt(
        masterKey: Data,
        userID: String,
        recordID: String,
        version: UInt64
    ) throws(APIError) -> Data {
        let plaintext: Data
        do {
            plaintext = try Self.makeEncoder().encode(self)
        } catch {
            throw .localStorageFailed("Could not encode encrypted record envelope.")
        }

        let ciphertext: Data
        do {
            ciphertext = try VaultCrypto.encryptRecord(
                plaintext,
                masterKey: masterKey,
                userID: userID,
                recordID: recordID,
                version: version
            )
        } catch {
            throw .failedPrecondition("Could not encrypt record for sync.")
        }

        guard ciphertext.count <= Self.maxCiphertextBytes else {
            throw .invalidArgument("Record exceeds the 256 KiB encrypted sync limit.")
        }
        return ciphertext
    }

    public static func decrypt(
        _ ciphertext: Data,
        masterKey: Data,
        userID: String,
        recordID: String,
        version: UInt64
    ) throws(APIError) -> EncryptedRecordEnvelope {
        let plaintext: Data
        do {
            plaintext = try VaultCrypto.decryptRecord(
                ciphertext,
                masterKey: masterKey,
                userID: userID,
                recordID: recordID,
                version: version
            )
        } catch {
            throw .failedPrecondition("Could not decrypt synced record. Check your recovery code.")
        }

        do {
            return try Self.makeDecoder().decode(EncryptedRecordEnvelope.self, from: plaintext)
        } catch {
            throw .failedPrecondition("Decrypted record payload is malformed.")
        }
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            let formatted = Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(date)
            try container.encode(formatted)
        }
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let raw = try container.decode(String.self)
            if let parsed = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw) {
                return parsed
            }
            if let parsed = try? Date.ISO8601FormatStyle(includingFractionalSeconds: false).parse(raw) {
                return parsed
            }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid ISO-8601 timestamp: \(raw)"
            )
        }
        return decoder
    }
}
