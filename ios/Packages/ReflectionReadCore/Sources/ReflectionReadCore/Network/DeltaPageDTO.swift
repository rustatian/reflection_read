import Foundation

public struct DeltaPageDTO: Sendable, Equatable {
    public let nextCursor: Int64
    public let hasMore: Bool
    public let serverTime: Date
    public let books: [UserBookDTO]
    public let skills: [UserSkillInfo]
    public let notes: [NoteDTO]
    public let reflections: [ReflectionDTO]
    public let actions: [ReflectionActionDTO]
    public let insightSnapshots: [InsightSnapshotDTO]
    public let profile: ReaderProfile?
    public let entitlement: EntitlementInfo?

    public init(
        nextCursor: Int64,
        hasMore: Bool,
        serverTime: Date,
        books: [UserBookDTO] = [],
        skills: [UserSkillInfo] = [],
        notes: [NoteDTO] = [],
        reflections: [ReflectionDTO] = [],
        actions: [ReflectionActionDTO] = [],
        insightSnapshots: [InsightSnapshotDTO] = [],
        profile: ReaderProfile? = nil,
        entitlement: EntitlementInfo? = nil
    ) {
        self.nextCursor = nextCursor
        self.hasMore = hasMore
        self.serverTime = serverTime
        self.books = books
        self.skills = skills
        self.notes = notes
        self.reflections = reflections
        self.actions = actions
        self.insightSnapshots = insightSnapshots
        self.profile = profile
        self.entitlement = entitlement
    }
}
