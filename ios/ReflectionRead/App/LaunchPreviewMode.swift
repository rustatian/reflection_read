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
        case bookAskMyNotes = "bookasknotes"
        case bookQuotes = "bookquotes"
        case bookReflection = "bookreflection"
        case insights = "insights"
        case timeline = "timeline"
        case me = "me"
        case paywall = "paywall"

        var initialAuthState: AuthState {
            switch self {
            case .signIn:
                .signedOut
            case .consent:
                .signedIn(Self.sampleProfile(hasConsent: false))
            case .library, .addBook, .bookNotes, .bookAskMyNotes, .bookQuotes, .bookReflection, .insights, .timeline,
                .me, .paywall:
                .signedIn(Self.sampleProfile(hasConsent: true))
            }
        }

        var showsConsentSheet: Bool {
            self == .consent
        }

        var showsPaywallSheet: Bool {
            self == .paywall
        }

        var initialLibraryRoute: LibraryRoute? {
            switch self {
            case .addBook:
                .addBook
            case .bookNotes:
                .bookDetail(Self.sampleGiveAndTakeBookID, .notes)
            case .bookAskMyNotes:
                .bookAskMyNotes(Self.sampleGiveAndTakeBookID)
            case .bookQuotes:
                .bookDetail(Self.sampleGiveAndTakeBookID, .quotes)
            case .bookReflection:
                .bookDetail(Self.sampleGiveAndTakeBookID, .reflection)
            default:
                nil
            }
        }

        var opensTimeline: Bool {
            self == .timeline
        }

        var initialTab: AppTab {
            switch self {
            case .insights, .timeline: .insights
            case .me, .paywall: .me
            case .signIn, .consent, .library, .addBook, .bookNotes, .bookAskMyNotes, .bookQuotes, .bookReflection:
                .library
            }
        }

        @MainActor
        func seedPreviewData(into container: ModelContainer) {
            guard self != .signIn && self != .consent else { return }

            let context = container.mainContext
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = .current
            let currentYear = calendar.component(.year, from: Date())
            let janDate = calendar.date(from: DateComponents(year: currentYear, month: 1, day: 18)) ?? Date()
            let marDate = calendar.date(from: DateComponents(year: currentYear, month: 3, day: 12)) ?? Date()
            let junDate = calendar.date(from: DateComponents(year: currentYear, month: 6, day: 20)) ?? Date()
            let sepDate = calendar.date(from: DateComponents(year: currentYear, month: 9, day: 10)) ?? Date()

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
                    startedAt: marDate,
                    createdAt: marDate,
                    updatedAt: Date()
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
                    startedAt: sepDate,
                    createdAt: sepDate,
                    updatedAt: Date().addingTimeInterval(-3600)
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
                    skillNames: ["Psychology", "Wellbeing"],
                    notesCount: 6,
                    startedAt: junDate,
                    finishedAt: junDate,
                    createdAt: junDate,
                    updatedAt: junDate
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
                    skillNames: ["Leadership", "Productivity"],
                    notesCount: 9,
                    startedAt: janDate,
                    finishedAt: janDate,
                    createdAt: janDate,
                    updatedAt: janDate
                ),
            ]

            for book in books {
                context.insert(book)
            }

            let baseDate = Date()
            let sampleNotes = [
                LocalNote(
                    id: "01950000-0000-7000-8000-000000000201",
                    userBookID: Self.sampleGiveAndTakeBookID,
                    kind: .voice,
                    content:
                        "The idea of giving without seeing the immediate impact really resonates. It feels uncomfortable, but also very true in the long run.",
                    aiSummary: "Giving without immediate visible returns feels uncomfortable yet deeply meaningful.",
                    waveformPeaks: [
                        0.24, 0.52, 0.36, 0.80, 0.62, 0.94, 0.45, 0.72, 0.35, 0.88,
                        0.50, 0.66, 0.30, 0.84, 0.92, 0.58, 0.42, 0.74, 0.38, 0.64,
                        0.82, 0.48, 0.56, 0.28,
                    ],
                    audioDurationSec: 38,
                    audioSizeBytes: 152_000,
                    transcriptionStatus: .ready,
                    createdAt: baseDate.addingTimeInterval(-86_400 * 1),
                    updatedAt: baseDate.addingTimeInterval(-86_400 * 1),
                    syncSeq: 10
                ),
                LocalNote(
                    id: "01950000-0000-7000-8000-000000000202",
                    userBookID: Self.sampleGiveAndTakeBookID,
                    kind: .text,
                    content:
                        "Interesting thought: givers are not \"nice people\", but often the most strategic in the long term. I want to think about how this applies to my team.",
                    aiSummary: "Strategic giving creates long-term value for teams.",
                    transcriptionStatus: .ready,
                    createdAt: baseDate.addingTimeInterval(-86_400 * 3),
                    updatedAt: baseDate.addingTimeInterval(-86_400 * 3),
                    syncSeq: 9
                ),
                LocalNote(
                    id: "01950000-0000-7000-8000-000000000203",
                    userBookID: Self.sampleGiveAndTakeBookID,
                    kind: .voice,
                    content:
                        "I am a bit stuck on the part about \"boundaries for givers\". How do you stay open and generous without being taken advantage of?",
                    aiSummary: "Giving without boundaries can lead to burnout.",
                    waveformPeaks: [
                        0.30, 0.62, 0.44, 0.76, 0.88, 0.54, 0.36, 0.90, 0.68, 0.42,
                        0.74, 0.56, 0.86, 0.38, 0.64, 0.80, 0.50, 0.32, 0.70, 0.46,
                        0.60, 0.78, 0.40, 0.26,
                    ],
                    audioDurationSec: 29,
                    audioSizeBytes: 116_000,
                    transcriptionStatus: .ready,
                    createdAt: baseDate.addingTimeInterval(-86_400 * 5),
                    updatedAt: baseDate.addingTimeInterval(-86_400 * 5),
                    syncSeq: 8
                ),
            ]
            for note in sampleNotes {
                context.insert(note)
            }

            let sampleQuotes = [
                LocalQuote(
                    id: "01950000-0000-7000-8000-000000000251",
                    userBookID: Self.sampleGiveAndTakeBookID,
                    text: "Generosity creates value not only for others, but also for ourselves.",
                    location: "p. 112",
                    note: "Helpful frame for sustainable teamwork.",
                    createdAt: baseDate.addingTimeInterval(-86_400 * 2),
                    updatedAt: baseDate.addingTimeInterval(-86_400 * 2),
                    syncSeq: 10
                ),
                LocalQuote(
                    id: "01950000-0000-7000-8000-000000000252",
                    userBookID: Self.sampleGiveAndTakeBookID,
                    text: "A more generous mindset can make collaboration easier and more effective.",
                    location: "p. 176",
                    createdAt: baseDate.addingTimeInterval(-86_400 * 4),
                    updatedAt: baseDate.addingTimeInterval(-86_400 * 4),
                    syncSeq: 11
                ),
            ]
            for quote in sampleQuotes {
                context.insert(quote)
            }

            let reflectionID = "01950000-0000-7000-8000-000000000301"
            context.insert(
                LocalReflection(
                    id: reflectionID,
                    userBookID: Self.sampleGiveAndTakeBookID,
                    version: 1,
                    status: .ready,
                    whatStayed:
                        "You returned to the idea of giving without seeing the immediate impact. It feels both challenging and deeply meaningful for you.",
                    whereStuck:
                        "You are unsure how to stay generous and open while keeping healthy boundaries, especially in a leadership context.",
                    ahaMoments:
                        "Givers are not just \"nice people\" - they can be strategic and create long-term value. This reframes giving for you.",
                    personalConnections:
                        "This book triggers your ongoing question about how to build a culture of trust and collaboration in your team, and reminds you of past experiences where generosity paid off over time.",
                    summaryShort: "Balanced, boundary-aware generosity in leadership.",
                    sourceNotesWatermark: 10,
                    generatedAt: baseDate,
                    stale: false,
                    updatedAt: baseDate,
                    syncSeq: 12
                )
            )

            let sampleActions = [
                LocalReflectionAction(
                    id: "01950000-0000-7000-8000-000000000311",
                    userBookID: Self.sampleGiveAndTakeBookID,
                    reflectionID: reflectionID,
                    text: "Try a \"give first\" approach in one current project.",
                    isCompleted: true,
                    completedAt: baseDate,
                    confirmationState: .confirmed,
                    sortOrder: 0,
                    updatedAt: baseDate,
                    syncSeq: 13
                ),
                LocalReflectionAction(
                    id: "01950000-0000-7000-8000-000000000312",
                    userBookID: Self.sampleGiveAndTakeBookID,
                    reflectionID: reflectionID,
                    text: "Revisit and set clearer boundaries for myself and the team.",
                    isCompleted: false,
                    confirmationState: .confirmed,
                    sortOrder: 1,
                    updatedAt: baseDate,
                    syncSeq: 14
                ),
                LocalReflectionAction(
                    id: "01950000-0000-7000-8000-000000000313",
                    userBookID: Self.sampleGiveAndTakeBookID,
                    reflectionID: reflectionID,
                    text: "Share the key idea with my team at the next 1:1.",
                    isCompleted: false,
                    confirmationState: .confirmed,
                    sortOrder: 2,
                    updatedAt: baseDate,
                    syncSeq: 15
                ),
            ]
            for action in sampleActions {
                context.insert(action)
            }

            context.insert(
                LocalInsightSnapshot(
                    id: "01950000-0000-7000-8000-000000000401",
                    period: .year,
                    status: .ready,
                    keyInsight:
                        "Lately you are deeply exploring leadership, trust, and healthy boundaries - a sign of an important personal and professional shift.",
                    generatedAt: baseDate,
                    updatedAt: baseDate,
                    syncSeq: 20
                )
            )

            context.insert(
                LocalReaderProfile(
                    id: "01950000-0000-7000-8000-000000000001",
                    displayName: "Olga",
                    roleHeadline: "HR leader · Book lover · Lifelong learner",
                    bio:
                        "I read non-fiction books about people, leadership, work, psychology and mindfulness. I am curious, I like to reflect and turn insights into real actions.",
                    focusSkillNames: ["Leadership", "Human-centered work", "Psychology", "Habits", "Wellbeing"],
                    aiConsentAt: baseDate,
                    voiceMinutesUsed: 2.5,
                    voiceMinutesLimit: 5,
                    reflectionsUsed: 1,
                    reflectionsLimit: 2,
                    insightsUsed: 1,
                    insightsLimit: 2,
                    updatedAt: baseDate
                )
            )

            let earlierAskDate = baseDate.addingTimeInterval(-86_400 * 3)
            let boundariesThreadID = "01950000-0000-7000-8000-000000000491"
            let workThreadID = "01950000-0000-7000-8000-000000000492"
            let sampleAskThreads = [
                LocalAskNoteThread(
                    id: boundariesThreadID,
                    userBookID: Self.sampleGiveAndTakeBookID,
                    title: "What did I say about setting boundaries?",
                    createdAt: earlierAskDate,
                    updatedAt: earlierAskDate.addingTimeInterval(60),
                    syncSeq: 19
                ),
                LocalAskNoteThread(
                    id: workThreadID,
                    userBookID: Self.sampleGiveAndTakeBookID,
                    title: "How can I apply this idea at work?",
                    createdAt: baseDate.addingTimeInterval(-600),
                    updatedAt: baseDate.addingTimeInterval(-540),
                    syncSeq: 20
                ),
            ]
            for thread in sampleAskThreads {
                context.insert(thread)
            }

            let sampleAskMessages = [
                LocalAskNoteMessage(
                    id: "01950000-0000-7000-8000-000000000501",
                    userBookID: Self.sampleGiveAndTakeBookID,
                    threadID: boundariesThreadID,
                    role: .user,
                    text: "What did I say about setting boundaries?",
                    createdAt: earlierAskDate,
                    updatedAt: earlierAskDate,
                    syncSeq: 21
                ),
                LocalAskNoteMessage(
                    id: "01950000-0000-7000-8000-000000000502",
                    userBookID: Self.sampleGiveAndTakeBookID,
                    threadID: boundariesThreadID,
                    role: .assistant,
                    text:
                        "You noted uncertainty around staying open and generous without letting people take advantage of your time.",
                    directQuotes: [
                        AskBookNotesQuote(
                            noteID: "01950000-0000-7000-8000-000000000203",
                            quote: "How do you stay open and generous without being taken advantage of?"
                        )
                    ],
                    relatedNoteIDs: ["01950000-0000-7000-8000-000000000203"],
                    insufficientNotes: false,
                    createdAt: earlierAskDate.addingTimeInterval(60),
                    updatedAt: earlierAskDate.addingTimeInterval(60),
                    syncSeq: 22
                ),
                LocalAskNoteMessage(
                    id: "01950000-0000-7000-8000-000000000503",
                    userBookID: Self.sampleGiveAndTakeBookID,
                    threadID: workThreadID,
                    role: .user,
                    text: "How can I apply this idea at work?",
                    createdAt: baseDate.addingTimeInterval(-600),
                    updatedAt: baseDate.addingTimeInterval(-600),
                    syncSeq: 23
                ),
                LocalAskNoteMessage(
                    id: "01950000-0000-7000-8000-000000000504",
                    userBookID: Self.sampleGiveAndTakeBookID,
                    threadID: workThreadID,
                    role: .assistant,
                    text:
                        "You wanted to frame strategic giving around long-term value for your team rather than trying to say yes to every request.",
                    directQuotes: [
                        AskBookNotesQuote(
                            noteID: "01950000-0000-7000-8000-000000000202",
                            quote:
                                "Interesting thought: givers are not \"nice people\", but often the most strategic in the long term."
                        )
                    ],
                    relatedNoteIDs: ["01950000-0000-7000-8000-000000000202"],
                    insufficientNotes: false,
                    createdAt: baseDate.addingTimeInterval(-540),
                    updatedAt: baseDate.addingTimeInterval(-540),
                    syncSeq: 24
                ),
            ]
            for message in sampleAskMessages {
                context.insert(message)
            }

            try? context.save()
        }

        private static func sampleProfile(hasConsent: Bool) -> ReaderProfile {
            ReaderProfile(
                id: "01950000-0000-7000-8000-000000000001",
                aiConsentAt: hasConsent ? .now : nil,
                entitlement: EntitlementInfo(tier: .free, status: .active),
                quota: QuotaInfo(
                    voiceMinutesUsed: 2.5,
                    voiceMinutesLimit: 5,
                    reflectionsUsed: 1,
                    reflectionsLimit: 2,
                    insightsUsed: 1,
                    insightsLimit: 2
                ),
                updatedAt: .now
            )
        }
    }
#endif
