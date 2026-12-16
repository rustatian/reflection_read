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

    var readerTime: String {
        formatted(ReaderTimestampFormatStyles.time)
    }

    func readerDayDividerLabel(now: Date = Date(), calendar: Calendar = .current) -> String {
        if calendar.isDate(self, inSameDayAs: now) {
            return "Today"
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
            calendar.isDate(self, inSameDayAs: yesterday)
        {
            return "Yesterday"
        }
        var style = ReaderTimestampFormatStyles.date
        style.calendar = calendar
        style.timeZone = calendar.timeZone
        return formatted(style)
    }
}
