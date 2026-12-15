import Foundation

struct VoiceAudioFileStore: Sendable {
    static let shared = VoiceAudioFileStore()

    private let audioDirectoryOverride: URL?

    init(audioDirectory: URL? = nil) {
        self.audioDirectoryOverride = audioDirectory
    }

    init(baseDirectory: URL) {
        self.audioDirectoryOverride = baseDirectory.appending(path: "Audio", directoryHint: .isDirectory)
    }

    func audioFileURL(noteID: String) throws -> URL {
        let directory = try audioDirectory()
        return directory.appending(path: "\(noteID).m4a")
    }

    func applyProtection(to url: URL) throws {
        try LocalMediaFileProtection.apply(to: url)
    }

    func wipeAllStoredAudio() {
        guard let dir = try? resolvedAudioDirectoryURL(createBaseDirectory: false),
            FileManager.default.fileExists(atPath: dir.path)
        else {
            return
        }
        try? FileManager.default.removeItem(at: dir)
    }

    private func audioDirectory() throws -> URL {
        let directory = try resolvedAudioDirectoryURL(createBaseDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? applyProtection(to: directory)
        return directory
    }

    private func resolvedAudioDirectoryURL(createBaseDirectory: Bool) throws -> URL {
        if let audioDirectoryOverride {
            return audioDirectoryOverride
        }
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: createBaseDirectory
        )
        return base.appending(path: "ReflectionRead/Audio", directoryHint: .isDirectory)
    }
}
