import Foundation

private enum ReaderTimestampFormatStyles {
    static let date = Date.FormatStyle.dateTime.month(.abbreviated).day().year()
    static let time = Date.FormatStyle.dateTime.hour().minute()
}

extension Date {
    var readerTimestamp: String {
        let datePart = formatted(ReaderTimestampFormatStyles.date)
        let timePart = formatted(ReaderTimestampFormatStyles.time)
        return "\(datePart) · \(timePart)"
    }
}
