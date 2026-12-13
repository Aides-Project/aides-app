import Foundation

public enum MemorySensitivity: String, Codable, Sendable {
    case localOnly, cloudAllowed
}

public struct MemoryRecord: Codable, Identifiable, Sendable {
    public let id: UUID
    public let key: String
    public var value: String
    public let scope: String
    public var source: String
    public var sensitivity: MemorySensitivity
    public var updatedAt: Date

    public init(
        key: String, value: String, scope: String = "global", source: String,
        sensitivity: MemorySensitivity = .localOnly, now: Date = .now
    ) {
        id = UUID()
        self.key = key
        self.value = value
        self.scope = scope
        self.source = source
        self.sensitivity = sensitivity
        updatedAt = now
    }
}

public struct ChatHistoryExcerpt: Codable, Sendable {
    public let chatID: UUID
    public let messageID: UUID
    public let text: String

    public init(chatID: UUID, messageID: UUID, text: String) {
        self.chatID = chatID
        self.messageID = messageID
        self.text = text
    }
}

public struct ContextExcerpt: Sendable {
    public let excerpts: [ChatHistoryExcerpt]
    public let recentMessages: [Message]
}

public enum ContextBuilder {
    public static func build(
        for chat: Chat, through message: UUID?, question: String,
        preference: String, characterBudget: Int = 12_000
    ) -> ContextExcerpt {
        let history = message.flatMap { id in
            chat.messages.firstIndex(where: { $0.id == id })
        }.map { Array(chat.messages.prefix($0 + 1)) } ?? chat.messages
        let live = Array(history.suffix(10))
        let terms = Set(words(question))
        let earlier = history.dropLast(live.count)
        let ranked = earlier.enumerated().filter { _, item in item.role == .user && score(terms, in: item.text, query: question) > 0 }.sorted { left, right in
            let first = score(terms, in: left.element.text, query: question)
            let second = score(terms, in: right.element.text, query: question)
            if first == second { return left.offset > right.offset }
            return first > second
        }
        let excerpts = ranked.prefix(8).sorted { $0.offset < $1.offset }.map { _, item in
            ChatHistoryExcerpt(chatID: chat.id, messageID: item.id, text: String(item.text.prefix(350)))
        }
        let excerptCost = excerpts.reduce(0) { $0 + $1.text.count + 2 * 36 }
        var remaining = max(characterBudget - preference.prefix(2_000).count - excerptCost, 2_000)
        var retained: [Message] = []
        for item in live.reversed() {
            if item.id == message {
                // The current request is required. Only older messages compete for the remaining budget.
                retained.append(item)
                remaining -= question.count
                continue
            }
            guard item.text.count <= remaining else { break }
            retained.append(item)
            remaining -= item.text.count
        }
        return ContextExcerpt(excerpts: excerpts, recentMessages: Array(retained.reversed()))
    }

    public static func score(_ query: String, in text: String) -> Int {
        let terms = Set(words(query).filter { $0.count > 1 || query.count == 1 })
        return score(terms, in: text, query: query)
    }

    private static func words(_ input: String) -> [String] {
        input.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).flatMap { part in
            let characters = Array(part)
            var terms = [String(part)]
            for (first, second) in zip(characters, characters.dropFirst()) where isHan(first) && isHan(second) {
                terms.append(String([first, second]))
            }
            return terms
        }
    }

    private static func isHan(_ character: Character) -> Bool {
        character.unicodeScalars.contains {
            (0x3400...0x9FFF).contains($0.value) || (0x20000...0x323AF).contains($0.value)
        }
    }

    private static func score(_ terms: Set<String>, in text: String, query: String) -> Int {
        let textWords = Set(words(text))
        let keywordScore = terms.intersection(textWords).count
        let substringScore = terms.filter { $0.count >= 2 && text.localizedCaseInsensitiveContains($0) }.count
        return keywordScore + substringScore + (query.count >= 2 && text.localizedCaseInsensitiveContains(query) ? 3 : 0)
    }
}
