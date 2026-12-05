import Foundation

public struct StatelessReaderProfileInput: Sendable, Equatable {
    public let displayName: String
    public let roleHeadline: String
    public let bio: String
    public let focusSkills: [String]

    public init(
        displayName: String = "",
        roleHeadline: String = "",
        bio: String = "",
        focusSkills: [String] = []
    ) {
        self.displayName = displayName
        self.roleHeadline = roleHeadline
        self.bio = bio
        self.focusSkills = focusSkills
    }
}
