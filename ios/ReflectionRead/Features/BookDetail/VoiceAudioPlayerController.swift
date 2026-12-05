import AVFoundation
import Foundation
import Observation
import OSLog
import ReflectionReadCore

@MainActor
@Observable
final class VoiceAudioPlayerController {
    typealias DownloadAudioAction = @MainActor (String) async throws(APIError) -> URL

    private static let logger = Logger(
        subsystem: "com.rustatian.reflectionread",
        category: "VoiceAudioPlayerController"
    )

    private(set) var playingNoteID: String?
    private(set) var loadingNoteID: String?
    private(set) var isPlaying = false
    private(set) var progress: Double = 0
    private(set) var currentTime: TimeInterval = 0
    private(set) var duration: TimeInterval = 0
    var errorMessage: String?

    private let downloadAudioAction: DownloadAudioAction
    private var player: AVAudioPlayer?
    private var playerDelegate: PlayerDelegate?
    private var downloadTask: Task<URL, Error>?
    private var progressTask: Task<Void, Never>?
    private var interruptionObserver: NSObjectProtocol?
    private var routeChangeObserver: NSObjectProtocol?
    private var playbackGeneration = 0

    init(downloadAudio: @escaping DownloadAudioAction) {
        self.downloadAudioAction = downloadAudio
    }

    isolated deinit {
        downloadTask?.cancel()
        progressTask?.cancel()
        if let interruptionObserver {
            NotificationCenter.default.removeObserver(interruptionObserver)
        }
        if let routeChangeObserver {
            NotificationCenter.default.removeObserver(routeChangeObserver)
        }
        player?.stop()
    }

    func togglePlayback(noteID: String, localAudioPath: String?) async {
        errorMessage = nil

        if loadingNoteID == noteID {
            stop()
            return
        }

        if playingNoteID == noteID, let player {
            if isPlaying {
                player.pause()
                isPlaying = false
                progressTask?.cancel()
                progressTask = nil
            } else {
                let resumeGeneration = playbackGeneration
                do {
                    try await AudioSessionManager.shared.activateForPlayback()
                    guard playbackGeneration == resumeGeneration, let activePlayer = self.player else { return }
                    if activePlayer.play() {
                        isPlaying = true
                        startProgressLoop()
                    } else {
                        stop()
                        errorMessage = "Could not resume audio playback."
                    }
                } catch {
                    stop()
                    errorMessage = "Could not resume audio playback."
                }
            }
            return
        }

        stop()
        playbackGeneration += 1
        let generation = playbackGeneration

        let audioURL: URL
        if let localAudioPath, !localAudioPath.isEmpty, FileManager.default.fileExists(atPath: localAudioPath) {
            audioURL = URL(fileURLWithPath: localAudioPath)
        } else {
            loadingNoteID = noteID
            let action = downloadAudioAction
            let task = Task<URL, Error> {
                try await action(noteID)
            }
            downloadTask = task
            defer {
                if playbackGeneration == generation {
                    loadingNoteID = nil
                    downloadTask = nil
                }
            }
            do {
                audioURL = try await task.value
            } catch APIError.cancelled, is CancellationError {
                return
            } catch let apiError as APIError {
                if playbackGeneration == generation {
                    errorMessage = AppErrorMapper.message(for: apiError, context: .playAudio)
                }
                return
            } catch {
                if playbackGeneration == generation {
                    errorMessage = "Could not download voice note."
                }
                return
            }
            guard !Task.isCancelled, playbackGeneration == generation else { return }
        }

        do {
            try await AudioSessionManager.shared.activateForPlayback()
            guard !Task.isCancelled, playbackGeneration == generation else {
                await AudioSessionManager.shared.deactivate()
                return
            }
            let audioPlayer = try AVAudioPlayer(contentsOf: audioURL)
            let delegate = PlayerDelegate(
                onFinish: { [weak self] in
                    self?.stop()
                },
                onError: { [weak self] in
                    self?.stop()
                    self?.errorMessage = "Could not play this voice note."
                }
            )
            audioPlayer.delegate = delegate
            audioPlayer.prepareToPlay()
            guard audioPlayer.play() else {
                stop()
                errorMessage = "Could not start audio playback."
                return
            }

            self.player = audioPlayer
            self.playerDelegate = delegate
            self.playingNoteID = noteID
            self.duration = audioPlayer.duration
            self.currentTime = 0
            self.progress = 0
            self.isPlaying = true

            installSessionObservers()
            startProgressLoop()
        } catch {
            Self.logger.error("Voice playback failed: \(error.localizedDescription, privacy: .private)")
            errorMessage = "Could not open the voice recording."
            stop()
        }
    }

    func seek(noteID: String, fraction: Double) {
        guard playingNoteID == noteID, let player, player.duration > 0 else { return }
        let clamped = min(1, max(0, fraction))
        let targetTime = player.duration * clamped
        player.currentTime = targetTime
        currentTime = targetTime
        progress = clamped
    }

    func stop() {
        playbackGeneration += 1
        downloadTask?.cancel()
        downloadTask = nil
        progressTask?.cancel()
        progressTask = nil
        removeSessionObservers()

        player?.stop()
        player = nil
        playerDelegate = nil
        playingNoteID = nil
        loadingNoteID = nil
        isPlaying = false
        progress = 0
        currentTime = 0
        duration = 0

        Task {
            await AudioSessionManager.shared.deactivate()
        }
    }

    private func startProgressLoop() {
        progressTask?.cancel()
        progressTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(60))
                guard !Task.isCancelled, let self, let player = self.player, self.isPlaying else {
                    break
                }
                self.currentTime = player.currentTime
                self.duration = player.duration
                self.progress = player.duration > 0 ? min(1, max(0, player.currentTime / player.duration)) : 0
            }
        }
    }

    private func installSessionObservers() {
        removeSessionObservers()
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.didBecomeInactiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isPlaying else { return }
                self.player?.pause()
                self.isPlaying = false
                self.progressTask?.cancel()
                self.progressTask = nil
            }
        }

        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let reasonValue = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            Task { @MainActor [weak self] in
                guard let self, let reasonValue,
                      let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue),
                      reason == .oldDeviceUnavailable else {
                    return
                }
                self.player?.pause()
                self.isPlaying = false
                self.progressTask?.cancel()
                self.progressTask = nil
            }
        }
    }

    private func removeSessionObservers() {
        if let interruptionObserver {
            NotificationCenter.default.removeObserver(interruptionObserver)
            self.interruptionObserver = nil
        }
        if let routeChangeObserver {
            NotificationCenter.default.removeObserver(routeChangeObserver)
            self.routeChangeObserver = nil
        }
    }
}

private final class PlayerDelegate: NSObject, AVAudioPlayerDelegate, Sendable {
    private let onFinish: @MainActor @Sendable () -> Void
    private let onError: @MainActor @Sendable () -> Void

    init(
        onFinish: @escaping @MainActor @Sendable () -> Void,
        onError: @escaping @MainActor @Sendable () -> Void
    ) {
        self.onFinish = onFinish
        self.onError = onError
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [onFinish] in
            onFinish()
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: (any Error)?) {
        Task { @MainActor [onError] in
            onError()
        }
    }
}
