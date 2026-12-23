import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2TransportServices
import GRPCProtobuf
import ReflectionReadProto
import SwiftProtobuf

public struct GRPCAPIClient: APIClientProtocol, VaultAPIClientProtocol, AiAPIClientProtocol {
    public let endpoint: APIEndpoint
    private let tokenCoordinator: SessionTokenCoordinator
    private let timeout: Duration

    private static let maxSyncMessageBytes = 16 * 1024 * 1024
    private static let maxAudioRequestBytes = 4 * 1024 * 1024

    public init(
        endpoint: APIEndpoint,
        tokenCoordinator: SessionTokenCoordinator,
        timeout: Duration = .seconds(15)
    ) {
        self.endpoint = endpoint
        self.tokenCoordinator = tokenCoordinator
        self.timeout = timeout
    }

    public func pushRecords(_ records: [PushRecordItemDTO]) async throws(APIError) -> PushRecordsResultDTO {
        let request = Reflectionread_V1_PushRecordsRequest.with {
            $0.records = records.map(SyncProtoMapper.toProtoPushRecordItem)
        }
        let options = syncCallOptions()
        let response = try await runAuthenticatedRPC { grpcClient in
            let client = Reflectionread_V1_SyncService.Client(wrapping: grpcClient)
            return try await client.pushRecords(request, options: options)
        }
        return try SyncProtoMapper.mapPushRecordsResponse(response)
    }

    public func pullRecords(cursor: Int64, limit: Int) async throws(APIError) -> PullRecordsPageDTO {
        let request = Reflectionread_V1_PullRecordsRequest.with {
            $0.cursor = cursor
            $0.limit = Int32(clamping: limit)
        }
        let options = syncCallOptions()
        let response = try await runAuthenticatedRPC { grpcClient in
            let client = Reflectionread_V1_SyncService.Client(wrapping: grpcClient)
            return try await client.pullRecords(request, options: options)
        }
        return SyncProtoMapper.mapPullRecordsResponse(response)
    }

    public func initBlobUpload(blobID: String, sizeBytes: Int64) async throws(APIError) -> SignedUploadInfo {
        let request = Reflectionread_V1_InitBlobUploadRequest.with {
            $0.blobID = blobID
            $0.sizeBytes = sizeBytes
        }
        let options = callOptions()
        let response = try await runAuthenticatedRPC { grpcClient in
            let client = Reflectionread_V1_SyncService.Client(wrapping: grpcClient)
            return try await client.initBlobUpload(request, options: options)
        }
        return try SyncProtoMapper.mapSignedUpload(response.upload)
    }

    public func getBlobDownloadURL(blobID: String) async throws(APIError) -> SignedBlobDownloadURL {
        let request = Reflectionread_V1_GetBlobDownloadURLRequest.with {
            $0.blobID = blobID
        }
        let options = callOptions()
        let response = try await runAuthenticatedRPC { grpcClient in
            let client = Reflectionread_V1_SyncService.Client(wrapping: grpcClient)
            return try await client.getBlobDownloadURL(request, options: options)
        }
        return try SyncProtoMapper.mapBlobDownloadURL(response)
    }

    public func deleteBlob(blobID: String) async throws(APIError) {
        let request = Reflectionread_V1_DeleteBlobRequest.with {
            $0.blobID = blobID
        }
        let options = callOptions()
        _ = try await runAuthenticatedRPC { grpcClient in
            let client = Reflectionread_V1_SyncService.Client(wrapping: grpcClient)
            return try await client.deleteBlob(request, options: options)
        }
    }

    public func searchBooks(query: String, isbn: String?, limit: Int) async throws(APIError) -> [BookSearchItemDTO] {
        let request = Reflectionread_V1_SearchBooksRequest.with {
            $0.query = query
            $0.limit = Int32(clamping: limit)
            if let isbn { $0.isbn = isbn }
        }
        let options = callOptions()
        let response = try await runAuthenticatedRPC { grpcClient in
            let client = Reflectionread_V1_BookService.Client(wrapping: grpcClient)
            return try await client.searchBooks(request, options: options)
        }
        return response.items.map(SyncProtoMapper.mapBookSearchItem)
    }

    public func getMe() async throws(APIError) -> ReaderProfile {
        let options = callOptions()
        let response = try await runAuthenticatedRPC { grpcClient in
            let client = Reflectionread_V1_MeService.Client(wrapping: grpcClient)
            return try await client.getMe(Reflectionread_V1_GetMeRequest(), options: options)
        }
        guard response.hasProfile else {
            throw .unavailable("Received empty profile response from the server.")
        }
        return ProtoMapper.mapProfile(response.profile)
    }

    public func deleteMe() async throws(APIError) {
        let options = callOptions()
        _ = try await runAuthenticatedRPC { grpcClient in
            let client = Reflectionread_V1_MeService.Client(wrapping: grpcClient)
            return try await client.deleteMe(Reflectionread_V1_DeleteMeRequest(), options: options)
        }
    }

    public func syncBilling() async throws(APIError) -> BillingSyncResult {
        let options = callOptions()
        let response = try await runAuthenticatedRPC { grpcClient in
            let client = Reflectionread_V1_BillingService.Client(wrapping: grpcClient)
            return try await client.syncBilling(Reflectionread_V1_SyncBillingRequest(), options: options)
        }
        return BillingSyncResult(
            entitlement: ProtoMapper.mapEntitlement(response.entitlement),
            quota: ProtoMapper.mapQuota(response.quota)
        )
    }

    public func getVault() async throws(APIError) -> UserVaultInfo {
        let options = callOptions()
        let response = try await runAuthenticatedRPC { grpcClient in
            let client = Reflectionread_V1_VaultService.Client(wrapping: grpcClient)
            return try await client.getVault(Reflectionread_V1_GetVaultRequest(), options: options)
        }
        return try requireVault(hasVault: response.hasVault, vault: response.vault)
    }

    public func createVault(
        vaultVersion: UInt32,
        kdfID: String,
        recoverySalt: Data,
        wrappedMasterKey: Data
    ) async throws(APIError) -> UserVaultInfo {
        let request = Reflectionread_V1_CreateVaultRequest.with {
            $0.vaultVersion = vaultVersion
            $0.kdfID = kdfID
            $0.recoverySalt = recoverySalt
            $0.wrappedMasterKey = wrappedMasterKey
        }
        let options = callOptions()
        let response = try await runAuthenticatedRPC { grpcClient in
            let client = Reflectionread_V1_VaultService.Client(wrapping: grpcClient)
            return try await client.createVault(request, options: options)
        }
        return try requireVault(hasVault: response.hasVault, vault: response.vault)
    }

    public func rotateRecoveryKey(
        expectedRecoveryKeyVersion: UInt32,
        kdfID: String,
        recoverySalt: Data,
        wrappedMasterKey: Data
    ) async throws(APIError) -> UserVaultInfo {
        let request = Reflectionread_V1_RotateRecoveryKeyRequest.with {
            $0.expectedRecoveryKeyVersion = expectedRecoveryKeyVersion
            $0.kdfID = kdfID
            $0.recoverySalt = recoverySalt
            $0.wrappedMasterKey = wrappedMasterKey
        }
        let options = callOptions()
        let response = try await runAuthenticatedRPC { grpcClient in
            let client = Reflectionread_V1_VaultService.Client(wrapping: grpcClient)
            return try await client.rotateRecoveryKey(request, options: options)
        }
        return try requireVault(hasVault: response.hasVault, vault: response.vault)
    }

    public func transcribeAudio(_ input: TranscribeAudioInput) async throws(APIError) -> String {
        let request = Reflectionread_V1_TranscribeAudioRequest.with {
            $0.audioData = input.audioData
            $0.contentType = input.contentType
            $0.durationSeconds = input.durationSeconds
            $0.bookTitle = input.bookTitle
            $0.bookAuthor = input.bookAuthor
        }
        var options = callOptions(timeout: max(timeout, .seconds(60)))
        options.maxRequestMessageBytes = Self.maxAudioRequestBytes
        let audioOptions = options
        let response = try await runAuthenticatedRPC { grpcClient in
            let client = Reflectionread_V1_AiService.Client(wrapping: grpcClient)
            return try await client.transcribeAudio(request, options: audioOptions)
        }
        return try requireNonEmpty(response.transcript, emptyMessage: "Received an empty transcript from the server.")
    }

    public func generateReflection(_ input: GenerateReflectionInput) async throws(APIError) -> StatelessReflectionResult
    {
        let request = Reflectionread_V1_GenerateReflectionRequest.with {
            $0.profile = Reflectionread_V1_StatelessReaderProfile.with { p in
                p.displayName = input.profile.displayName
                p.roleHeadline = input.profile.roleHeadline
                p.bio = input.profile.bio
                p.focusSkills = input.profile.focusSkills
            }
            $0.bookTitle = input.bookTitle
            $0.bookAuthor = input.bookAuthor
            $0.bookSkills = input.bookSkills
            $0.notes = input.notes.map { note in
                Reflectionread_V1_StatelessBookNote.with { n in
                    n.id = note.id
                    n.kind = note.kind == .voice ? .voice : .text
                    n.content = note.content
                    if let createdAt = note.createdAt {
                        n.createdAt = Google_Protobuf_Timestamp(date: createdAt)
                    }
                }
            }
            $0.priorReflections = input.priorReflections.map { prior in
                Reflectionread_V1_StatelessPriorReflection.with { pr in
                    pr.bookTitle = prior.bookTitle
                    pr.bookAuthor = prior.bookAuthor
                    pr.summaryShort = prior.summaryShort
                }
            }
            $0.existingActions = input.existingActions
            $0.existingThemes = input.existingThemes.map { theme in
                Reflectionread_V1_ExistingReflectionTheme.with { th in
                    th.id = theme.id
                    th.title = theme.title
                    th.headline = theme.headline
                    th.explanation = theme.explanation
                    th.sourceNoteIds = theme.sourceNoteIDs
                    th.affected = theme.affected
                }
            }
            $0.reflectAnswers = input.reflectAnswers.map { answer in
                Reflectionread_V1_StatelessReflectAnswer.with { ra in
                    ra.id = answer.id
                    ra.question = answer.question
                    ra.answer = answer.answer
                    if let answeredAt = answer.answeredAt {
                        ra.answeredAt = Google_Protobuf_Timestamp(date: answeredAt)
                    }
                }
            }
            $0.skipSuggestedActions = input.skipSuggestedActions
        }
        let options = callOptions(timeout: max(timeout, .seconds(60)))
        let response = try await runAuthenticatedRPC { grpcClient in
            let client = Reflectionread_V1_AiService.Client(wrapping: grpcClient)
            return try await client.generateReflection(request, options: options)
        }
        let answerID = response.personalConnectionsAnswerID.trimmingCharacters(in: .whitespacesAndNewlines)
        return StatelessReflectionResult(
            whatStayed: response.whatStayed,
            whereStuck: response.whereStuck,
            ahaMoments: response.ahaMoments,
            personalConnections: response.personalConnections,
            suggestedActions: response.suggestedActions,
            summaryShort: response.summaryShort,
            themes: response.themes.map { theme in
                ReflectionTheme(
                    id: theme.id,
                    title: theme.title,
                    headline: theme.headline,
                    explanation: theme.explanation,
                    sourceNoteIDs: theme.sourceNoteIds
                )
            },
            personalConnectionsAnswerID: answerID.isEmpty ? nil : answerID
        )
    }

    public func generateInsight(_ input: GenerateInsightInput) async throws(APIError) -> String {
        let request = Reflectionread_V1_GenerateInsightRequest.with {
            $0.period = SyncProtoMapper.toProtoInsightsPeriod(input.period)
            $0.roleHeadline = input.roleHeadline
            $0.focusSkills = input.focusSkills
            $0.booksRead = input.booksRead
            $0.pagesRead = input.pagesRead
            $0.actionsCompleted = input.actionsCompleted
            $0.themes = input.themes.map { theme in
                Reflectionread_V1_StatelessThemeShare.with { th in
                    th.name = theme.name
                    th.percentage = theme.percentage
                    th.bookCount = theme.bookCount
                }
            }
            $0.recentBooks = input.recentBooks
            $0.reflections = input.reflections.map { prior in
                Reflectionread_V1_StatelessPriorReflection.with { pr in
                    pr.bookTitle = prior.bookTitle
                    pr.bookAuthor = prior.bookAuthor
                    pr.summaryShort = prior.summaryShort
                }
            }
        }
        let options = callOptions(timeout: max(timeout, .seconds(60)))
        let response = try await runAuthenticatedRPC { grpcClient in
            let client = Reflectionread_V1_AiService.Client(wrapping: grpcClient)
            return try await client.generateInsight(request, options: options)
        }
        return try requireNonEmpty(
            response.keyInsight, emptyMessage: "Received an empty reading insight from the server.")
    }

    public func suggestBookSkills(title: String, author: String, subjects: [String]) async throws(APIError) -> [String]
    {
        let request = Reflectionread_V1_SuggestBookSkillsRequest.with {
            $0.title = title
            $0.author = author
            $0.subjects = subjects
        }
        let options = callOptions(timeout: max(timeout, .seconds(25)))
        let response = try await runAuthenticatedRPC { grpcClient in
            let client = Reflectionread_V1_AiService.Client(wrapping: grpcClient)
            return try await client.suggestBookSkills(request, options: options)
        }
        return response.skills
    }

    public func summarizeNote(_ input: SummarizeNoteInput) async throws(APIError) -> String {
        let request = Reflectionread_V1_SummarizeNoteRequest.with {
            $0.content = input.content
            $0.bookTitle = input.bookTitle
            $0.bookAuthor = input.bookAuthor
        }
        let options = callOptions(timeout: max(timeout, .seconds(25)))
        let response = try await runAuthenticatedRPC { grpcClient in
            let client = Reflectionread_V1_AiService.Client(wrapping: grpcClient)
            return try await client.summarizeNote(request, options: options)
        }
        return try requireNonEmpty(response.summary, emptyMessage: "Received an empty note summary from the server.")
    }

    public func askBookNotes(_ input: AskBookNotesInput) async throws(APIError) -> AskBookNotesResult {
        let request = Reflectionread_V1_AskBookNotesRequest.with {
            $0.bookTitle = input.bookTitle
            $0.bookAuthor = input.bookAuthor
            $0.question = input.question
            $0.notes = input.notes.map { note in
                Reflectionread_V1_AskBookNote.with { n in
                    n.id = note.id
                    n.kind = note.kind == .voice ? .voice : .text
                    n.content = note.content
                    n.createdAt = Google_Protobuf_Timestamp(date: note.createdAt)
                }
            }
            $0.history = input.history.map { turn in
                Reflectionread_V1_StatelessChatTurn.with { t in
                    t.role = turn.role == .user ? .user : .assistant
                    t.content = turn.content
                }
            }
        }
        let options = callOptions(timeout: max(timeout, .seconds(50)))
        let response = try await runAuthenticatedRPC { grpcClient in
            let client = Reflectionread_V1_AiService.Client(wrapping: grpcClient)
            return try await client.askBookNotes(request, options: options)
        }
        let answer = try requireNonEmpty(response.answer, emptyMessage: "Received an empty answer from the server.")
        let quotes = response.directQuotes.compactMap { item -> AskBookNotesQuote? in
            let quote = item.quote.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !item.noteID.isEmpty, !quote.isEmpty else { return nil }
            return AskBookNotesQuote(noteID: item.noteID, quote: quote)
        }
        return AskBookNotesResult(
            answer: answer,
            directQuotes: quotes,
            relatedNoteIDs: response.relatedNoteIds,
            insufficientNotes: response.insufficientNotes
        )
    }

    public func generateReflectQuestion(
        _ input: GenerateReflectQuestionInput
    ) async throws(APIError) -> ReflectQuestionResult {
        let request = Reflectionread_V1_GenerateReflectQuestionRequest.with {
            $0.bookTitle = input.bookTitle
            $0.bookAuthor = input.bookAuthor
            $0.notes = input.notes.map { note in
                Reflectionread_V1_StatelessBookNote.with { n in
                    n.id = note.id
                    n.kind = note.kind == .voice ? .voice : .text
                    n.content = note.content
                    if let createdAt = note.createdAt {
                        n.createdAt = Google_Protobuf_Timestamp(date: createdAt)
                    }
                }
            }
            $0.previousQuestions = input.previousQuestions
            $0.priorAnswers = input.priorAnswers.map { answer in
                Reflectionread_V1_StatelessReflectAnswer.with { ra in
                    ra.id = answer.id
                    ra.question = answer.question
                    ra.answer = answer.answer
                    if let answeredAt = answer.answeredAt {
                        ra.answeredAt = Google_Protobuf_Timestamp(date: answeredAt)
                    }
                }
            }
        }
        let options = callOptions(timeout: max(timeout, .seconds(50)))
        let response = try await runAuthenticatedRPC { grpcClient in
            let client = Reflectionread_V1_AiService.Client(wrapping: grpcClient)
            return try await client.generateReflectQuestion(request, options: options)
        }
        if response.insufficientNotes {
            return ReflectQuestionResult(question: "", relatedNoteIDs: [], insufficientNotes: true)
        }
        let question = try requireNonEmpty(
            response.question, emptyMessage: "Received an empty reflection question from the server.")
        return ReflectQuestionResult(
            question: question,
            relatedNoteIDs: response.relatedNoteIds,
            insufficientNotes: false
        )
    }

    private func requireVault(
        hasVault: Bool,
        vault: Reflectionread_V1_UserVault
    ) throws(APIError) -> UserVaultInfo {
        guard hasVault else {
            throw .unavailable("Received empty vault response from the server.")
        }
        return try ProtoMapper.mapVault(vault)
    }

    private func requireNonEmpty(_ raw: String, emptyMessage: String) throws(APIError) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw .unavailable(emptyMessage)
        }
        return trimmed
    }

    private func syncCallOptions() -> CallOptions {
        var options = callOptions(timeout: max(timeout, .seconds(30)))
        // Set both limits: grpc-swift-nio-transport 2.13.3 passes maxRequestMessageBytes to the inbound decoder.
        options.maxRequestMessageBytes = Self.maxSyncMessageBytes
        options.maxResponseMessageBytes = Self.maxSyncMessageBytes
        return options
    }

    private func callOptions(timeout overrideTimeout: Duration? = nil) -> CallOptions {
        var options = CallOptions.defaults
        options.timeout = overrideTimeout ?? timeout
        return options
    }

    private func fetchValidAccessToken(
        forceRefresh: Bool = false,
        failedAccessToken: String? = nil
    ) async throws(APIError) -> String {
        do {
            return try await tokenCoordinator.validAccessToken(
                forceRefresh: forceRefresh,
                failedAccessToken: failedAccessToken
            )
        } catch {
            throw APIError(error)
        }
    }

    private func runAuthenticatedRPC<Result: Sendable>(
        _ body: @Sendable (GRPCClient<HTTP2ClientTransport.TransportServices>) async throws -> Result
    ) async throws(APIError) -> Result {
        let accessToken = try await fetchValidAccessToken()
        do {
            return try await executeWithToken(accessToken, body: body)
        } catch .unauthenticated {
            let refreshedToken = try await fetchValidAccessToken(
                forceRefresh: true,
                failedAccessToken: accessToken
            )
            return try await executeWithToken(refreshedToken, body: body)
        }
    }

    private func executeWithToken<Result: Sendable>(
        _ accessToken: String,
        body: @Sendable (GRPCClient<HTTP2ClientTransport.TransportServices>) async throws -> Result
    ) async throws(APIError) -> Result {
        do {
            return try await GRPCTransportRunner.run(
                endpoint: endpoint,
                accessToken: accessToken,
                body
            )
        } catch let apiError as APIError {
            throw apiError
        } catch let rpcError as RPCError {
            throw GRPCErrorMapper.mapAPIError(rpcError)
        } catch is CancellationError {
            throw .cancelled
        } catch {
            throw .unavailable("Could not reach the server. Check your connection and try again.")
        }
    }
}
