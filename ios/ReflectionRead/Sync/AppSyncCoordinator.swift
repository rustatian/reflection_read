import Foundation
import Network
import Observation
import OSLog
import ReflectionReadCore
import SwiftData

@MainActor
@Observable
final class AppSyncCoordinator {
    private static let logger = Logger(
        subsystem: "com.rustatian.reflectionread",
        category: "AppSyncCoordinator"
    )

    private(set) var isSyncing = false
    private(set) var lastSyncedAt: Date?
    private(set) var pendingOutboxCount = 0
    var onUnauthenticated: (@MainActor () async -> Void)?

    private let modelContainer: ModelContainer
    private let apiClient: any APIClientProtocol
    private let mediaClient: any MediaTransferClientProtocol
    private var engineTask: Task<SyncEngine, Never>?
    private var monitorTask: Task<Void, Never>?
    private var activeSyncCount = 0

    init(
        modelContainer: ModelContainer,
        apiClient: any APIClientProtocol,
        mediaClient: any MediaTransferClientProtocol
    ) {
        self.modelContainer = modelContainer
        self.apiClient = apiClient
        self.mediaClient = mediaClient
    }

    func startMonitoring() {
        guard monitorTask == nil else { return }

        let (stream, continuation) = AsyncStream.makeStream(
            of: Bool.self,
            bufferingPolicy: .bufferingNewest(1)
        )
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in
            continuation.yield(path.status == .satisfied)
        }
        let queue = DispatchQueue(label: "com.rustatian.reflectionread.network-monitor")
        monitor.start(queue: queue)
        continuation.onTermination = { _ in
            monitor.cancel()
        }

        monitorTask = Task { [weak self] in
            var hasSeenInitialPath = false
            var wasSatisfied = false
            for await isSatisfied in stream {
                guard let self, !Task.isCancelled else { break }
                if hasSeenInitialPath && isSatisfied && !wasSatisfied {
                    await self.syncNow(ignoreBackoff: true)
                }
                hasSeenInitialPath = true
                wasSatisfied = isSatisfied
            }
        }
    }

    func stopMonitoring() {
        monitorTask?.cancel()
        monitorTask = nil
    }

    func syncNow(ignoreBackoff: Bool = false) async {
        let syncEngine = await resolveEngine()
        activeSyncCount += 1
        isSyncing = true
        defer {
            activeSyncCount -= 1
            isSyncing = activeSyncCount > 0
        }

        do {
            let report = try await syncEngine.syncNow(ignoreBackoff: ignoreBackoff)
            pendingOutboxCount = report.pendingOutboxCount
            lastSyncedAt = Date()
        } catch .cancelled {
            return
        } catch .unauthenticated {
            if let onUnauthenticated {
                await onUnauthenticated()
            } else {
                await wipeLocalData()
            }
        } catch {
            Self.logger.error("Sync failed: \(error.localizedDescription, privacy: .private)")
            if let count = try? await syncEngine.pendingOutboxCount() {
                pendingOutboxCount = count
            }
        }
    }

    func wipeLocalData() async {
        stopMonitoring()
        let syncEngine = await resolveEngine()
        do {
            try await syncEngine.wipeAllLocalData()
            pendingOutboxCount = 0
            lastSyncedAt = nil
        } catch {
            Self.logger.error("Local store wipe failed: \(error.localizedDescription, privacy: .private)")
        }
    }

    private func resolveEngine() async -> SyncEngine {
        if let engineTask {
            return await engineTask.value
        }
        let container = modelContainer
        let api = apiClient
        let media = mediaClient
        let task = Task<SyncEngine, Never> {
            await SyncEngine.create(
                modelContainer: container,
                apiClient: api,
                mediaClient: media
            )
        }
        engineTask = task
        return await task.value
    }
}
