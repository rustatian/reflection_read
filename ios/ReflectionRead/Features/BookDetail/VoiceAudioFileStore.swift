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
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        var mutableURL = url
        try mutableURL.setResourceValues(resourceValues)
        try FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
    }

    func wipeAllStoredAudio() {
        if let dir = try? audioDirectory() {
            try? FileManager.default.removeItem(at: dir)
        }
    }

    private func audioDirectory() throws -> URL {
        let directory: URL
        if let audioDirectoryOverride {
            directory = audioDirectoryOverride
        } else {
            let base = try FileManager.default.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )
            directory = base.appending(path: "ReflectionRead/Audio", directoryHint: .isDirectory)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? applyProtection(to: directory)
        return directory
    }
}
