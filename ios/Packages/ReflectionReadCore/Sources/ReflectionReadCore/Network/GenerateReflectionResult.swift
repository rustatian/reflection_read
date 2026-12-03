public struct GenerateReflectionResult: Sendable, Equatable {
    public let reflection: ReflectionDTO
    public let actions: [ReflectionActionDTO]
    public let queued: Bool

    public init(
        reflection: ReflectionDTO,
        actions: [ReflectionActionDTO] = [],
        queued: Bool = false
    ) {
        self.reflection = reflection
        self.actions = actions
        self.queued = queued
    }
}
