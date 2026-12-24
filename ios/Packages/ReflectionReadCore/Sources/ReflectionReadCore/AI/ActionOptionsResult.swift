import Foundation

public struct ActionOptionsResult: Sendable, Equatable {
    public let options: [String]
    public let insufficientNotes: Bool

    public init(options: [String], insufficientNotes: Bool = false) {
        self.options = options
        self.insufficientNotes = insufficientNotes
    }
}
