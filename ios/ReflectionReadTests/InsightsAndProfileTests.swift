import Foundation
import ReflectionReadCore
import SwiftData
import Synchronization
import Testing
@testable import ReflectionRead

struct InsightsAndProfileTests {
    private struct ProfileValidationCase: Sendable, CustomTestStringConvertible {
        let name: String
        let displayName: String
        let roleHeadline: String
        let bio: String
        let focusSkills: [String]
        let expectedError: ProfileValidationError?

        var testDescription: String { name }
    }

    private struct ActionValidationCase: Sendable, CustomTestStringConvertible {
        let name: String
        let text: String
        let expectedError: ActionValidationError?

        var testDescription: String { name }
    }

    private static let profileCases: [ProfileValidationCase] = [
        ProfileValidationCase(
            name: "valid profile with trimmed fields and deduplicated focus skills",
            displayName: "  Olga  ",
            roleHeadline: "HR leader · Book lover",
            bio: "I read non-fiction books about leadership and habits.",
            focusSkills: ["Leadership", " leadership ", "Habits"],
            expectedError: nil
        ),
        ProfileValidationCase(
            name: "rejects empty display name",
            displayName: "   ",
            roleHeadline: "",
            bio: "",
            focusSkills: [],
            expectedError: .emptyDisplayName
        ),
        ProfileValidationCase(
            name: "rejects display name over 120 characters",
            displayName: String(repeating: "a", count: 121),
            roleHeadline: "",
            bio: "",
            focusSkills: [],
            expectedError: .displayNameTooLong
        ),
        ProfileValidationCase(
            name: "rejects headline over 160 characters",
            displayName: "Olga",
            roleHeadline: String(repeating: "h", count: 161),
            bio: "",
            focusSkills: [],
            expectedError: .headlineTooLong
        ),
        ProfileValidationCase(
            name: "rejects bio over 1000 characters",
            displayName: "Olga",
            roleHeadline: "",
            bio: String(repeating: "b", count: 1001),
            focusSkills: [],
            expectedError: .bioTooLong
        ),
        ProfileValidationCase(
            name: "rejects more than 20 focus skills",
            displayName: "Olga",
            roleHeadline: "",
            bio: "",
            focusSkills: (1...21).map { "Skill \($0)" },
            expectedError: .tooManyFocusSkills
        ),
        ProfileValidationCase(
            name: "rejects focus skill over 60 characters",
            displayName: "Olga",
            roleHeadline: "",
            bio: "",
            focusSkills: [String(repeating: "s", count: 61)],
            expectedError: .focusSkillTooLong
        ),
    ]

    private struct AppendFocusSkillCase: Sendable, CustomTestStringConvertible {
        let name: String
        let rawSkill: String
        let existing: [String]
        let expectedSkills: [String]?
        let expectedError: ProfileValidationError?

        var testDescription: String { name }
    }

    private static let appendSkillCases: [AppendFocusSkillCase] = [
        AppendFocusSkillCase(
            name: "appends trimmed focus skill",
            rawSkill: "  Psychology  ",
            existing: ["Leadership"],
            expectedSkills: ["Leadership", "Psychology"],
            expectedError: nil
        ),
        AppendFocusSkillCase(
            name: "deduplicates case-insensitively",
            rawSkill: " leadership ",
            existing: ["Leadership"],
            expectedSkills: ["Leadership"],
            expectedError: nil
        ),
        AppendFocusSkillCase(
            name: "rejects empty focus skill",
            rawSkill: "   ",
            existing: ["Leadership"],
            expectedSkills: nil,
            expectedError: .emptyFocusSkill
        ),
        AppendFocusSkillCase(
            name: "rejects focus skill over 60 characters",
            rawSkill: String(repeating: "s", count: 61),
            existing: [],
            expectedSkills: nil,
            expectedError: .focusSkillTooLong
        ),
        AppendFocusSkillCase(
            name: "rejects adding past 20 focus skills",
            rawSkill: "Extra",
            existing: (1...20).map { "Skill \($0)" },
            expectedSkills: nil,
            expectedError: .tooManyFocusSkills
        ),
    ]

    private static let actionCases: [ActionValidationCase] = [
        ActionValidationCase(name: "accepts valid trimmed action", text: "  Try give-first in next 1:1  ", expectedError: nil),
        ActionValidationCase(name: "rejects empty action", text: " \n ", expectedError: .emptyText),
        ActionValidationCase(name: "rejects action over 500 characters", text: String(repeating: "x", count: 501), expectedError: .textTooLong),
    ]

    @Test(arguments: profileCases)
    private func validatesProfileFormAgainstBackendLimits(_ testCase: ProfileValidationCase) {
        let result = ProfileFormValidator.validate(
            displayName: testCase.displayName,
            roleHeadline: testCase.roleHeadline,
            bio: testCase.bio,
            focusSkills: testCase.focusSkills
        )
        switch (result, testCase.expectedError) {
        case (.success, nil):
            break
        case let (.failure(error), expected?):
            #expect(error == expected)
        default:
            Issue.record("Unexpected profile validation outcome for \(testCase.name): \(result)")
        }
    }

    @Test(arguments: appendSkillCases)
    private func appendsFocusSkillAgainstBackendLimits(_ testCase: AppendFocusSkillCase) {
        let result = ProfileFormValidator.appendFocusSkill(testCase.rawSkill, to: testCase.existing)
        switch (result, testCase.expectedSkills, testCase.expectedError) {
        case let (.success(skills), expected?, nil):
            #expect(skills == expected)
        case let (.failure(error), nil, expected?):
            #expect(error == expected)
        default:
            Issue.record("Unexpected appendFocusSkill outcome for \(testCase.name): \(result)")
        }
    }

    @Test(arguments: actionCases)
    private func validatesActionTextAgainstBackendLimits(_ testCase: ActionValidationCase) {
        let result = ActionFormValidator.validate(text: testCase.text)
        switch (result, testCase.expectedError) {
        case (.success, nil):
            break
        case let (.failure(error), expected?):
            #expect(error == expected)
        default:
            Issue.record("Unexpected action validation outcome for \(testCase.name): \(result)")
        }
    }

    @Test
    func localInsightsCalculatorComputesTotalsThemesAndTimelineAndReflectsCheckedAction() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = calendar.date(from: DateComponents(year: 2026, month: 10, day: 15))!
        let jan2026 = calendar.date(from: DateComponents(year: 2026, month: 1, day: 20))!
        let sep2026 = calendar.date(from: DateComponents(year: 2026, month: 9, day: 12))!
        let old2024 = calendar.date(from: DateComponents(year: 2024, month: 5, day: 1))!

        let books = [
            LocalBook(
                id: "01950000-0000-7000-8000-000000000601",
                title: "Deep Work",
                author: "Cal Newport",
                pageCount: 304,
                currentPage: 304,
                progressPercent: 100,
                status: .read,
                skillNames: ["Focus", "Productivity"],
                finishedAt: jan2026,
                createdAt: jan2026,
                updatedAt: jan2026
            ),
            LocalBook(
                id: "01950000-0000-7000-8000-000000000602",
                title: "Give and Take",
                author: "Adam Grant",
                pageCount: 320,
                currentPage: 160,
                progressPercent: 50,
                status: .reading,
                skillNames: ["Leadership", "Focus"],
                startedAt: sep2026,
                createdAt: sep2026,
                updatedAt: sep2026
            ),
            LocalBook(
                id: "01950000-0000-7000-8000-000000000603",
                title: "Old Book",
                author: "Author",
                pageCount: 200,
                currentPage: 200,
                progressPercent: 100,
                status: .read,
                skillNames: ["History"],
                finishedAt: old2024,
                createdAt: old2024,
                updatedAt: old2024
            ),
            LocalBook(
                id: "01950000-0000-7000-8000-000000000604",
                title: "Want To Read Book",
                author: "Planned Author",
                pageCount: 400,
                currentPage: 0,
                progressPercent: 0,
                status: .wantToRead,
                skillNames: ["Fiction"],
                createdAt: sep2026,
                updatedAt: sep2026
            ),
        ]

        let actions = [
            LocalReflectionAction(
                id: "01950000-0000-7000-8000-000000000611",
                userBookID: books[0].id,
                text: "Schedule deep work blocks",
                isCompleted: true,
                completedAt: sep2026,
                updatedAt: sep2026
            ),
            LocalReflectionAction(
                id: "01950000-0000-7000-8000-000000000612",
                userBookID: books[1].id,
                text: "Pending action",
                isCompleted: false,
                updatedAt: sep2026
            ),
        ]

        let yearOverview = InsightsLocalCalculator.compute(
            books: books,
            actions: actions,
            snapshot: nil,
            period: .year,
            year: 2026,
            now: now,
            calendar: calendar
        )

        #expect(yearOverview.totals.books == 1)
        #expect(yearOverview.totals.pages == 304)
        #expect(yearOverview.totals.actionsCompleted == 1)
        #expect(yearOverview.themes.map(\.name) == ["Focus", "Leadership", "Productivity"])
        #expect(yearOverview.themes.map(\.percentage) == [50, 25, 25])
        #expect(yearOverview.timeline.count == 2)
        #expect(yearOverview.timeline.map(\.month) == [9, 1])

        let allTimeOverview = InsightsLocalCalculator.compute(
            books: books,
            actions: actions,
            snapshot: nil,
            period: .all,
            year: 2026,
            now: now,
            calendar: calendar
        )
        #expect(allTimeOverview.totals.books == 2)
        #expect(allTimeOverview.totals.pages == 504)
    }

    @Test
    func insightsMergePreservesOfflineUncheckedActionsAndDeletedBooks() {
        let remote = InsightsOverviewDTO(
            period: .year,
            year: 2026,
            totals: InsightsTotalsDTO(books: 2, pages: 500, actionsCompleted: 1),
            themes: [ThemeShareDTO(skillID: "1", name: "Focus", percentage: 100, bookCount: 2)],
            timeline: [
                TimelineEntryDTO(year: 2026, month: 9, userBookID: "b1", title: "Book 1", author: "A", status: .read),
            ],
            snapshot: InsightSnapshotDTO(id: "s1", period: .year, status: .ready, keyInsight: "Server insight", syncSeq: 20)
        )
        let localAfterOfflineDeleteAndUncheck = InsightsOverviewDTO(
            period: .year,
            year: 2026,
            totals: InsightsTotalsDTO(books: 0, pages: 0, actionsCompleted: 0),
            themes: [],
            timeline: [],
            snapshot: InsightSnapshotDTO(id: "s1", period: .year, status: .ready, keyInsight: "Older", syncSeq: 10)
        )

        let merged = InsightsLocalCalculator.merge(remote: remote, local: localAfterOfflineDeleteAndUncheck)
        #expect(merged.totals.books == 0)
        #expect(merged.totals.pages == 0)
        #expect(merged.totals.actionsCompleted == 0)
        #expect(merged.themes.isEmpty)
        #expect(merged.timeline.isEmpty)
        #expect(merged.snapshot?.keyInsight == "Server insight")

        let coldStartMerged = InsightsLocalCalculator.merge(
            remote: remote,
            local: localAfterOfflineDeleteAndUncheck,
            preferLocalAnalytics: false
        )
        #expect(coldStartMerged.totals.books == 2)
        #expect(coldStartMerged.totals.actionsCompleted == 1)
        #expect(coldStartMerged.themes.count == 1)
        #expect(coldStartMerged.timeline.count == 1)
    }

    @Test
    @MainActor
    func deleteAccountDeletesRemoteClearsKeychainWipesLocalDataAndSignsOut() async throws {
        let profile = ReaderProfile(
            id: "01950000-0000-7000-8000-000000000001",
            displayName: "Olga",
            entitlement: EntitlementInfo(tier: .pro, status: .active)
        )
        let tokenStore = AppTestTokenStore(
            initialTokens: AuthTokens(
                accessToken: "jwt-access",
                refreshToken: "refresh-token",
                accessTokenExpiresAt: Date().addingTimeInterval(900)
            )
        )
        let authClient = AppMockAuthClient()
        let tokenCoordinator = SessionTokenCoordinator(tokenStore: tokenStore, authClient: authClient)
        let remoteDeleted = Mutex(false)
        let localWiped = Mutex(false)

        let store = AuthSessionStore(
            authClient: authClient,
            tokenCoordinator: tokenCoordinator,
            initialState: .signedIn(profile),
            onClearLocalData: {
                localWiped.withLock { $0 = true }
            }
        )

        let error = await store.deleteAccount {
            remoteDeleted.withLock { $0 = true }
        }

        #expect(error == nil)
        #expect(remoteDeleted.withLock { $0 } == true)
        #expect(localWiped.withLock { $0 } == true)
        #expect(try tokenStore.loadTokens() == nil)
        #expect(store.state == .signedOut)
    }

    @Test
    @MainActor
    func deleteAccountIgnoresConcurrentUnauthenticatedSessionResetWhileDeleting() async throws {
        let profile = ReaderProfile(id: "01950000-0000-7000-8000-000000000001", displayName: "Olga")
        let tokenStore = AppTestTokenStore(
            initialTokens: AuthTokens(
                accessToken: "jwt-access",
                refreshToken: "refresh-token",
                accessTokenExpiresAt: Date().addingTimeInterval(900)
            )
        )
        let authClient = AppMockAuthClient()
        let tokenCoordinator = SessionTokenCoordinator(tokenStore: tokenStore, authClient: authClient)
        let localWiped = Mutex(false)

        let store = AuthSessionStore(
            authClient: authClient,
            tokenCoordinator: tokenCoordinator,
            initialState: .signedIn(profile),
            onClearLocalData: {
                localWiped.withLock { $0 = true }
            }
        )

        let error = await store.deleteAccount { () async throws(APIError) in
            await store.handleUnauthenticatedSession()
            throw .unavailable("Transient revocation failure")
        }

        #expect(error != nil)
        #expect(localWiped.withLock { $0 } == false)
        #expect(store.state == .signedIn(profile))
    }
}
