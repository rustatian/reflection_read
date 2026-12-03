public struct UpdateMeMutation: Codable, Sendable, Equatable {
    public let displayName: String?
    public let roleHeadline: PatchValue<String>
    public let bio: PatchValue<String>
    public let avatarGCSKey: PatchValue<String>
    public let focusSkills: [String]?

    public init(
        displayName: String? = nil,
        roleHeadline: PatchValue<String> = .unchanged,
        bio: PatchValue<String> = .unchanged,
        avatarGCSKey: PatchValue<String> = .unchanged,
        focusSkills: [String]? = nil
    ) {
        self.displayName = displayName
        self.roleHeadline = roleHeadline
        self.bio = bio
        self.avatarGCSKey = avatarGCSKey
        self.focusSkills = focusSkills
    }

    public var updateMaskPaths: [String] {
        var paths: [String] = []
        if displayName != nil { paths.append("display_name") }
        if roleHeadline != .unchanged { paths.append("role_headline") }
        if bio != .unchanged { paths.append("bio") }
        if avatarGCSKey != .unchanged { paths.append("avatar_gcs_key") }
        if focusSkills != nil { paths.append("focus_skills") }
        return paths
    }
}
