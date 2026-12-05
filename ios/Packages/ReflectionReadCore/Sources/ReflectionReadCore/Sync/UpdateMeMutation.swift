public struct UpdateMeMutation: Codable, Sendable, Equatable {
    public let displayName: String?
    public let roleHeadline: PatchValue<String>
    public let bio: PatchValue<String>
    public let focusSkills: [String]?

    public init(
        displayName: String? = nil,
        roleHeadline: PatchValue<String> = .unchanged,
        bio: PatchValue<String> = .unchanged,
        focusSkills: [String]? = nil
    ) {
        self.displayName = displayName
        self.roleHeadline = roleHeadline
        self.bio = bio
        self.focusSkills = focusSkills
    }
}
