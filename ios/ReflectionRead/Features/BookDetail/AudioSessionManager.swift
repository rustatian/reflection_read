import AVFoundation

actor AudioSessionManager {
    static let shared = AudioSessionManager()

    private var generation: UInt64 = 0

    func activateForRecording() throws -> UInt64 {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .spokenAudio, options: [.defaultToSpeaker, .allowBluetoothHFP])
        try session.setActive(true)
        generation &+= 1
        return generation
    }

    func activateForPlayback() throws -> UInt64 {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .spokenAudio, options: [])
        try session.setActive(true)
        generation &+= 1
        return generation
    }

    func deactivate(generation expectedGeneration: UInt64) {
        guard expectedGeneration == generation else { return }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
