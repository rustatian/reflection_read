import Foundation
import ReflectionReadCore

enum AskMyNotesThreadTarget: Hashable, Sendable {
    case thread(id: String)
    case legacy

    var threadID: String? {
        switch self {
        case let .thread(id): id
        case .legacy: nil
        }
    }
}

struct AskMyNotesThreadSummary: Identifiable, Equatable, Sendable {
    let target: AskMyNotesThreadTarget
    let title: String
    let lastPreview: String
    let messageCount: Int
    let updatedAt: Date

    var id: String {
        switch target {
        case let .thread(id): id
        case .legacy: "legacy"
        }
    }
}

enum AskMyNotesThreadListBuilder {
    static func build(
        threads: [LocalAskNoteThread],
        messages: [LocalAskNoteMessage]
    ) -> [AskMyNotesThreadSummary] {
        let threadsByID = Dictionary(
            threads.map { ($0.id, $0) },
            uniquingKeysWith: { lhs, rhs in
                lhs.updatedAt >= rhs.updatedAt ? lhs : rhs
            }
        )

        var messagesByThreadID: [String: [LocalAskNoteMessage]] = [:]
        var legacyMessages: [LocalAskNoteMessage] = []

        for message in messages where message.deletedAt == nil {
            if let threadID = message.threadID {
                messagesByThreadID[threadID, default: []].append(message)
            } else {
                legacyMessages.append(message)
            }
        }

        for key in messagesByThreadID.keys {
            messagesByThreadID[key]?.sort(by: chronologicalSort)
        }
        legacyMessages.sort(by: chronologicalSort)

        var summaries: [AskMyNotesThreadSummary] = []
        var coveredThreadIDs: Set<String> = []

        for thread in threads where thread.deletedAt == nil {
            coveredThreadIDs.insert(thread.id)
            let threadMessages = messagesByThreadID[thread.id] ?? []
            let lastMessage = threadMessages.last
            let latestDate = max(
                thread.updatedAt,
                lastMessage?.updatedAt ?? thread.updatedAt,
                lastMessage?.createdAt ?? thread.updatedAt
            )
            summaries.append(
                AskMyNotesThreadSummary(
                    target: .thread(id: thread.id),
                    title: thread.title,
                    lastPreview: normalizedPreview(lastMessage?.text),
                    messageCount: threadMessages.count,
                    updatedAt: latestDate
                )
            )
        }

        for (threadID, threadMessages) in messagesByThreadID where !coveredThreadIDs.contains(threadID) {
            let visibleMessages: [LocalAskNoteMessage]
            if let tombstonedThread = threadsByID[threadID] {
                let tombstoneCutoff = tombstonedThread.deletedAt ?? tombstonedThread.updatedAt
                visibleMessages = threadMessages.filter { $0.updatedAt > tombstoneCutoff }
            } else {
                visibleMessages = threadMessages
            }
            guard !visibleMessages.isEmpty else { continue }

            let title = derivedTitle(
                from: visibleMessages,
                emptyFallback: AskMyNotesThreadTitle.fallbackTitle
            )
            let lastMessage = visibleMessages.last
            let latestDate = max(
                lastMessage?.updatedAt ?? .distantPast,
                lastMessage?.createdAt ?? .distantPast
            )
            summaries.append(
                AskMyNotesThreadSummary(
                    target: .thread(id: threadID),
                    title: title,
                    lastPreview: normalizedPreview(lastMessage?.text),
                    messageCount: visibleMessages.count,
                    updatedAt: latestDate
                )
            )
        }

        if !legacyMessages.isEmpty {
            let title = derivedTitle(
                from: legacyMessages,
                emptyFallback: AskMyNotesThreadTitle.legacyFallbackTitle
            )
            let lastMessage = legacyMessages.last
            let latestDate = max(
                lastMessage?.updatedAt ?? .distantPast,
                lastMessage?.createdAt ?? .distantPast
            )
            summaries.append(
                AskMyNotesThreadSummary(
                    target: .legacy,
                    title: title,
                    lastPreview: normalizedPreview(lastMessage?.text),
                    messageCount: legacyMessages.count,
                    updatedAt: latestDate
                )
            )
        }

        return summaries.sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt {
                return lhs.updatedAt > rhs.updatedAt
            }
            return lhs.id > rhs.id
        }
    }

    private static func chronologicalSort(_ lhs: LocalAskNoteMessage, _ rhs: LocalAskNoteMessage) -> Bool {
        if lhs.createdAt != rhs.createdAt {
            return lhs.createdAt < rhs.createdAt
        }
        return lhs.id < rhs.id
    }

    private static func derivedTitle(from messages: [LocalAskNoteMessage], emptyFallback: String) -> String {
        if let firstQuestion = messages.first(where: {
            $0.role == .user && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        })?.text {
            return AskMyNotesThreadTitle.defaultTitle(from: firstQuestion)
        }
        return emptyFallback
    }

    private static func normalizedPreview(_ text: String?) -> String {
        guard let text else { return "" }
        return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
