public struct VoiceNoteInitResult: Sendable, Equatable {
    public let note: NoteDTO
    public let upload: SignedUploadInfo

    public init(note: NoteDTO, upload: SignedUploadInfo) {
        self.note = note
        self.upload = upload
    }
}
