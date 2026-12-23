import Foundation
import SwiftData
import Testing
@testable import ReflectionReadCore

@Suite("Local On-Device GDPR Export Builder")
struct LocalDataExportBuilderTests {
    @Test("Builds complete offline JSON archive from local SwiftData records")
    func buildsCompleteOfflineArchive() throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let context = ModelContext(container)
        let fixedDate = Date(timeIntervalSince1970: 1_796_472_000)

        let profile = LocalReaderProfile(
            id: "user-1",
            displayName: "Marek",
            roleHeadline: "Staff Engineer",
            bio: "Distributed systems reader",
            focusSkillNames: ["Architecture", "Habits"],
            aiConsentAt: fixedDate,
            voiceMinutesUsed: 3.5,
            voiceMinutesLimit: 120,
            reflectionsUsed: 1,
            reflectionsLimit: 30,
            insightsUsed: 2,
            insightsLimit: 30,
            periodResetsAt: fixedDate.addingTimeInterval(86_400),
            updatedAt: fixedDate
        )
        let entitlement = LocalEntitlement(
            tier: .pro,
            status: .active,
            expiresAt: fixedDate.addingTimeInterval(2_592_000),
            willRenew: true,
            updatedAt: fixedDate
        )
        let skill = LocalSkill(id: "skill-1", name: "Architecture", updatedAt: fixedDate)
        let book = LocalBook(
            id: "book-1",
            title: "Atomowe nawyki",
            author: "James Clear",
            pageCount: 320,
            currentPage: 160,
            progressPercent: 50,
            status: .reading,
            skillNames: ["Habits"],
            notesCount: 1,
            createdAt: fixedDate,
            updatedAt: fixedDate
        )
        let note = LocalNote(
            id: "note-1",
            userBookID: "book-1",
            kind: .voice,
            content: "Reguła dwóch minut działa codziennie.",
            aiSummary: "Małe kroki budują codzienny nawyk.",
            audioDurationSec: 25,
            audioSizeBytes: 98_000,
            localAudioPath: nil,
            transcriptionStatus: .ready,
            createdAt: fixedDate,
            updatedAt: fixedDate
        )
        let quote = LocalQuote(
            id: "quote-1",
            userBookID: "book-1",
            text: "Nawyki są procentem składanym samodoskonalenia.",
            location: "p. 16",
            note: "Ulubione zdanie z rozdziału 1",
            createdAt: fixedDate,
            updatedAt: fixedDate
        )
        let askThread = LocalAskNoteThread(
            id: "thread-1",
            userBookID: "book-1",
            title: "Reguła dwóch minut",
            createdAt: fixedDate,
            updatedAt: fixedDate.addingTimeInterval(1)
        )
        let askQuestion = LocalAskNoteMessage(
            id: "ask-1",
            userBookID: "book-1",
            threadID: "thread-1",
            role: .user,
            text: "Jak działa reguła dwóch minut?",
            createdAt: fixedDate,
            updatedAt: fixedDate
        )
        let askAnswer = LocalAskNoteMessage(
            id: "ask-2",
            userBookID: "book-1",
            threadID: "thread-1",
            role: .assistant,
            text: "Twoje notatki wskazują na codzienne małe kroki.",
            directQuotes: [AskBookNotesQuote(noteID: "note-1", quote: "Reguła dwóch minut działa codziennie.")],
            relatedNoteIDs: ["note-1"],
            insufficientNotes: false,
            createdAt: fixedDate.addingTimeInterval(1),
            updatedAt: fixedDate.addingTimeInterval(1)
        )
        let reflection = LocalReflection(
            id: "ref-1",
            userBookID: "book-1",
            version: 1,
            status: .ready,
            whatStayed: "Systemy wygrywają z celami.",
            whereStuck: "Ruch zamiast działania.",
            ahaMoments: "Tożsamość buduje nawyk.",
            personalConnections: "Poranna kawa i czytanie.",
            summaryShort: "Krótkie podsumowanie.",
            usesStructuredThemes: true,
            themes: [
                ReflectionTheme(
                    id: "theme-1",
                    title: "Systemy",
                    headline: "Codzienne nawyki wygrywają z celami.",
                    explanation: "Skup się na środowisku.",
                    sourceNoteIDs: ["note-1"]
                )
            ],
            personalConnectionsAnswerID: "ans-1",
            generatedAt: fixedDate,
            updatedAt: fixedDate
        )
        let action = LocalReflectionAction(
            id: "act-1",
            userBookID: "book-1",
            reflectionID: "ref-1",
            text: "Czytać 10 minut rano przy kawie.",
            isCompleted: true,
            completedAt: fixedDate,
            isUserEdited: false,
            confirmationState: .confirmed,
            sortOrder: 0,
            updatedAt: fixedDate
        )
        let reflectAnswer = LocalReflectAnswer(
            id: "ans-1",
            userBookID: "book-1",
            question: "Co pomaga utrzymać rytm?",
            answer: "Odkładam książkę przy ekspresie.",
            relatedNoteIDs: ["note-1"],
            answeredAt: fixedDate,
            updatedAt: fixedDate
        )
        let deletedReflectAnswer = LocalReflectAnswer(
            id: "ans-0",
            userBookID: "book-1",
            question: "Usunięte pytanie?",
            answer: "Usunięta odpowiedź.",
            relatedNoteIDs: [],
            answeredAt: fixedDate.addingTimeInterval(-60),
            updatedAt: fixedDate,
            deletedAt: fixedDate
        )
        let placeholderNote = LocalNote(
            id: "note-placeholder",
            userBookID: "",
            kind: .unspecified,
            content: "",
            createdAt: fixedDate,
            updatedAt: fixedDate,
            deletedAt: fixedDate
        )
        let needsReviewAction = LocalReflectionAction(
            id: "act-2",
            userBookID: "book-1",
            reflectionID: "ref-1",
            text: "Przeglądnąć notatki wieczorem.",
            isCompleted: false,
            isUserEdited: false,
            confirmationState: .needsReview,
            sortOrder: 1,
            updatedAt: fixedDate
        )
        let legacyConfirmedAction = LocalReflectionAction(
            id: "act-3",
            userBookID: "book-1",
            reflectionID: "ref-1",
            text: "Stara edytowana akcja.",
            isCompleted: false,
            isUserEdited: true,
            confirmationState: nil,
            sortOrder: 2,
            updatedAt: fixedDate
        )
        let legacyNeedsReviewAction = LocalReflectionAction(
            id: "act-4",
            userBookID: "book-1",
            reflectionID: "ref-1",
            text: "Stara sugestia AI.",
            isCompleted: false,
            isUserEdited: false,
            confirmationState: nil,
            sortOrder: 3,
            updatedAt: fixedDate
        )
        let insight = LocalInsightSnapshot(
            id: "ins-1",
            period: .year,
            status: .ready,
            keyInsight: "Regularne krótkie sesje dają najlepszy efekt.",
            generatedAt: fixedDate,
            updatedAt: fixedDate
        )

        context.insert(profile)
        context.insert(entitlement)
        context.insert(skill)
        context.insert(book)
        context.insert(note)
        context.insert(quote)
        context.insert(askThread)
        context.insert(askQuestion)
        context.insert(askAnswer)
        context.insert(reflection)
        context.insert(action)
        context.insert(needsReviewAction)
        context.insert(legacyConfirmedAction)
        context.insert(legacyNeedsReviewAction)
        context.insert(reflectAnswer)
        context.insert(deletedReflectAnswer)
        context.insert(placeholderNote)
        context.insert(insight)
        try context.save()

        let fallback = ReaderProfile(
            id: "user-1",
            aiConsentAt: nil,
            entitlement: EntitlementInfo(
                tier: .free, status: .active, expiresAt: nil, willRenew: false, updatedAt: fixedDate),
            quota: QuotaInfo(
                voiceMinutesUsed: 0, voiceMinutesLimit: 5, reflectionsUsed: 0, reflectionsLimit: 2, insightsUsed: 0,
                insightsLimit: 2, periodResetsAt: fixedDate),
            updatedAt: fixedDate
        )

        let archive = try LocalDataExportBuilder.buildArchive(from: context, fallbackProfile: fallback, now: fixedDate)
        #expect(archive.schemaVersion == LocalDataExportBuilder.schemaVersion)
        #expect(archive.filename == "reflection-read-export-2026-12-05.json")

        let decoded = try #require(try JSONSerialization.jsonObject(with: archive.jsonData) as? [String: Any])
        #expect(decoded["source"] as? String == "on_device_swiftdata")
        #expect(decoded["schema_version"] as? String == LocalDataExportBuilder.schemaVersion)

        let exportedBooks = try #require(decoded["books"] as? [[String: Any]])
        #expect(exportedBooks.count == 1)
        #expect(exportedBooks[0]["title"] as? String == "Atomowe nawyki")

        let exportedNotes = try #require(decoded["notes"] as? [[String: Any]])
        #expect(exportedNotes.count == 1)
        #expect(exportedNotes[0]["content"] as? String == "Reguła dwóch minut działa codziennie.")
        #expect(exportedNotes[0]["ai_summary"] as? String == "Małe kroki budują codzienny nawyk.")

        let exportedQuotes = try #require(decoded["quotes"] as? [[String: Any]])
        #expect(exportedQuotes.count == 1)
        #expect(exportedQuotes[0]["text"] as? String == "Nawyki są procentem składanym samodoskonalenia.")
        #expect(exportedQuotes[0]["location"] as? String == "p. 16")
        #expect(exportedQuotes[0]["note"] as? String == "Ulubione zdanie z rozdziału 1")

        let exportedAskThreads = try #require(decoded["ask_note_threads"] as? [[String: Any]])
        try #require(exportedAskThreads.count == 1)
        #expect(exportedAskThreads[0]["id"] as? String == "thread-1")
        #expect(exportedAskThreads[0]["book_id"] as? String == "book-1")
        #expect(exportedAskThreads[0]["title"] as? String == "Reguła dwóch minut")

        let exportedAskMessages = try #require(decoded["ask_note_messages"] as? [[String: Any]])
        try #require(exportedAskMessages.count == 2)
        #expect(exportedAskMessages[0]["thread_id"] as? String == "thread-1")
        #expect(exportedAskMessages[0]["role"] as? String == "user")
        #expect(exportedAskMessages[0]["text"] as? String == "Jak działa reguła dwóch minut?")
        #expect(exportedAskMessages[1]["thread_id"] as? String == "thread-1")
        #expect(exportedAskMessages[1]["role"] as? String == "assistant")
        #expect(exportedAskMessages[1]["related_note_ids"] as? [String] == ["note-1"])
        #expect(exportedAskMessages[1]["insufficient_notes"] as? Bool == false)
        let exportedDirectQuotes = try #require(exportedAskMessages[1]["direct_quotes"] as? [[String: Any]])
        try #require(exportedDirectQuotes.count == 1)
        #expect(exportedDirectQuotes[0]["note_id"] as? String == "note-1")
        #expect(exportedDirectQuotes[0]["quote"] as? String == "Reguła dwóch minut działa codziennie.")

        #expect(exportedNotes.contains(where: { $0["id"] as? String == "note-placeholder" }) == false)

        let exportedReflections = try #require(decoded["reflections"] as? [[String: Any]])
        try #require(exportedReflections.count == 1)
        #expect(exportedReflections[0]["uses_structured_themes"] as? Bool == true)
        #expect(exportedReflections[0]["personal_connections_answer_id"] as? String == "ans-1")
        let exportedThemes = try #require(exportedReflections[0]["themes"] as? [[String: Any]])
        try #require(exportedThemes.count == 1)
        #expect(exportedThemes[0]["id"] as? String == "theme-1")
        #expect(exportedThemes[0]["title"] as? String == "Systemy")
        #expect(exportedThemes[0]["headline"] as? String == "Codzienne nawyki wygrywają z celami.")
        #expect(exportedThemes[0]["explanation"] as? String == "Skup się na środowisku.")
        #expect(exportedThemes[0]["source_note_ids"] as? [String] == ["note-1"])

        let exportedActions = try #require(decoded["reflection_actions"] as? [[String: Any]])
        try #require(exportedActions.count == 4)
        #expect(exportedActions[0]["confirmation_state"] as? String == "confirmed")
        #expect(exportedActions[1]["confirmation_state"] as? String == "needs_review")
        #expect(exportedActions[2]["confirmation_state"] as? String == "confirmed")
        #expect(exportedActions[3]["confirmation_state"] as? String == "needs_review")

        let expectedISO = ISO8601DateFormatter().string(from: fixedDate)
        let exportedAnswers = try #require(decoded["reflect_answers"] as? [[String: Any]])
        try #require(exportedAnswers.count == 2)
        #expect(exportedAnswers[0]["id"] as? String == "ans-0")
        #expect(exportedAnswers[0]["deleted_at"] as? String == expectedISO)
        #expect(exportedAnswers[1]["id"] as? String == "ans-1")
        #expect(exportedAnswers[1]["book_id"] as? String == "book-1")
        #expect(exportedAnswers[1]["question"] as? String == "Co pomaga utrzymać rytm?")
        #expect(exportedAnswers[1]["answer"] as? String == "Odkładam książkę przy ekspresie.")
        #expect(exportedAnswers[1]["related_note_ids"] as? [String] == ["note-1"])
        #expect(exportedAnswers[1]["answered_at"] as? String == expectedISO)
        #expect(exportedAnswers[1]["updated_at"] as? String == expectedISO)

        let exportedInsights = try #require(decoded["insights"] as? [[String: Any]])
        #expect(exportedInsights.count == 1)

        let exportedQuota = try #require(decoded["quota"] as? [String: Any])
        #expect(exportedQuota["voice_minutes_limit"] as? Int == 120)
        #expect(exportedQuota["reflections_limit"] as? Int == 30)
        #expect(exportedQuota["insights_used"] as? Int == 2)
        #expect(exportedQuota["insights_limit"] as? Int == 30)
    }

    @Test("Uses account-only fallbackProfile with empty identity defaults when SwiftData store is empty")
    func exportsFallbackProfileWhenStoreIsEmpty() throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let context = ModelContext(container)
        let fixedDate = Date(timeIntervalSince1970: 1_796_480_000)

        let fallback = ReaderProfile(
            id: "user-empty",
            aiConsentAt: fixedDate,
            entitlement: EntitlementInfo(
                tier: .pro, status: .active, expiresAt: nil, willRenew: true, updatedAt: fixedDate),
            quota: QuotaInfo(
                voiceMinutesUsed: 3, voiceMinutesLimit: 120, reflectionsUsed: 1, reflectionsLimit: 30, insightsUsed: 4,
                insightsLimit: 30, periodResetsAt: fixedDate),
            updatedAt: fixedDate
        )

        let archive = try LocalDataExportBuilder.buildArchive(from: context, fallbackProfile: fallback, now: fixedDate)
        let decoded = try #require(try JSONSerialization.jsonObject(with: archive.jsonData) as? [String: Any])
        let profile = try #require(decoded["profile"] as? [String: Any])
        #expect(profile["id"] as? String == "user-empty")
        #expect(profile["display_name"] as? String == "")
        #expect(profile["role_headline"] == nil)
        #expect(profile["bio"] == nil)
        #expect((profile["focus_skills"] as? [String]) == [])
        #expect(profile["ai_consent_at"] as? String != nil)

        let exportedQuota = try #require(decoded["quota"] as? [String: Any])
        #expect(exportedQuota["voice_minutes_limit"] as? Int == 120)
        #expect(exportedQuota["reflections_limit"] as? Int == 30)
        #expect(exportedQuota["insights_used"] as? Int == 4)
        #expect(exportedQuota["insights_limit"] as? Int == 30)
    }

    @Test("Does not resurrect cleared profile consent from stale fallbackProfile")
    func preservesClearedLocalProfileFieldsAndLocalAudioTombstones() throws {
        let container = try ModelContainerFactory.makeInMemoryContainer()
        let context = ModelContext(container)
        let fixedDate = Date(timeIntervalSince1970: 1_796_480_000)

        let tempAudioURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-export-audio-\(UUID().uuidString).m4a")
        try Data("audio-bytes".utf8).write(to: tempAudioURL)
        defer { try? FileManager.default.removeItem(at: tempAudioURL) }

        let storedProfile = LocalReaderProfile(
            id: "user-1",
            displayName: "Anna",
            roleHeadline: nil,
            bio: nil,
            focusSkillNames: [],
            aiConsentAt: nil,
            updatedAt: fixedDate
        )
        let deletedBook = LocalBook(
            id: "book-deleted",
            title: "Removed Book",
            author: "Author",
            createdAt: fixedDate,
            updatedAt: fixedDate,
            deletedAt: fixedDate
        )
        let localVoiceNote = LocalNote(
            id: "note-audio",
            userBookID: "book-deleted",
            kind: .voice,
            content: "Offline recording",
            audioDurationSec: 12,
            audioSizeBytes: 11,
            localAudioPath: tempAudioURL.path,
            transcriptionStatus: .ready,
            createdAt: fixedDate,
            updatedAt: fixedDate
        )
        context.insert(storedProfile)
        context.insert(deletedBook)
        context.insert(localVoiceNote)
        try context.save()

        let staleFallback = ReaderProfile(
            id: "user-1",
            aiConsentAt: fixedDate,
            entitlement: EntitlementInfo(
                tier: .free, status: .active, expiresAt: nil, willRenew: false, updatedAt: fixedDate),
            quota: QuotaInfo(
                voiceMinutesUsed: 0, voiceMinutesLimit: 5, reflectionsUsed: 0, reflectionsLimit: 2, insightsUsed: 0,
                insightsLimit: 2, periodResetsAt: fixedDate),
            updatedAt: fixedDate
        )

        let archive = try LocalDataExportBuilder.buildArchive(
            from: context, fallbackProfile: staleFallback, now: fixedDate)
        let decoded = try #require(try JSONSerialization.jsonObject(with: archive.jsonData) as? [String: Any])

        let exportedProfile = try #require(decoded["profile"] as? [String: Any])
        #expect(exportedProfile["display_name"] as? String == "Anna")
        #expect(exportedProfile["role_headline"] == nil)
        #expect(exportedProfile["bio"] == nil)
        #expect(exportedProfile["ai_consent_at"] == nil)

        let exportedBooks = try #require(decoded["books"] as? [[String: Any]])
        #expect(exportedBooks.count == 1)
        #expect(exportedBooks[0]["deleted_at"] as? String != nil)

        let exportedNotes = try #require(decoded["notes"] as? [[String: Any]])
        #expect(exportedNotes.count == 1)
        #expect(exportedNotes[0]["has_local_audio_file"] as? Bool == true)
    }
}
