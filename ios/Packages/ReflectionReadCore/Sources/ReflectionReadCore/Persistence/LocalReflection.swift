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
        self.themesData = Self.encodeThemes(themes)
        self.personalConnectionsAnswerID = personalConnectionsAnswerID
        self.sourceNoteFingerprintsData = Self.encodeFingerprints(sourceNoteFingerprints)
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
        get { Self.decodeThemes(from: themesData) }
        set { themesData = Self.encodeThemes(newValue) }
    }

    public var sourceNoteFingerprints: [String: String] {
        get { Self.decodeFingerprints(from: sourceNoteFingerprintsData) }
        set { sourceNoteFingerprintsData = Self.encodeFingerprints(newValue) }
    }

    private static func encodeThemes(_ themes: [ReflectionTheme]) -> Data {
        guard !themes.isEmpty else { return Data() }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(themes)) ?? Data()
    }

    private static func decodeThemes(from data: Data) -> [ReflectionTheme] {
        guard !data.isEmpty else { return [] }
        return (try? JSONDecoder().decode([ReflectionTheme].self, from: data)) ?? []
    }

    private static func encodeFingerprints(_ fingerprints: [String: String]) -> Data {
        guard !fingerprints.isEmpty else { return Data() }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(fingerprints)) ?? Data()
    }

    private static func decodeFingerprints(from data: Data) -> [String: String] {
        guard !data.isEmpty else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }
}
