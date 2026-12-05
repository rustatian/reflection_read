import Foundation

public struct StatelessThemeShareInput: Sendable, Equatable {
    public let name: String
    public let percentage: Int32
    public let bookCount: Int32

    public init(name: String, percentage: Int32, bookCount: Int32) {
        self.name = name
        self.percentage = percentage
        self.bookCount = bookCount
    }
}
