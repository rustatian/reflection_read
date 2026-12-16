import Foundation
import ReflectionReadCore
import SwiftData

extension AppSyncCoordinator {
    func downloadVoiceNoteAudio(noteID: String) async throws(APIError) -> URL {
        let container = modelContainer
        let blobID = try await runDetachedStorageRead(
            failureMessage: "Could not look up voice note metadata."
        ) { () throws(APIError) -> String in
            let context = ModelContext(container)
            let targetNoteID = noteID
            let note: LocalNote?
            do {
                let descriptor = FetchDescriptor<LocalNote>(
                    predicate: #Predicate { $0.id == targetNoteID && $0.deletedAt == nil }
                )
                note = try context.fetch(descriptor).first
            } catch {
                throw .localStorageFailed("Could not look up voice note metadata.")
            }
            guard let note, let blobID = note.audioBlobID, !blobID.isEmpty else {
                throw .notFound("Voice recording is not available.")
            }
            return blobID
        }

        let audioStore = voiceAudioFileStore
        return try await downloadAndPersistBlob(
            blobID: blobID,
            prepareDestination: { try audioStore.audioFileURL(noteID: noteID) },
            cachePrepErrorMessage: "Could not prepare local audio cache.",
            invalidateCoverCache: false,
            applyProtection: { url in try? audioStore.applyProtection(to: url) },
            persistLocalPath: { syncEngine, path throws(APIError) in
                try await syncEngine.setNoteLocalAudioPath(noteID: noteID, localAudioPath: path)
            }
        )
    }

    func downloadCustomCover(bookID: String, blobID: String) async throws(APIError) -> URL {
        let coverStore = coverFileStore
        return try await downloadAndPersistBlob(
            blobID: blobID,
            prepareDestination: { try coverStore.customCoverFileURL(bookID: bookID) },
            cachePrepErrorMessage: "Could not prepare local cover cache.",
            invalidateCoverCache: true,
            applyProtection: { url in try? coverStore.applyProtection(to: url) },
            persistLocalPath: { syncEngine, path throws(APIError) in
                try await syncEngine.setBookCustomCoverLocalPath(bookID: bookID, localPath: path)
            }
        )
    }

    func downloadAvatar(userID: String, blobID: String) async throws(APIError) -> URL {
        let coverStore = coverFileStore
        return try await downloadAndPersistBlob(
            blobID: blobID,
            prepareDestination: { try coverStore.avatarFileURL(userID: userID) },
            cachePrepErrorMessage: "Could not prepare local avatar cache.",
            invalidateCoverCache: true,
            applyProtection: { url in try? coverStore.applyProtection(to: url) },
            persistLocalPath: { syncEngine, path throws(APIError) in
                try await syncEngine.setProfileAvatarLocalPath(userID: userID, localPath: path)
            }
        )
    }

    private func downloadAndPersistBlob(
        blobID: String,
        prepareDestination: @escaping @Sendable () throws -> URL,
        cachePrepErrorMessage: String,
        invalidateCoverCache: Bool,
        applyProtection: @escaping @Sendable (URL) -> Void,
        persistLocalPath: (SyncEngine, String) async throws(APIError) -> Void
    ) async throws(APIError) -> URL {
        let destinationURL: URL
        do {
            destinationURL = try await Task.detached(priority: .userInitiated) {
                try prepareDestination()
            }.value
        } catch {
            throw .localStorageFailed(cachePrepErrorMessage)
        }

        try await downloadAndDecryptBlob(
            blobID: blobID,
            destinationURL: destinationURL,
            invalidateCoverCache: invalidateCoverCache,
            applyProtection: applyProtection
        )

        let syncEngine = await resolveEngine()
        do {
            try await persistLocalPath(syncEngine, destinationURL.path)
        } catch {
            let coverStore = invalidateCoverCache ? coverFileStore : nil
            Task.detached(priority: .utility) {
                try? FileManager.default.removeItem(at: destinationURL)
                coverStore?.invalidateCache(forLocalPath: destinationURL.path)
            }
            throw error
        }
        return destinationURL
    }

    private func downloadAndDecryptBlob(
        blobID: String,
        destinationURL: URL,
        invalidateCoverCache: Bool,
        applyProtection: @escaping @Sendable (URL) -> Void
    ) async throws(APIError) {
        await waitForPauseCleanup()
        guard !Task.isCancelled else { throw .cancelled }
        let downloadKey = "\(blobID):\(destinationURL.path)"
        if let existingTask = inFlightBlobDownloads[downloadKey] {
            return try await awaitBlobTask(existingTask)
        }

        let task = Task<URL, Error> { @MainActor in
            defer { self.inFlightBlobDownloads.removeValue(forKey: downloadKey) }
            try await self.performDownloadAndDecryptBlob(
                blobID: blobID,
                destinationURL: destinationURL,
                invalidateCoverCache: invalidateCoverCache,
                applyProtection: applyProtection
            )
            return destinationURL
        }
        inFlightBlobDownloads[downloadKey] = task

        try await awaitBlobTask(task)
    }

    private func awaitBlobTask(_ task: Task<URL, Error>) async throws(APIError) {
        do {
            _ = try await task.value
        } catch let apiError as APIError {
            throw apiError
        } catch is CancellationError {
            throw .cancelled
        } catch {
            throw .unavailable("Could not download synced media.")
        }
    }

    private func performDownloadAndDecryptBlob(
        blobID: String,
        destinationURL: URL,
        invalidateCoverCache: Bool,
        applyProtection: @escaping @Sendable (URL) -> Void
    ) async throws(APIError) {
        guard !isLibrarySyncPaused else {
            throw .failedPrecondition("Turn on library sync to download this file.")
        }
        guard let credentials = await resolveVaultCredentials() else {
            throw .failedPrecondition("Unlock your library on this device to view synced media.")
        }

        let signedDownload = try await runAPICall { () async throws(APIError) in
            try await self.apiClient.getBlobDownloadURL(blobID: blobID)
        }

        guard !Task.isCancelled, !isLibrarySyncPaused else { throw .cancelled }
        let tempEncURL = FileManager.default.temporaryDirectory
            .appending(path: "enc-download-\(blobID)-\(UUIDv7.generate()).enc")

        do {
            try await mediaClient.downloadFile(from: signedDownload.downloadURL, to: tempEncURL)
        } catch {
            Task.detached(priority: .utility) {
                try? FileManager.default.removeItem(at: tempEncURL)
            }
            throw error
        }

        try await Self.decryptAndInstallBlob(
            from: tempEncURL,
            to: destinationURL,
            credentials: credentials,
            blobID: blobID,
            applyProtection: applyProtection,
            coverFileStore: invalidateCoverCache ? coverFileStore : nil
        )
    }

    private nonisolated static func decryptAndInstallBlob(
        from tempEncURL: URL,
        to destinationURL: URL,
        credentials: VaultSyncCredentials,
        blobID: String,
        applyProtection: @escaping @Sendable (URL) -> Void,
        coverFileStore: BookCoverFileStore?
    ) async throws(APIError) {
        let task = Task.detached(priority: .userInitiated) {
            defer { try? FileManager.default.removeItem(at: tempEncURL) }

            try Task.checkCancellation()
            let fileManager = FileManager.default
            let destinationDir = destinationURL.deletingLastPathComponent()
            do {
                try fileManager.createDirectory(
                    at: destinationDir,
                    withIntermediateDirectories: true
                )
            } catch {
                throw APIError.localStorageFailed("Could not create local cache directory.")
            }

            let stagingURL = destinationDir.appending(path: ".staging-\(UUIDv7.generate()).tmp")
            defer { try? fileManager.removeItem(at: stagingURL) }

            do {
                try VaultCrypto.decryptBlobFile(
                    from: tempEncURL,
                    to: stagingURL,
                    masterKey: credentials.masterKey,
                    userID: credentials.userID,
                    blobID: blobID
                )
                applyProtection(stagingURL)
            } catch {
                throw APIError.failedPrecondition("The app could not decrypt this file. Check library sync in Me.")
            }

            try Task.checkCancellation()
            do {
                if fileManager.fileExists(atPath: destinationURL.path) {
                    _ = try fileManager.replaceItemAt(destinationURL, withItemAt: stagingURL)
                } else {
                    try fileManager.moveItem(at: stagingURL, to: destinationURL)
                }
                coverFileStore?.invalidateCache(forLocalPath: destinationURL.path)
            } catch {
                throw APIError.localStorageFailed("Could not save decrypted media to local cache.")
            }
        }

        do {
            try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
        } catch let apiError as APIError {
            throw apiError
        } catch is CancellationError {
            throw .cancelled
        } catch {
            throw .localStorageFailed("Could not save decrypted media to local cache.")
        }
    }
}
