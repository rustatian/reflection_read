import Foundation
import SwiftData

@Model
public final class LocalReflection {
    #Unique<LocalReflection>([\.id])
    #Index<LocalReflection>([\.userBookID, \.version], [\.deletedAt])

    public var id: String
    public var userBookID: String
    public var version: Int
    public var statusRaw: String
    public var whatStayed: String?
    public var whereStuck: String?
    public var ahaMoments: String?
    public var personalConnections: String?
    public var summaryShort: String?
    public var usesStructuredThemes: Bool = false
    public var themesData: Data = Data()
    public var personalConnectionsAnswerID: String? = nil
    public var sourceNoteFingerprintsData: Data = Data()
    public var sourceNotesWatermark: Int64
    public var generatedAt: Date?
    public var stale: Bool
    public var updatedAt: Date
    public var deletedAt: Date?
    public var syncSeq: Int64
    public var recordVersion: Int64 = 0

    public init(
        id: String,
        userBookID: String,
        version: Int = 1,
        status: ReflectionStatusValue = .queued,
        whatStayed: String? = nil,
        whereStuck: String? = nil,
        ahaMoments: String? = nil,
        personalConnections: String? = nil,
        summaryShort: String? = nil,
        usesStructuredThemes: Bool = false,
        themes: [ReflectionTheme] = [],
        personalConnectionsAnswerID: String? = nil,
        sourceNoteFingerprints: [String: String] = [:],
        sourceNotesWatermark: Int64 = 0,
        generatedAt: Date? = nil,
        stale: Bool = false,
        updatedAt: Date = Date(),
        deletedAt: Date? = nil,
        syncSeq: Int64 = 0,
        recordVersion: Int64 = 0
    ) {
        self.id = id
        self.userBookID = userBookID
        self.version = version
        self.statusRaw = status.rawValue
        self.whatStayed = whatStayed
        self.whereStuck = whereStuck
        self.ahaMoments = ahaMoments
        self.personalConnections = personalConnections
        self.summaryShort = summaryShort
        self.usesStructuredThemes = usesStructuredThemes
        self.themesData = Self.encodeJSON(themes)
        self.personalConnectionsAnswerID = personalConnectionsAnswerID
        self.sourceNoteFingerprintsData = Self.encodeJSON(sourceNoteFingerprints)
        self.sourceNotesWatermark = sourceNotesWatermark
        self.generatedAt = generatedAt
        self.stale = stale
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
        self.syncSeq = syncSeq
        self.recordVersion = recordVersion
    }

    public var status: ReflectionStatusValue {
        get { ReflectionStatusValue(rawValue: statusRaw) ?? .unspecified }
        set { statusRaw = newValue.rawValue }
    }

    public var themes: [ReflectionTheme] {
        get { Self.decodeJSON([ReflectionTheme].self, from: themesData, default: []) }
        set { themesData = Self.encodeJSON(newValue) }
    }

    public var sourceNoteFingerprints: [String: String] {
        get { Self.decodeJSON([String: String].self, from: sourceNoteFingerprintsData, default: [:]) }
        set { sourceNoteFingerprintsData = Self.encodeJSON(newValue) }
    }

    private static func encodeJSON<T: Encodable & Collection>(_ value: T) -> Data {
        guard !value.isEmpty else { return Data() }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(value)) ?? Data()
    }

    private static func decodeJSON<T: Decodable>(_ type: T.Type, from data: Data, default fallback: T) -> T {
        guard !data.isEmpty else { return fallback }
        return (try? JSONDecoder().decode(type, from: data)) ?? fallback
    }
}
