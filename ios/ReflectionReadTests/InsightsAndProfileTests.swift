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
        let expectedDisplayName: String?
        let expectedRoleHeadline: String?
        let expectedBio: String?
        let expectedFocusSkills: [String]?
        let expectedError: ProfileValidationError?

        init(
            name: String,
            displayName: String,
            roleHeadline: String,
            bio: String,
            focusSkills: [String],
            expectedDisplayName: String? = nil,
            expectedRoleHeadline: String? = nil,
            expectedBio: String? = nil,
            expectedFocusSkills: [String]? = nil,
            expectedError: ProfileValidationError? = nil
        ) {
            self.name = name
            self.displayName = displayName
            self.roleHeadline = roleHeadline
            self.bio = bio
            self.focusSkills = focusSkills
            self.expectedDisplayName = expectedDisplayName
            self.expectedRoleHeadline = expectedRoleHeadline
            self.expectedBio = expectedBio
            self.expectedFocusSkills = expectedFocusSkills
            self.expectedError = expectedError
        }

        var testDescription: String { name }
    }

    private struct ActionValidationCase: Sendable, CustomTestStringConvertible {
        let name: String
        let text: String
        let expectedText: String?
        let expectedError: ActionValidationError?

        var testDescription: String { name }
    }

    private static let profileCases: [ProfileValidationCase] = [
        ProfileValidationCase(
            name: "valid profile with trimmed fields and deduplicated focus skills",
            displayName: "  Olga  ",
            roleHeadline: "  HR leader · Book lover  ",
            bio: "  I read non-fiction books about leadership and habits.  ",
            focusSkills: ["Leadership", " leadership ", "Habits"],
            expectedDisplayName: "Olga",
            expectedRoleHeadline: "HR leader · Book lover",
            expectedBio: "I read non-fiction books about leadership and habits.",
            expectedFocusSkills: ["Leadership", "Habits"]
        ),
        ProfileValidationCase(
            name: "blank optional headline and bio normalize to nil",
            displayName: "Olga",
            roleHeadline: "   \n ",
            bio: "\t ",
            focusSkills: [],
            expectedDisplayName: "Olga",
            expectedRoleHeadline: nil,
            expectedBio: nil,
            expectedFocusSkills: []
        ),
        ProfileValidationCase(
            name: "accepts exact maximum profile field lengths and 20 focus skills",
            displayName: String(repeating: "a", count: 120),
            roleHeadline: String(repeating: "h", count: 160),
            bio: String(repeating: "b", count: 1_000),
            focusSkills: (1...19).map { "Skill \($0)" } + [String(repeating: "s", count: 60)],
            expectedDisplayName: String(repeating: "a", count: 120),
            expectedRoleHeadline: String(repeating: "h", count: 160),
            expectedBio: String(repeating: "b", count: 1_000),
            expectedFocusSkills: (1...19).map { "Skill \($0)" } + [String(repeating: "s", count: 60)]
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
        ActionValidationCase(
            name: "accepts valid trimmed action",
            text: "  Try give-first in next 1:1  ",
            expectedText: "Try give-first in next 1:1",
            expectedError: nil
        ),
        ActionValidationCase(
            name: "accepts exact 500-scalar action",
            text: String(repeating: "x", count: ActionFormValidator.maxActionLength),
            expectedText: String(repeating: "x", count: ActionFormValidator.maxActionLength),
            expectedError: nil
        ),
        ActionValidationCase(
            name: "accepts multi-scalar emoji within 500-scalar budget",
            text: String(repeating: "👨‍👩‍👧‍👦", count: 71),
            expectedText: String(repeating: "👨‍👩‍👧‍👦", count: 71),
            expectedError: nil
        ),
        ActionValidationCase(
            name: "rejects multi-scalar emoji exceeding 500-scalar budget",
            text: String(repeating: "👨‍👩‍👧‍👦", count: 72),
            expectedText: nil,
            expectedError: .textTooLong
        ),
        ActionValidationCase(name: "rejects empty action", text: " \n ", expectedText: nil, expectedError: .emptyText),
        ActionValidationCase(
            name: "rejects action over 500 characters", text: String(repeating: "x", count: 501), expectedText: nil,
            expectedError: .textTooLong),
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
        case let (.success(validated), nil):
            #expect(validated.displayName == testCase.expectedDisplayName)
            #expect(validated.roleHeadline == testCase.expectedRoleHeadline)
            #expect(validated.bio == testCase.expectedBio)
            #expect(validated.focusSkills == testCase.expectedFocusSkills)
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
        case let (.success(trimmed), nil):
            #expect(trimmed == testCase.expectedText)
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
        #expect(yearOverview.totals.pages == 464)
        #expect(yearOverview.totals.actionsCompleted == 1)
        #expect(yearOverview.themes.map(\.name) == ["Focus", "Leadership", "Productivity"])
        #expect(yearOverview.themes.map(\.percentage) == [50, 25, 25])

        let timeline2026 = InsightsLocalCalculator.timeline(books: books, year: 2026, calendar: calendar)
        #expect(timeline2026.count == 2)
        #expect(timeline2026.map(\.month) == [9, 1])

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
        #expect(allTimeOverview.totals.pages == 664)
    }

    @Test
    func localInsightsCalculatorDistributesLargestRemainderAndExcludesDeletedBookActions() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 10, day: 15)))

        let deletedBookID = "01950000-0000-7000-8000-000000000624"
        let books = [
            LocalBook(
                id: "01950000-0000-7000-8000-000000000621",
                title: "Book A",
                author: "Author A",
                status: .read,
                skillNames: ["Alpha"],
                finishedAt: now,
                createdAt: now,
                updatedAt: now
            ),
            LocalBook(
                id: "01950000-0000-7000-8000-000000000622",
                title: "Book B",
                author: "Author B",
                status: .read,
                skillNames: ["Beta"],
                finishedAt: now,
                createdAt: now,
                updatedAt: now
            ),
            LocalBook(
                id: "01950000-0000-7000-8000-000000000623",
                title: "Book C",
                author: "Author C",
                status: .read,
                skillNames: ["Gamma"],
                finishedAt: now,
                createdAt: now,
                updatedAt: now
            ),
            LocalBook(
                id: deletedBookID,
                title: "Deleted Book",
                author: "Author D",
                status: .read,
                skillNames: ["DeletedTheme"],
                finishedAt: now,
                createdAt: now,
                updatedAt: now,
                deletedAt: now
            ),
        ]

        let actions = [
            LocalReflectionAction(
                id: "01950000-0000-7000-8000-000000000631",
                userBookID: books[0].id,
                text: "Active book action",
                isCompleted: true,
                completedAt: now,
                updatedAt: now
            ),
            LocalReflectionAction(
                id: "01950000-0000-7000-8000-000000000632",
                userBookID: deletedBookID,
                text: "Action on soft-deleted book",
                isCompleted: true,
                completedAt: now,
                updatedAt: now
            ),
        ]

        let overview = InsightsLocalCalculator.compute(
            books: books,
            actions: actions,
            snapshot: nil,
            period: .year,
            year: 2026,
            now: now,
            calendar: calendar
        )

        #expect(overview.themes.map(\.name) == ["Alpha", "Beta", "Gamma"])
        #expect(overview.themes.map(\.percentage) == [34, 33, 33])
        #expect(overview.themes.reduce(0) { $0 + $1.percentage } == 100)
        #expect(overview.totals.actionsCompleted == 1)
    }

    private struct CalendarDay: Sendable {
        let year: Int
        let month: Int
        let day: Int
    }

    private struct PagesReadCase: Sendable, CustomTestStringConvertible {
        let name: String
        let status: ReadingStatusValue
        let pageCount: Int?
        let currentPage: Int
        let startedAt: CalendarDay?
        let finishedAt: CalendarDay?
        let updatedAt: CalendarDay
        let deletedAt: CalendarDay?
        let period: InsightsPeriodValue
        let expectedBooks: Int
        let expectedPages: Int

        var testDescription: String { name }
    }

    private static let pagesReadCases: [PagesReadCase] = [
        PagesReadCase(
            name: "single reading book with over 200 pages counts currentPage in year",
            status: .reading,
            pageCount: 336,
            currentPage: 204,
            startedAt: CalendarDay(year: 2026, month: 10, day: 1),
            finishedAt: nil,
            updatedAt: CalendarDay(year: 2026, month: 10, day: 15),
            deletedAt: nil,
            period: .year,
            expectedBooks: 0,
            expectedPages: 204
        ),
        PagesReadCase(
            name: "reading book started last year with progress updated recently counts in threeMonths",
            status: .reading,
            pageCount: 336,
            currentPage: 204,
            startedAt: CalendarDay(year: 2025, month: 11, day: 15),
            finishedAt: nil,
            updatedAt: CalendarDay(year: 2026, month: 10, day: 15),
            deletedAt: nil,
            period: .threeMonths,
            expectedBooks: 0,
            expectedPages: 204
        ),
        PagesReadCase(
            name: "stale reading book last updated in prior year excluded from current year",
            status: .reading,
            pageCount: 336,
            currentPage: 120,
            startedAt: CalendarDay(year: 2024, month: 5, day: 1),
            finishedAt: nil,
            updatedAt: CalendarDay(year: 2024, month: 5, day: 10),
            deletedAt: nil,
            period: .year,
            expectedBooks: 0,
            expectedPages: 0
        ),
        PagesReadCase(
            name: "stale reading book last updated in prior year included in all-time period",
            status: .reading,
            pageCount: 336,
            currentPage: 120,
            startedAt: CalendarDay(year: 2024, month: 5, day: 1),
            finishedAt: nil,
            updatedAt: CalendarDay(year: 2024, month: 5, day: 10),
            deletedAt: nil,
            period: .all,
            expectedBooks: 0,
            expectedPages: 120
        ),
        PagesReadCase(
            name: "reading book without total pageCount counts currentPage",
            status: .reading,
            pageCount: nil,
            currentPage: 215,
            startedAt: CalendarDay(year: 2026, month: 10, day: 1),
            finishedAt: nil,
            updatedAt: CalendarDay(year: 2026, month: 10, day: 15),
            deletedAt: nil,
            period: .year,
            expectedBooks: 0,
            expectedPages: 215
        ),
        PagesReadCase(
            name: "reading book clamps currentPage above pageCount",
            status: .reading,
            pageCount: 300,
            currentPage: 350,
            startedAt: CalendarDay(year: 2026, month: 10, day: 1),
            finishedAt: nil,
            updatedAt: CalendarDay(year: 2026, month: 10, day: 15),
            deletedAt: nil,
            period: .year,
            expectedBooks: 0,
            expectedPages: 300
        ),
        PagesReadCase(
            name: "read book without pageCount falls back to currentPage",
            status: .read,
            pageCount: nil,
            currentPage: 240,
            startedAt: nil,
            finishedAt: CalendarDay(year: 2026, month: 9, day: 12),
            updatedAt: CalendarDay(year: 2026, month: 9, day: 12),
            deletedAt: nil,
            period: .year,
            expectedBooks: 1,
            expectedPages: 240
        ),
        PagesReadCase(
            name: "read book with pageCount and zero currentPage counts full pageCount",
            status: .read,
            pageCount: 320,
            currentPage: 0,
            startedAt: nil,
            finishedAt: CalendarDay(year: 2026, month: 9, day: 12),
            updatedAt: CalendarDay(year: 2026, month: 9, day: 12),
            deletedAt: nil,
            period: .year,
            expectedBooks: 1,
            expectedPages: 320
        ),
        PagesReadCase(
            name: "wantToRead book contributes zero pages even with non-zero currentPage",
            status: .wantToRead,
            pageCount: 400,
            currentPage: 90,
            startedAt: nil,
            finishedAt: nil,
            updatedAt: CalendarDay(year: 2026, month: 10, day: 15),
            deletedAt: nil,
            period: .all,
            expectedBooks: 0,
            expectedPages: 0
        ),
        PagesReadCase(
            name: "soft-deleted reading book contributes zero pages",
            status: .reading,
            pageCount: 320,
            currentPage: 210,
            startedAt: nil,
            finishedAt: nil,
            updatedAt: CalendarDay(year: 2026, month: 10, day: 15),
            deletedAt: CalendarDay(year: 2026, month: 10, day: 15),
            period: .all,
            expectedBooks: 0,
            expectedPages: 0
        ),
    ]

    @Test(arguments: pagesReadCases)
    private func computesPagesReadAcrossReadingStatusesAndPeriods(_ testCase: PagesReadCase) throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))

        func makeDate(_ day: CalendarDay) throws -> Date {
            try #require(calendar.date(from: DateComponents(year: day.year, month: day.month, day: day.day)))
        }

        let now = try makeDate(CalendarDay(year: 2026, month: 10, day: 15))
        let updatedAt = try makeDate(testCase.updatedAt)
        let book = LocalBook(
            id: "01950000-0000-7000-8000-000000000699",
            title: "Give and Take",
            author: "Adam Grant",
            pageCount: testCase.pageCount,
            currentPage: testCase.currentPage,
            status: testCase.status,
            startedAt: try testCase.startedAt.map(makeDate),
            finishedAt: try testCase.finishedAt.map(makeDate),
            createdAt: updatedAt,
            updatedAt: updatedAt,
            deletedAt: try testCase.deletedAt.map(makeDate)
        )

        let overview = InsightsLocalCalculator.compute(
            books: [book],
            actions: [],
            snapshot: nil,
            period: testCase.period,
            year: 2026,
            now: now,
            calendar: calendar
        )
        #expect(overview.totals.books == testCase.expectedBooks)
        #expect(overview.totals.pages == testCase.expectedPages)
    }

    @Test
    @MainActor
    func deleteAccountDeletesRemoteClearsKeychainWipesLocalDataAndSignsOut() async throws {
        let profile = ReaderProfile(
            id: "01950000-0000-7000-8000-000000000001",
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
        let profile = ReaderProfile(id: "01950000-0000-7000-8000-000000000001")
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

    private struct AvatarLoadKeyCase: Sendable, CustomTestStringConvertible {
        let name: String
        let localPath: String?
        let blobID: String?
        let transfersEnabled: Bool
        let localFileMissing: Bool
        let expectedLocalPath: String
        let expectedRemoteBlobID: String?

        var testDescription: String { name }
    }

    private static let avatarLoadKeyCases: [AvatarLoadKeyCase] = [
        AvatarLoadKeyCase(
            name: "cached local avatar ignores transfers enabled",
            localPath: "/tmp/avatar.jpg",
            blobID: "blob-1",
            transfersEnabled: true,
            localFileMissing: false,
            expectedLocalPath: "/tmp/avatar.jpg",
            expectedRemoteBlobID: nil
        ),
        AvatarLoadKeyCase(
            name: "cached local avatar ignores transfers disabled",
            localPath: "/tmp/avatar.jpg",
            blobID: "blob-1",
            transfersEnabled: false,
            localFileMissing: false,
            expectedLocalPath: "/tmp/avatar.jpg",
            expectedRemoteBlobID: nil
        ),
        AvatarLoadKeyCase(
            name: "missing local file skips remote download while transfers are off",
            localPath: "/tmp/avatar.jpg",
            blobID: "blob-1",
            transfersEnabled: false,
            localFileMissing: true,
            expectedLocalPath: "/tmp/avatar.jpg",
            expectedRemoteBlobID: nil
        ),
        AvatarLoadKeyCase(
            name: "missing local file requests remote download when transfers turn on",
            localPath: "/tmp/avatar.jpg",
            blobID: "blob-1",
            transfersEnabled: true,
            localFileMissing: true,
            expectedLocalPath: "/tmp/avatar.jpg",
            expectedRemoteBlobID: "blob-1"
        ),
        AvatarLoadKeyCase(
            name: "missing local and remote avatar ignores transfers enabled",
            localPath: nil,
            blobID: nil,
            transfersEnabled: true,
            localFileMissing: false,
            expectedLocalPath: "",
            expectedRemoteBlobID: nil
        ),
        AvatarLoadKeyCase(
            name: "missing local and remote avatar ignores transfers disabled",
            localPath: nil,
            blobID: nil,
            transfersEnabled: false,
            localFileMissing: false,
            expectedLocalPath: "",
            expectedRemoteBlobID: nil
        ),
        AvatarLoadKeyCase(
            name: "remote-only avatar skips download while transfers are off",
            localPath: nil,
            blobID: "blob-1",
            transfersEnabled: false,
            localFileMissing: false,
            expectedLocalPath: "",
            expectedRemoteBlobID: nil
        ),
        AvatarLoadKeyCase(
            name: "remote-only avatar requests download when transfers turn on",
            localPath: nil,
            blobID: "blob-1",
            transfersEnabled: true,
            localFileMissing: false,
            expectedLocalPath: "",
            expectedRemoteBlobID: "blob-1"
        ),
        AvatarLoadKeyCase(
            name: "empty strings normalize to no remote download",
            localPath: "",
            blobID: "",
            transfersEnabled: true,
            localFileMissing: false,
            expectedLocalPath: "",
            expectedRemoteBlobID: nil
        ),
    ]

    @Test(arguments: avatarLoadKeyCases)
    @MainActor
    private func avatarLoadKeyOnlyTracksTransfersForUndownloadedRemoteAvatar(testCase: AvatarLoadKeyCase) {
        let key = MeShellView.AvatarLoadKey(
            localPath: testCase.localPath,
            blobID: testCase.blobID,
            transfersEnabled: testCase.transfersEnabled,
            localFileMissing: testCase.localFileMissing
        )
        #expect(key.localPath == testCase.expectedLocalPath)
        #expect(key.remoteBlobID == testCase.expectedRemoteBlobID)
    }
}
