#if DEBUG
import Foundation
import ReflectionReadCore

enum LaunchPreviewMode: String, Sendable {
    case signIn = "signin"
    case consent = "consent"
    case library = "library"
    case insights = "insights"
    case me = "me"

    var initialAuthState: AuthState {
        switch self {
        case .signIn:
            .signedOut
        case .consent:
            .signedIn(Self.sampleProfile(hasConsent: false))
        case .library, .insights, .me:
            .signedIn(Self.sampleProfile(hasConsent: true))
        }
    }

    var showsConsentSheet: Bool {
        self == .consent
    }

    var initialTab: AppTab {
        switch self {
        case .insights: .insights
        case .me: .me
        case .signIn, .consent, .library: .library
        }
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
