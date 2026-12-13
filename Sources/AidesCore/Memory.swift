import Foundation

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

public enum ContextBuilder {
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
