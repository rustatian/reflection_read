import Foundation
import SwiftData

public enum LocalDataExportBuilder {
    public static let schemaVersion = "2026-12-local-v1"

    private struct Document: Encodable {
        let schemaVersion: String
        let exportedAt: Date
        let source: String
        let profile: ProfilePayload
        let entitlement: EntitlementPayload
        let quota: QuotaPayload
        let skills: [SkillPayload]
        let books: [BookPayload]
        let notes: [NotePayload]
        let quotes: [QuotePayload]
        let askNoteThreads: [AskNoteThreadPayload]
        let askNoteMessages: [AskNoteMessagePayload]
        let reflections: [ReflectionPayload]
        let reflectionActions: [ActionPayload]
        let reflectAnswers: [ReflectAnswerPayload]
        let insights: [InsightPayload]

        enum CodingKeys: String, CodingKey {
            case schemaVersion = "schema_version"
            case exportedAt = "exported_at"
            case source
            case profile
            case entitlement
            case quota
            case skills
            case books
            case notes
            case quotes
            case askNoteThreads = "ask_note_threads"
            case askNoteMessages = "ask_note_messages"
            case reflections
            case reflectionActions = "reflection_actions"
            case reflectAnswers = "reflect_answers"
            case insights
        }
    }

    private struct ProfilePayload: Encodable {
        let id: String
        let displayName: String
        let roleHeadline: String?
        let bio: String?
        let focusSkills: [String]
        let aiConsentAt: Date?
        let updatedAt: Date

        enum CodingKeys: String, CodingKey {
            case id
            case displayName = "display_name"
            case roleHeadline = "role_headline"
            case bio
            case focusSkills = "focus_skills"
            case aiConsentAt = "ai_consent_at"
            case updatedAt = "updated_at"
        }
    }

    private struct EntitlementPayload: Encodable {
        let tier: String
        let status: String
        let expiresAt: Date?
        let willRenew: Bool
        let updatedAt: Date

        enum CodingKeys: String, CodingKey {
            case tier
            case status
            case expiresAt = "expires_at"
            case willRenew = "will_renew"
            case updatedAt = "updated_at"
        }
    }

    private struct QuotaPayload: Encodable {
        let voiceMinutesUsed: Double
        let voiceMinutesLimit: Int
        let reflectionsUsed: Int
        let reflectionsLimit: Int
        let insightsUsed: Int
        let insightsLimit: Int
        let periodResetsAt: Date

        enum CodingKeys: String, CodingKey {
            case voiceMinutesUsed = "voice_minutes_used"
            case voiceMinutesLimit = "voice_minutes_limit"
            case reflectionsUsed = "reflections_used"
            case reflectionsLimit = "reflections_limit"
            case insightsUsed = "insights_used"
            case insightsLimit = "insights_limit"
            case periodResetsAt = "period_resets_at"
        }
    }

    private struct SkillPayload: Encodable {
        let id: String
        let name: String
        let updatedAt: Date
        let deletedAt: Date?

        enum CodingKeys: String, CodingKey {
            case id
            case name
            case updatedAt = "updated_at"
            case deletedAt = "deleted_at"
        }
    }

    private struct BookPayload: Encodable {
        let id: String
        let title: String
        let author: String
        let publishedYear: Int?
        let pageCount: Int?
        let currentPage: Int
        let progressPercent: Int
        let status: String
        let skills: [String]
        let startedAt: Date?
        let finishedAt: Date?
        let createdAt: Date
        let updatedAt: Date
        let deletedAt: Date?

        enum CodingKeys: String, CodingKey {
            case id
            case title
            case author
            case publishedYear = "published_year"
            case pageCount = "page_count"
            case currentPage = "current_page"
            case progressPercent = "progress_percent"
            case status
            case skills
            case startedAt = "started_at"
            case finishedAt = "finished_at"
            case createdAt = "created_at"
            case updatedAt = "updated_at"
            case deletedAt = "deleted_at"
        }
    }

    private struct NotePayload: Encodable {
        let id: String
        let bookID: String
        let kind: String
        let content: String
        let aiSummary: String?
        let audioDurationSec: Int?
        let audioSizeBytes: Int?
        let hasLocalAudioFile: Bool
        let transcriptionStatus: String
        let transcriptionError: String?
        let createdAt: Date
        let updatedAt: Date
        let deletedAt: Date?

        enum CodingKeys: String, CodingKey {
            case id
            case bookID = "book_id"
            case kind
            case content
            case aiSummary = "ai_summary"
            case audioDurationSec = "audio_duration_sec"
            case audioSizeBytes = "audio_size_bytes"
            case hasLocalAudioFile = "has_local_audio_file"
            case transcriptionStatus = "transcription_status"
            case transcriptionError = "transcription_error"
            case createdAt = "created_at"
            case updatedAt = "updated_at"
            case deletedAt = "deleted_at"
        }
    }

    private struct QuotePayload: Encodable {
        let id: String
        let bookID: String
        let text: String
        let location: String?
        let note: String?
        let createdAt: Date
        let updatedAt: Date
        let deletedAt: Date?

        enum CodingKeys: String, CodingKey {
            case id
            case bookID = "book_id"
            case text
            case location
            case note
            case createdAt = "created_at"
            case updatedAt = "updated_at"
            case deletedAt = "deleted_at"
        }
    }

    private struct AskNoteThreadPayload: Encodable {
        let id: String
        let bookID: String
        let title: String
        let createdAt: Date
        let updatedAt: Date
        let deletedAt: Date?

        enum CodingKeys: String, CodingKey {
            case id
            case bookID = "book_id"
            case title
            case createdAt = "created_at"
            case updatedAt = "updated_at"
            case deletedAt = "deleted_at"
        }
    }

    private struct AskNoteMessagePayload: Encodable {
        let id: String
        let bookID: String
        let threadID: String?
        let role: String
        let text: String
        let directQuotes: [AskBookNotesQuote]
        let relatedNoteIDs: [String]
        let insufficientNotes: Bool
        let createdAt: Date
        let updatedAt: Date
        let deletedAt: Date?

        enum CodingKeys: String, CodingKey {
            case id
            case bookID = "book_id"
            case threadID = "thread_id"
            case role
            case text
            case directQuotes = "direct_quotes"
            case relatedNoteIDs = "related_note_ids"
            case insufficientNotes = "insufficient_notes"
            case createdAt = "created_at"
            case updatedAt = "updated_at"
            case deletedAt = "deleted_at"
        }
    }

    private struct ReflectionPayload: Encodable {
        let id: String
        let bookID: String
        let version: Int
        let status: String
        let whatStayed: String?
        let whereStuck: String?
        let ahaMoments: String?
        let personalConnections: String?
        let summaryShort: String?
        let usesStructuredThemes: Bool
        let themes: [ReflectionTheme]
        let personalConnectionsAnswerID: String?
        let generatedAt: Date?
        let updatedAt: Date
        let deletedAt: Date?

        enum CodingKeys: String, CodingKey {
            case id
            case bookID = "book_id"
            case version
            case status
            case whatStayed = "what_stayed"
            case whereStuck = "where_stuck"
            case ahaMoments = "aha_moments"
            case personalConnections = "personal_connections"
            case summaryShort = "summary_short"
            case usesStructuredThemes = "uses_structured_themes"
            case themes
            case personalConnectionsAnswerID = "personal_connections_answer_id"
            case generatedAt = "generated_at"
            case updatedAt = "updated_at"
            case deletedAt = "deleted_at"
        }
    }

    private struct ActionPayload: Encodable {
        let id: String
        let bookID: String
        let reflectionID: String?
        let text: String
        let isCompleted: Bool
        let completedAt: Date?
        let isUserEdited: Bool
        let confirmationState: String
        let sortOrder: Int
        let updatedAt: Date
        let deletedAt: Date?

        enum CodingKeys: String, CodingKey {
            case id
            case bookID = "book_id"
            case reflectionID = "reflection_id"
            case text
            case isCompleted = "is_completed"
            case completedAt = "completed_at"
            case isUserEdited = "is_user_edited"
            case confirmationState = "confirmation_state"
            case sortOrder = "sort_order"
            case updatedAt = "updated_at"
            case deletedAt = "deleted_at"
        }
    }

    private struct ReflectAnswerPayload: Encodable {
        let id: String
        let bookID: String
        let question: String
        let answer: String
        let relatedNoteIDs: [String]
        let answeredAt: Date
        let updatedAt: Date
        let deletedAt: Date?

        enum CodingKeys: String, CodingKey {
            case id
            case bookID = "book_id"
            case question
            case answer
            case relatedNoteIDs = "related_note_ids"
            case answeredAt = "answered_at"
            case updatedAt = "updated_at"
            case deletedAt = "deleted_at"
        }
    }

    private struct InsightPayload: Encodable {
        let id: String
        let period: String
        let status: String
        let keyInsight: String?
        let generatedAt: Date?
        let updatedAt: Date
        let deletedAt: Date?

        enum CodingKeys: String, CodingKey {
            case id
            case period
            case status
            case keyInsight = "key_insight"
            case generatedAt = "generated_at"
            case updatedAt = "updated_at"
            case deletedAt = "deleted_at"
        }
    }

    public static func buildArchive(
        from context: ModelContext,
        fallbackProfile: ReaderProfile,
        now: Date = Date()
    ) throws(APIError) -> DataExportArchive {
        do {
            let storedProfile = try context.fetch(FetchDescriptor<LocalReaderProfile>()).first
            let storedEntitlement = try context.fetch(FetchDescriptor<LocalEntitlement>()).first
            let skills = try context.fetch(FetchDescriptor<LocalSkill>(sortBy: [SortDescriptor(\.id)]))
            let books = try context.fetch(
                FetchDescriptor<LocalBook>(sortBy: [SortDescriptor(\.createdAt), SortDescriptor(\.id)]))
            // Exclude orphan remote tombstone placeholders while keeping deleted user notes.
            let placeholderBookID = LocalNote.tombstonePlaceholderBookID
            let notes = try context.fetch(
                FetchDescriptor<LocalNote>(
                    predicate: #Predicate { $0.userBookID != placeholderBookID },
                    sortBy: [SortDescriptor(\.createdAt), SortDescriptor(\.id)]
                ))
            let quotes = try context.fetch(
                FetchDescriptor<LocalQuote>(sortBy: [SortDescriptor(\.createdAt), SortDescriptor(\.id)]))
            let askNoteThreads = try context.fetch(
                FetchDescriptor<LocalAskNoteThread>(sortBy: [
                    SortDescriptor(\.userBookID), SortDescriptor(\.updatedAt), SortDescriptor(\.id),
                ]))
            let askNoteMessages = try context.fetch(
                FetchDescriptor<LocalAskNoteMessage>(sortBy: [
                    SortDescriptor(\.userBookID), SortDescriptor(\.createdAt), SortDescriptor(\.id),
                ]))
            let reflections = try context.fetch(
                FetchDescriptor<LocalReflection>(sortBy: [
                    SortDescriptor(\.userBookID), SortDescriptor(\.version), SortDescriptor(\.id),
                ]))
            let actions = try context.fetch(
                FetchDescriptor<LocalReflectionAction>(sortBy: [
                    SortDescriptor(\.userBookID), SortDescriptor(\.sortOrder), SortDescriptor(\.id),
                ]))
            let reflectAnswers = try context.fetch(
                FetchDescriptor<LocalReflectAnswer>(sortBy: [
                    SortDescriptor(\.userBookID), SortDescriptor(\.answeredAt), SortDescriptor(\.id),
                ]))
            let insights = try context.fetch(
                FetchDescriptor<LocalInsightSnapshot>(sortBy: [SortDescriptor(\.periodRaw), SortDescriptor(\.id)]))

            let profilePayload: ProfilePayload
            if let storedProfile {
                profilePayload = ProfilePayload(
                    id: storedProfile.id,
                    displayName: storedProfile.displayName,
                    roleHeadline: storedProfile.roleHeadline,
                    bio: storedProfile.bio,
                    focusSkills: storedProfile.focusSkillNames,
                    aiConsentAt: storedProfile.aiConsentAt,
                    updatedAt: storedProfile.updatedAt
                )
            } else {
                profilePayload = ProfilePayload(
                    id: fallbackProfile.id,
                    displayName: "",
                    roleHeadline: nil,
                    bio: nil,
                    focusSkills: [],
                    aiConsentAt: fallbackProfile.aiConsentAt,
                    updatedAt: fallbackProfile.updatedAt
                )
            }

            let entitlementPayload = EntitlementPayload(
                tier: storedEntitlement?.tier.rawValue ?? fallbackProfile.entitlement.tier.rawValue,
                status: storedEntitlement?.status.rawValue ?? fallbackProfile.entitlement.status.rawValue,
                expiresAt: storedEntitlement?.expiresAt ?? fallbackProfile.entitlement.expiresAt,
                willRenew: storedEntitlement?.willRenew ?? fallbackProfile.entitlement.willRenew,
                updatedAt: storedEntitlement?.updatedAt ?? fallbackProfile.entitlement.updatedAt
            )

            let quotaPayload = QuotaPayload(
                voiceMinutesUsed: storedProfile?.voiceMinutesUsed ?? fallbackProfile.quota.voiceMinutesUsed,
                voiceMinutesLimit: storedProfile?.voiceMinutesLimit ?? fallbackProfile.quota.voiceMinutesLimit,
                reflectionsUsed: storedProfile?.reflectionsUsed ?? fallbackProfile.quota.reflectionsUsed,
                reflectionsLimit: storedProfile?.reflectionsLimit ?? fallbackProfile.quota.reflectionsLimit,
                insightsUsed: storedProfile?.insightsUsed ?? fallbackProfile.quota.insightsUsed,
                insightsLimit: storedProfile?.insightsLimit ?? fallbackProfile.quota.insightsLimit,
                periodResetsAt: storedProfile?.periodResetsAt ?? fallbackProfile.quota.periodResetsAt
            )

            let document = Document(
                schemaVersion: schemaVersion,
                exportedAt: now,
                source: "on_device_swiftdata",
                profile: profilePayload,
                entitlement: entitlementPayload,
                quota: quotaPayload,
                skills: skills.map {
                    SkillPayload(id: $0.id, name: $0.name, updatedAt: $0.updatedAt, deletedAt: $0.deletedAt)
                },
                books: books.map {
                    BookPayload(
                        id: $0.id,
                        title: $0.title,
                        author: $0.author,
                        publishedYear: $0.publishedYear,
                        pageCount: $0.pageCount,
                        currentPage: $0.currentPage,
                        progressPercent: $0.progressPercent,
                        status: $0.statusRaw,
                        skills: $0.skillNames,
                        startedAt: $0.startedAt,
                        finishedAt: $0.finishedAt,
                        createdAt: $0.createdAt,
                        updatedAt: $0.updatedAt,
                        deletedAt: $0.deletedAt
                    )
                },
                notes: notes.map {
                    let hasLocalFile = $0.localAudioPath.map { FileManager.default.fileExists(atPath: $0) } ?? false
                    return NotePayload(
                        id: $0.id,
                        bookID: $0.userBookID,
                        kind: $0.kindRaw,
                        content: $0.content,
                        aiSummary: $0.aiSummary,
                        audioDurationSec: $0.audioDurationSec,
                        audioSizeBytes: $0.audioSizeBytes,
                        hasLocalAudioFile: hasLocalFile,
                        transcriptionStatus: $0.transcriptionStatusRaw,
                        transcriptionError: $0.transcriptionError,
                        createdAt: $0.createdAt,
                        updatedAt: $0.updatedAt,
                        deletedAt: $0.deletedAt
                    )
                },
                quotes: quotes.map {
                    QuotePayload(
                        id: $0.id,
                        bookID: $0.userBookID,
                        text: $0.text,
                        location: $0.location,
                        note: $0.note,
                        createdAt: $0.createdAt,
                        updatedAt: $0.updatedAt,
                        deletedAt: $0.deletedAt
                    )
                },
                askNoteThreads: askNoteThreads.map {
                    AskNoteThreadPayload(
                        id: $0.id,
                        bookID: $0.userBookID,
                        title: $0.title,
                        createdAt: $0.createdAt,
                        updatedAt: $0.updatedAt,
                        deletedAt: $0.deletedAt
                    )
                },
                askNoteMessages: askNoteMessages.map {
                    AskNoteMessagePayload(
                        id: $0.id,
                        bookID: $0.userBookID,
                        threadID: $0.threadID,
                        role: $0.roleRaw,
                        text: $0.text,
                        directQuotes: $0.directQuotes,
                        relatedNoteIDs: $0.relatedNoteIDs,
                        insufficientNotes: $0.insufficientNotes,
                        createdAt: $0.createdAt,
                        updatedAt: $0.updatedAt,
                        deletedAt: $0.deletedAt
                    )
                },
                reflections: reflections.map {
                    ReflectionPayload(
                        id: $0.id,
                        bookID: $0.userBookID,
                        version: $0.version,
                        status: $0.statusRaw,
                        whatStayed: $0.whatStayed,
                        whereStuck: $0.whereStuck,
                        ahaMoments: $0.ahaMoments,
                        personalConnections: $0.personalConnections,
                        summaryShort: $0.summaryShort,
                        usesStructuredThemes: $0.usesStructuredThemes,
                        themes: $0.themes,
                        personalConnectionsAnswerID: $0.personalConnectionsAnswerID,
                        generatedAt: $0.generatedAt,
                        updatedAt: $0.updatedAt,
                        deletedAt: $0.deletedAt
                    )
                },
                reflectionActions: actions.map {
                    ActionPayload(
                        id: $0.id,
                        bookID: $0.userBookID,
                        reflectionID: $0.reflectionID,
                        text: $0.text,
                        isCompleted: $0.isCompleted,
                        completedAt: $0.completedAt,
                        isUserEdited: $0.isUserEdited,
                        confirmationState: $0.confirmationState.rawValue,
                        sortOrder: $0.sortOrder,
                        updatedAt: $0.updatedAt,
                        deletedAt: $0.deletedAt
                    )
                },
                reflectAnswers: reflectAnswers.map {
                    ReflectAnswerPayload(
                        id: $0.id,
                        bookID: $0.userBookID,
                        question: $0.question,
                        answer: $0.answer,
                        relatedNoteIDs: $0.relatedNoteIDs,
                        answeredAt: $0.answeredAt,
                        updatedAt: $0.updatedAt,
                        deletedAt: $0.deletedAt
                    )
                },
                insights: insights.map {
                    InsightPayload(
                        id: $0.id,
                        period: $0.periodRaw,
                        status: $0.statusRaw,
                        keyInsight: $0.keyInsight,
                        generatedAt: $0.generatedAt,
                        updatedAt: $0.updatedAt,
                        deletedAt: $0.deletedAt
                    )
                }
            )

            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(document)

            return DataExportArchive(
                jsonData: data,
                filename: exportFilename(for: now),
                exportedAt: now,
                schemaVersion: schemaVersion
            )
        } catch {
            throw .localStorageFailed("Could not build local data export: \(error.localizedDescription)")
        }
    }

    private static func exportFilename(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        return "reflection-read-export-\(formatter.string(from: date)).json"
    }
}
