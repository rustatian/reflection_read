#if DEBUG
import Foundation
import ReflectionReadCore
import SwiftData

enum LaunchPreviewMode: String, Sendable {
    case signIn = "signin"
    case consent = "consent"
    case library = "library"
    case addBook = "addbook"
    case insights = "insights"
    case me = "me"

    var initialAuthState: AuthState {
        switch self {
        case .signIn:
            .signedOut
        case .consent:
            .signedIn(Self.sampleProfile(hasConsent: false))
        case .library, .addBook, .insights, .me:
            .signedIn(Self.sampleProfile(hasConsent: true))
        }
    }

    var showsConsentSheet: Bool {
        self == .consent
    }

    var opensAddBook: Bool {
        self == .addBook
    }

    var initialTab: AppTab {
        switch self {
        case .insights: .insights
        case .me: .me
        case .signIn, .consent, .library, .addBook: .library
        }
    }

    @MainActor
    func seedPreviewData(into container: ModelContainer) {
        guard self == .library || self == .addBook else { return }

        let context = container.mainContext
        let baseDate = Date()
        let books = [
            LocalBook(
                id: "01950000-0000-7000-8000-000000000101",
                title: "Give and Take",
                author: "Adam Grant",
                publishedYear: 2013,
                pageCount: 320,
                currentPage: 109,
                progressPercent: 34,
                status: .reading,
                skillNames: ["Leadership", "Collaboration"],
                notesCount: 12,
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
