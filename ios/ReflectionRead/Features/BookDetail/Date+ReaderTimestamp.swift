import Foundation

extension Date {
    var readerTimestamp: String {
        let datePart = formatted(.dateTime.month(.abbreviated).day().year())
        let timePart = formatted(.dateTime.hour().minute())
        return "\(datePart) · \(timePart)"
    }
}
