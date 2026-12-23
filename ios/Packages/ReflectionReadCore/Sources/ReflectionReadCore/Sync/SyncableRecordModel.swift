import Foundation

protocol SyncVersionedModel: AnyObject {
    var recordVersion: Int64 { get set }
    var syncSeq: Int64 { get set }
}

protocol SyncableRecordModel: SyncVersionedModel {
    var id: String { get }
    var updatedAt: Date { get set }
    var deletedAt: Date? { get set }
}

extension LocalBook: SyncableRecordModel {}
extension LocalNote: SyncableRecordModel {}
extension LocalQuote: SyncableRecordModel {}
extension LocalAskNoteThread: SyncableRecordModel {}
extension LocalAskNoteMessage: SyncableRecordModel {}
extension LocalReflection: SyncableRecordModel {}
extension LocalReflectionAction: SyncableRecordModel {}
extension LocalReflectAnswer: SyncableRecordModel {}
extension LocalInsightSnapshot: SyncableRecordModel {}
extension LocalSkill: SyncableRecordModel {}
extension LocalReaderProfile: SyncVersionedModel {}
