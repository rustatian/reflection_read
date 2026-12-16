import Foundation

enum ReaderDayDivider: Equatable, Sendable {
    case today
    case yesterday
    case date(Date)
}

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

    func readerDayDivider(now: Date = Date(), calendar: Calendar = .current) -> ReaderDayDivider {
        if calendar.isDate(self, inSameDayAs: now) {
            return .today
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
            calendar.isDate(self, inSameDayAs: yesterday)
        {
            return .yesterday
        }
        return .date(self)
    }
}
