import Foundation

public struct DataExportArchive: Equatable, Sendable {
    public let jsonData: Data
    public let filename: String
    public let exportedAt: Date
    public let schemaVersion: String

    public init(
        jsonData: Data,
        filename: String,
        exportedAt: Date,
        schemaVersion: String
    ) {
        self.jsonData = jsonData
        self.filename = filename
        self.exportedAt = exportedAt
        self.schemaVersion = schemaVersion
    }
}
