#if DEBUG
import Foundation
import ReflectionReadCore
import SwiftData

enum LaunchPreviewMode: String, Sendable {
    static let sampleGiveAndTakeBookID = "01950000-0000-7000-8000-000000000101"

    case signIn = "signin"
    case consent = "consent"
    case library = "library"
    case addBook = "addbook"
    case bookNotes = "booknotes"
    case insights = "insights"
    case me = "me"

    var initialAuthState: AuthState {
        switch self {
        case .signIn:
            .signedOut
        case .consent:
            .signedIn(Self.sampleProfile(hasConsent: false))
        case .library, .addBook, .bookNotes, .insights, .me:
            .signedIn(Self.sampleProfile(hasConsent: true))
        }
    }

    var showsConsentSheet: Bool {
        self == .consent
    }

    var initialLibraryRoute: LibraryRoute? {
        switch self {
        case .addBook:
            .addBook
        case .bookNotes:
            .bookDetail(Self.sampleGiveAndTakeBookID)
        default:
            nil
        }
    }

    var initialTab: AppTab {
        switch self {
        case .insights: .insights
        case .me: .me
        case .signIn, .consent, .library, .addBook, .bookNotes: .library
        }
    }

    @MainActor
    func seedPreviewData(into container: ModelContainer) {
        guard self == .library || self == .addBook || self == .bookNotes else { return }

        let context = container.mainContext
        let baseDate = Date()
        let books = [
            LocalBook(
                id: Self.sampleGiveAndTakeBookID,
                title: "Give and Take",
                author: "Adam Grant",
                publishedYear: 2013,
                pageCount: 320,
                currentPage: 109,
                progressPercent: 34,
                status: .reading,
                skillNames: ["Leadership", "Collaboration"],
                notesCount: 3,
                createdAt: baseDate.addingTimeInterval(-86_400 * 14),
                updatedAt: baseDate
            ),
            LocalBook(
                id: "01950000-0000-7000-8000-000000000102",
                title: "Atomic Habits",
                author: "James Clear",
                publishedYear: 2018,
                pageCount: 320,
                currentPage: 230,
                progressPercent: 72,
                status: .reading,
                skillNames: ["Habits", "Productivity"],
                notesCount: 8,
                createdAt: baseDate.addingTimeInterval(-86_400 * 21),
                updatedAt: baseDate.addingTimeInterval(-3600)
            ),
            LocalBook(
                id: "01950000-0000-7000-8000-000000000103",
                title: "The Psychology of Money",
                author: "Morgan Housel",
                publishedYear: 2020,
                pageCount: 256,
                currentPage: 256,
                progressPercent: 100,
                status: .read,
                skillNames: ["Mindset", "Finance"],
                notesCount: 6,
                createdAt: baseDate.addingTimeInterval(-86_400 * 45),
                updatedAt: baseDate.addingTimeInterval(-86_400 * 5)
            ),
            LocalBook(
                id: "01950000-0000-7000-8000-000000000104",
                title: "Deep Work",
                author: "Cal Newport",
                publishedYear: 2016,
                pageCount: 304,
                currentPage: 304,
                progressPercent: 100,
                status: .read,
                skillNames: ["Focus", "Productivity"],
                notesCount: 9,
                createdAt: baseDate.addingTimeInterval(-86_400 * 60),
                updatedAt: baseDate.addingTimeInterval(-86_400 * 12)
            ),
        ]

        for book in books {
            context.insert(book)
        }

        let sampleNotes = [
            LocalNote(
                id: "01950000-0000-7000-8000-000000000201",
                userBookID: Self.sampleGiveAndTakeBookID,
                kind: .voice,
                content: "The idea of giving without seeing the immediate impact really resonates. It feels uncomfortable, but also very true in the long run.",
                waveformPeaks: [
                    0.24, 0.52, 0.36, 0.80, 0.62, 0.94, 0.45, 0.72, 0.35, 0.88,
                    0.50, 0.66, 0.30, 0.84, 0.92, 0.58, 0.42, 0.74, 0.38, 0.64,
                    0.82, 0.48, 0.56, 0.28,
                ],
                audioDurationSec: 38,
                audioSizeBytes: 152_000,
                transcriptionStatus: .ready,
                createdAt: baseDate.addingTimeInterval(-86_400 * 1),
                updatedAt: baseDate.addingTimeInterval(-86_400 * 1)
            ),
            LocalNote(
                id: "01950000-0000-7000-8000-000000000202",
                userBookID: Self.sampleGiveAndTakeBookID,
                kind: .text,
                content: "Interesting thought: givers are not \"nice people\", but often the most strategic in the long term. I want to think about how this applies to my team.",
                transcriptionStatus: .ready,
                createdAt: baseDate.addingTimeInterval(-86_400 * 3),
                updatedAt: baseDate.addingTimeInterval(-86_400 * 3)
            ),
            LocalNote(
                id: "01950000-0000-7000-8000-000000000203",
                userBookID: Self.sampleGiveAndTakeBookID,
                kind: .voice,
                content: "I am a bit stuck on the part about \"boundaries for givers\". How do you stay open and generous without being taken advantage of?",
                waveformPeaks: [
                    0.30, 0.62, 0.44, 0.76, 0.88, 0.54, 0.36, 0.90, 0.68, 0.42,
                    0.74, 0.56, 0.86, 0.38, 0.64, 0.80, 0.50, 0.32, 0.70, 0.46,
                    0.60, 0.78, 0.40, 0.26,
                ],
                audioDurationSec: 29,
                audioSizeBytes: 116_000,
                transcriptionStatus: .ready,
                createdAt: baseDate.addingTimeInterval(-86_400 * 5),
                updatedAt: baseDate.addingTimeInterval(-86_400 * 5)
            ),
        ]

        for note in sampleNotes {
            context.insert(note)
        }

        try? context.save()
    }

    private static func sampleProfile(hasConsent: Bool) -> ReaderProfile {
        ReaderProfile(
            id: "01950000-0000-7000-8000-000000000001",
            displayName: "Olga",
            roleHeadline: "HR leader · Book lover · Lifelong learner",
            bio: "I read non-fiction books about people, leadership, work, psychology and mindfulness. I am curious, I like to reflect and turn insights into real actions.",
            focusSkills: [
                UserSkillInfo(id: "s1", name: "Leadership", updatedAt: .now),
                UserSkillInfo(id: "s2", name: "Human-centered work", updatedAt: .now),
                UserSkillInfo(id: "s3", name: "Psychology", updatedAt: .now),
                UserSkillInfo(id: "s4", name: "Habits", updatedAt: .now),
                UserSkillInfo(id: "s5", name: "Wellbeing", updatedAt: .now),
            ],
            aiConsentAt: hasConsent ? .now : nil,
            entitlement: EntitlementInfo(tier: .free, status: .active),
            quota: QuotaInfo(
                voiceMinutesUsed: 3.5,
                voiceMinutesLimit: 10,
                reflectionsUsed: 1,
                reflectionsLimit: 2
            ),
            updatedAt: .now
        )
    }
}
#endif
