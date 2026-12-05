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

    public init(
        endpoint: APIEndpoint,
        tokenCoordinator: SessionTokenCoordinator,
        timeout: Duration = .seconds(15)
    ) {
        self.endpoint = endpoint
        self.tokenCoordinator = tokenCoordinator
        self.timeout = timeout
    }

    public func pullDelta(cursor: Int64, limit: Int) async throws(APIError) -> DeltaPageDTO {
        let request = Reflectionread_V1_PullDeltaRequest.with {
            $0.cursor = cursor
            $0.limit = Int32(limit)
        }
        let options = callOptions()
        let response = try await runAuthenticatedRPC { grpcClient in
            let client = Reflectionread_V1_SyncService.Client(wrapping: grpcClient)
            return try await client.pullDelta(request, options: options)
        }
        return SyncProtoMapper.mapDeltaPage(response)
    }

    public func addBook(_ mutation: AddBookMutation, idempotencyKey: String) async throws(APIError) -> UserBookDTO {
        let request = Reflectionread_V1_AddBookRequest.with {
            $0.id = mutation.id
            if let catalogID = mutation.catalogBookID { $0.catalogBookID = catalogID }
            $0.title = mutation.title
            $0.author = mutation.author
            if let year = mutation.publishedYear { $0.publishedYear = Int32(year) }
            if let pageCount = mutation.pageCount { $0.pageCount = Int32(pageCount) }
            $0.currentPage = Int32(mutation.currentPage)
            $0.status = SyncProtoMapper.toProtoReadingStatus(mutation.status)
            $0.skills = mutation.skills
            if let startedAt = mutation.startedAt { $0.startedAt = Google_Protobuf_Timestamp(date: startedAt) }
            if let finishedAt = mutation.finishedAt { $0.finishedAt = Google_Protobuf_Timestamp(date: finishedAt) }
        }
        let metadata = idempotencyMetadata(idempotencyKey)
        let options = callOptions()
        let response = try await runAuthenticatedRPC { grpcClient in
            let client = Reflectionread_V1_LibraryService.Client(wrapping: grpcClient)
            return try await client.addBook(request, metadata: metadata, options: options)
        }
        return SyncProtoMapper.mapBook(response.book)
    }

    public func updateBook(_ mutation: UpdateBookMutation, idempotencyKey: String) async throws(APIError) -> UserBookDTO {
        let request = SyncProtoMapper.buildUpdateBookRequest(mutation)
        let metadata = idempotencyMetadata(idempotencyKey)
        let options = callOptions()
        let response = try await runAuthenticatedRPC { grpcClient in
            let client = Reflectionread_V1_LibraryService.Client(wrapping: grpcClient)
            return try await client.updateBook(request, metadata: metadata, options: options)
        }
        return SyncProtoMapper.mapBook(response.book)
    }

    public func deleteBook(id: String, idempotencyKey: String) async throws(APIError) {
        let request = Reflectionread_V1_DeleteBookRequest.with { $0.id = id }
        let metadata = idempotencyMetadata(idempotencyKey)
        let options = callOptions()
        _ = try await runAuthenticatedRPC { grpcClient in
            let client = Reflectionread_V1_LibraryService.Client(wrapping: grpcClient)
            return try await client.deleteBook(request, metadata: metadata, options: options)
        }
    }

    public func initBookCoverUpload(
        userBookID: String,
        contentType: String,
        sizeBytes: Int64,
        idempotencyKey: String
    ) async throws(APIError) -> SignedUploadInfo {
        let request = Reflectionread_V1_InitBookCoverUploadRequest.with {
            $0.userBookID = userBookID
            $0.contentType = contentType
            $0.sizeBytes = sizeBytes
        }
        let metadata = idempotencyMetadata(idempotencyKey)
        let options = callOptions()
        let response = try await runAuthenticatedRPC { grpcClient in
            let client = Reflectionread_V1_LibraryService.Client(wrapping: grpcClient)
            return try await client.initBookCoverUpload(request, metadata: metadata, options: options)
        }
        return try SyncProtoMapper.mapSignedUpload(response.upload)
    }

    public func createTextNote(_ mutation: CreateTextNoteMutation, idempotencyKey: String) async throws(APIError) -> NoteDTO {
        let request = Reflectionread_V1_CreateTextNoteRequest.with {
            $0.id = mutation.id
            $0.userBookID = mutation.userBookID
            $0.content = mutation.content
            $0.createdAt = Google_Protobuf_Timestamp(date: mutation.createdAt)
        }
        let metadata = idempotencyMetadata(idempotencyKey)
        let options = callOptions()
        let response = try await runAuthenticatedRPC { grpcClient in
            let client = Reflectionread_V1_LibraryService.Client(wrapping: grpcClient)
            return try await client.createTextNote(request, metadata: metadata, options: options)
        }
        return SyncProtoMapper.mapNote(response.note)
    }

    public func initVoiceNote(_ mutation: VoiceNoteUploadMutation, idempotencyKey: String) async throws(APIError) -> VoiceNoteInitResult {
        let request = Reflectionread_V1_InitVoiceNoteRequest.with {
            $0.id = mutation.id
            $0.userBookID = mutation.userBookID
            $0.audioDurationSec = Int32(mutation.audioDurationSec)
            $0.audioSizeBytes = Int32(mutation.audioSizeBytes)
            $0.waveformPeaks = mutation.waveformPeaks
            $0.createdAt = Google_Protobuf_Timestamp(date: mutation.createdAt)
        }
        let metadata = idempotencyMetadata(idempotencyKey)
        let options = callOptions()
        let response = try await runAuthenticatedRPC { grpcClient in
            let client = Reflectionread_V1_LibraryService.Client(wrapping: grpcClient)
            return try await client.initVoiceNote(request, metadata: metadata, options: options)
        }
        return VoiceNoteInitResult(
            note: SyncProtoMapper.mapNote(response.note),
            upload: try SyncProtoMapper.mapSignedUpload(response.upload)
        )
    }

    public func updateNote(id: String, content: String, idempotencyKey: String) async throws(APIError) -> NoteDTO {
        let request = Reflectionread_V1_UpdateNoteRequest.with {
            $0.id = id
            $0.content = content
        }
        let metadata = idempotencyMetadata(idempotencyKey)
        let options = callOptions()
        let response = try await runAuthenticatedRPC { grpcClient in
            let client = Reflectionread_V1_LibraryService.Client(wrapping: grpcClient)
            return try await client.updateNote(request, metadata: metadata, options: options)
        }
        return SyncProtoMapper.mapNote(response.note)
    }

    public func deleteNote(id: String, idempotencyKey: String) async throws(APIError) {
        let request = Reflectionread_V1_DeleteNoteRequest.with { $0.id = id }
        let metadata = idempotencyMetadata(idempotencyKey)
        let options = callOptions()
        _ = try await runAuthenticatedRPC { grpcClient in
            let client = Reflectionread_V1_LibraryService.Client(wrapping: grpcClient)
            return try await client.deleteNote(request, metadata: metadata, options: options)
        }
    }

    public func enqueueNoteTranscription(noteID: String, idempotencyKey: String) async throws(APIError) -> NoteDTO {
        let request = Reflectionread_V1_EnqueueNoteTranscriptionRequest.with { $0.noteID = noteID }
        let metadata = idempotencyMetadata(idempotencyKey)
        let options = callOptions()
        let response = try await runAuthenticatedRPC { grpcClient in
            let client = Reflectionread_V1_LibraryService.Client(wrapping: grpcClient)
            return try await client.enqueueNoteTranscription(request, metadata: metadata, options: options)
        }
        return SyncProtoMapper.mapNote(response.note)
    }

    public func getNoteAudioURL(noteID: String) async throws(APIError) -> SignedAudioURL {
        let request = Reflectionread_V1_GetNoteAudioUrlRequest.with { $0.noteID = noteID }
        let options = callOptions()
        let response = try await runAuthenticatedRPC { grpcClient in
            let client = Reflectionread_V1_LibraryService.Client(wrapping: grpcClient)
            return try await client.getNoteAudioUrl(request, options: options)
        }
        guard let url = URL(string: response.audioURL) else {
            throw .unavailable("Received an invalid audio URL from the server.")
        }
        return SignedAudioURL(
            audioURL: url,
            expiresAt: response.hasExpiresAt ? response.expiresAt.date : .distantPast
        )
    }

    public func generateBookReflection(userBookID: String, idempotencyKey: String) async throws(APIError) -> GenerateReflectionResult {
        let request = Reflectionread_V1_GenerateBookReflectionRequest.with { $0.userBookID = userBookID }
        let metadata = idempotencyMetadata(idempotencyKey)
        let options = callOptions()
        let response = try await runAuthenticatedRPC { grpcClient in
            let client = Reflectionread_V1_LibraryService.Client(wrapping: grpcClient)
            return try await client.generateBookReflection(request, metadata: metadata, options: options)
        }
        return GenerateReflectionResult(
            reflection: SyncProtoMapper.mapReflection(response.reflection),
            actions: response.actions.map(SyncProtoMapper.mapAction),
            queued: response.queued
        )
    }

    public func createBookAction(_ mutation: CreateBookActionMutation, idempotencyKey: String) async throws(APIError) -> ReflectionActionDTO {
        let request = Reflectionread_V1_CreateBookActionRequest.with {
            $0.id = mutation.id
            $0.userBookID = mutation.userBookID
            if let reflectionID = mutation.reflectionID { $0.reflectionID = reflectionID }
            $0.text = mutation.text
            $0.sortOrder = Int32(mutation.sortOrder)
        }
        let metadata = idempotencyMetadata(idempotencyKey)
        let options = callOptions()
        let response = try await runAuthenticatedRPC { grpcClient in
            let client = Reflectionread_V1_LibraryService.Client(wrapping: grpcClient)
            return try await client.createBookAction(request, metadata: metadata, options: options)
        }
        return SyncProtoMapper.mapAction(response.action)
    }

    public func updateAction(_ mutation: UpdateActionMutation, idempotencyKey: String) async throws(APIError) -> ReflectionActionDTO {
        let request = SyncProtoMapper.buildUpdateActionRequest(mutation)
        let metadata = idempotencyMetadata(idempotencyKey)
        let options = callOptions()
        let response = try await runAuthenticatedRPC { grpcClient in
            let client = Reflectionread_V1_LibraryService.Client(wrapping: grpcClient)
            return try await client.updateAction(request, metadata: metadata, options: options)
        }
        return SyncProtoMapper.mapAction(response.action)
    }

    public func deleteAction(id: String, idempotencyKey: String) async throws(APIError) {
        let request = Reflectionread_V1_DeleteActionRequest.with { $0.id = id }
        let metadata = idempotencyMetadata(idempotencyKey)
        let options = callOptions()
        _ = try await runAuthenticatedRPC { grpcClient in
            let client = Reflectionread_V1_LibraryService.Client(wrapping: grpcClient)
            return try await client.deleteAction(request, metadata: metadata, options: options)
        }
    }

    public func searchBooks(query: String, isbn: String?, limit: Int) async throws(APIError) -> [BookSearchItemDTO] {
        let request = Reflectionread_V1_SearchBooksRequest.with {
            $0.query = query
            $0.limit = Int32(limit)
            if let isbn { $0.isbn = isbn }
        }
        let options = callOptions()
        let response = try await runAuthenticatedRPC { grpcClient in
            let client = Reflectionread_V1_BookService.Client(wrapping: grpcClient)
            return try await client.searchBooks(request, options: options)
        }
        return response.items.map(SyncProtoMapper.mapBookSearchItem)
    }

    public func suggestSkills(
        catalogBookID: String?,
        title: String,
        author: String,
        subjects: [String]
    ) async throws(APIError) -> [String] {
        let request = Reflectionread_V1_SuggestSkillsRequest.with {
            if let catalogBookID { $0.catalogBookID = catalogBookID }
            $0.title = title
            $0.author = author
            $0.subjects = subjects
        }
        let options = callOptions()
        let response = try await runAuthenticatedRPC { grpcClient in
            let client = Reflectionread_V1_BookService.Client(wrapping: grpcClient)
            return try await client.suggestSkills(request, options: options)
        }
        return response.skills
    }

    public func getInsights(period: InsightsPeriodValue, year: Int?) async throws(APIError) -> InsightsOverviewDTO {
        let request = Reflectionread_V1_GetInsightsRequest.with {
            $0.period = SyncProtoMapper.toProtoInsightsPeriod(period)
            if let year {
                $0.year = Int32(year)
            }
        }
        let options = callOptions()
        let response = try await runAuthenticatedRPC { grpcClient in
            let client = Reflectionread_V1_InsightService.Client(wrapping: grpcClient)
            return try await client.getInsights(request, options: options)
        }
        return SyncProtoMapper.mapInsightsOverview(response)
    }

    public func refreshInsights(period: InsightsPeriodValue) async throws(APIError) -> RefreshInsightsResult {
        let request = Reflectionread_V1_RefreshInsightsRequest.with {
            $0.period = SyncProtoMapper.toProtoInsightsPeriod(period)
        }
        let options = callOptions()
        let response = try await runAuthenticatedRPC { grpcClient in
            let client = Reflectionread_V1_InsightService.Client(wrapping: grpcClient)
            return try await client.refreshInsights(request, options: options)
        }
        return RefreshInsightsResult(
            snapshot: response.hasSnapshot ? SyncProtoMapper.mapInsightSnapshot(response.snapshot) : nil,
            queued: response.queued
        )
    }

    public func updateMe(_ mutation: UpdateMeMutation) async throws(APIError) -> ReaderProfile {
        let request = SyncProtoMapper.buildUpdateMeRequest(mutation)
        let options = callOptions()
        let response = try await runAuthenticatedRPC { grpcClient in
            let client = Reflectionread_V1_MeService.Client(wrapping: grpcClient)
            return try await client.updateMe(request, options: options)
        }
        return ProtoMapper.mapProfile(response.profile)
    }

    public func initAvatarUpload(contentType: String, sizeBytes: Int64) async throws(APIError) -> SignedUploadInfo {
        let request = Reflectionread_V1_InitAvatarUploadRequest.with {
            $0.contentType = contentType
            $0.sizeBytes = sizeBytes
        }
        let options = callOptions()
        let response = try await runAuthenticatedRPC { grpcClient in
            let client = Reflectionread_V1_MeService.Client(wrapping: grpcClient)
            return try await client.initAvatarUpload(request, options: options)
        }
        return try SyncProtoMapper.mapSignedUpload(response.upload)
    }

    public func deleteMe() async throws(APIError) {
        let options = callOptions()
        _ = try await runAuthenticatedRPC { grpcClient in
            let client = Reflectionread_V1_MeService.Client(wrapping: grpcClient)
            return try await client.deleteMe(Reflectionread_V1_DeleteMeRequest(), options: options)
        }
    }

    private static let maxExportMessageBytes = 32 * 1024 * 1024

    public func exportMyData() async throws(APIError) -> DataExportArchive {
        var options = callOptions(timeout: max(timeout, .seconds(30)))
        // Set both limits: grpc-swift-nio-transport 2.13.3 passes maxRequestMessageBytes to the inbound decoder.
        options.maxRequestMessageBytes = Self.maxExportMessageBytes
        options.maxResponseMessageBytes = Self.maxExportMessageBytes
        let exportOptions = options
        let response = try await runAuthenticatedRPC { grpcClient in
            let client = Reflectionread_V1_MeService.Client(wrapping: grpcClient)
            return try await client.exportMyData(Reflectionread_V1_ExportMyDataRequest(), options: exportOptions)
        }
        return try ProtoMapper.mapDataExport(response)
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
        guard response.hasVault else {
            throw .unavailable("Received empty vault response from the server.")
        }
        return try ProtoMapper.mapVault(response.vault)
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
        guard response.hasVault else {
            throw .unavailable("Received empty vault response from the server.")
        }
        return try ProtoMapper.mapVault(response.vault)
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
        guard response.hasVault else {
            throw .unavailable("Received empty vault response from the server.")
        }
        return try ProtoMapper.mapVault(response.vault)
    }

    private static let maxAudioRequestBytes = 4 * 1024 * 1024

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
        let trimmed = response.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw .unavailable("Received an empty transcript from the server.")
        }
        return trimmed
    }

    public func generateReflection(_ input: GenerateReflectionInput) async throws(APIError) -> StatelessReflectionResult {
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
                    n.kind = note.kind == .voice ? .voice : .text
                    n.content = note.content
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
        }
        let options = callOptions(timeout: max(timeout, .seconds(60)))
        let response = try await runAuthenticatedRPC { grpcClient in
            let client = Reflectionread_V1_AiService.Client(wrapping: grpcClient)
            return try await client.generateReflection(request, options: options)
        }
        return StatelessReflectionResult(
            whatStayed: response.whatStayed,
            whereStuck: response.whereStuck,
            ahaMoments: response.ahaMoments,
            personalConnections: response.personalConnections,
            suggestedActions: response.suggestedActions,
            summaryShort: response.summaryShort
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
        let trimmed = response.keyInsight.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw .unavailable("Received an empty reading insight from the server.")
        }
        return trimmed
    }

    public func suggestBookSkills(title: String, author: String, subjects: [String]) async throws(APIError) -> [String] {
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

    private func idempotencyMetadata(_ key: String) -> Metadata {
        ["idempotency-key": .string(key)]
    }

    private func callOptions(timeout overrideTimeout: Duration? = nil) -> CallOptions {
        var options = CallOptions.defaults
        options.timeout = overrideTimeout ?? timeout
        return options
    }

    private func runAuthenticatedRPC<Result: Sendable>(
        _ body: @Sendable (GRPCClient<HTTP2ClientTransport.TransportServices>) async throws -> Result
    ) async throws(APIError) -> Result {
        let endpoint = self.endpoint
        do {
            let accessToken = try await tokenCoordinator.validAccessToken(forceRefresh: false)
            do {
                return try await executeWithToken(accessToken, endpoint: endpoint, body: body)
            } catch .unauthenticated {
                let refreshedToken = try await tokenCoordinator.validAccessToken(
                    forceRefresh: true,
                    failedAccessToken: accessToken
                )
                return try await executeWithToken(refreshedToken, endpoint: endpoint, body: body)
            }
        } catch let apiError as APIError {
            throw apiError
        } catch let authError as AuthError {
            throw APIError(authError)
        } catch is CancellationError {
            throw .cancelled
        } catch {
            throw .unavailable("Could not reach the server. Check your connection and try again.")
        }
    }

    private func executeWithToken<Result: Sendable>(
        _ accessToken: String,
        endpoint: APIEndpoint,
        body: @Sendable (GRPCClient<HTTP2ClientTransport.TransportServices>) async throws -> Result
    ) async throws(APIError) -> Result {
        do {
            let transport = try HTTP2ClientTransport.TransportServices(
                target: endpoint.resolvableTarget,
                transportSecurity: endpoint.usesTLS ? .tls : .plaintext
            )
            return try await withGRPCClient(
                transport: transport,
                interceptors: [BearerAuthClientInterceptor(accessToken: accessToken)]
            ) { grpcClient in
                try await body(grpcClient)
            }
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
