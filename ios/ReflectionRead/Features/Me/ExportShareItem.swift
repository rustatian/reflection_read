import Foundation

struct ExportShareItem: Identifiable, Sendable {
    let id = UUID()
    let fileURL: URL
}
