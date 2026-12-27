import AidesCore
import SwiftUI

/// A display number belongs to a message, not to a trace handle. The same
/// label may refer to two different documents or two immutable revisions.
struct ChatCitationIndex {
    struct Entry: Identifiable {
        let source: ContextCitation
        let number: Int?
        var excerpt: String?
        var id: String { source.id }

        @MainActor var title: String {
            let caption = ChatCitation.caption(source, chinese: DesktopLocalization.shared.language.resolved == .simplifiedChinese)
            guard let number else { return caption }
            return "\(number)   " + caption
        }
    }

    private struct Identity: Hashable {
        let kind: ContextKind
        let location: SourceLocation
    }

    private(set) var entries = [Entry]()
    private var anchors = [String: String]()
    var count: Int { entries.count { $0.number != nil } }

    init(_ response: ChatCitationTrace, blocks: [MessageBlock]) {
        let candidates = response.trace.sources
        let groups = Dictionary(grouping: candidates, by: \.id)
        let unique = candidates.filter {
            $0.kind != .progress && groups[$0.id]?.count == 1 &&
                ($0.kind != .reference || ChatCitation.validKey($0.id))
        }
        var ordered = [ContextCitation]()
        var paragraph = [String: ContextCitation]()
        for block in blocks where block.kind == "markdown" && block.artifact == nil && block.payload == nil {
            guard let key = response.anchors[block.id], block.id.hasPrefix("src1:\(key):"),
                  block.id.hasSuffix(":excerpt") || block.id.hasSuffix(":summary"),
                  let source = unique.first(where: { $0.kind == .reference && $0.id == key }) else { continue }
            ordered.append(source)
            paragraph[block.id] = source
        }
        ordered += unique.filter { $0.kind == .reference }
        ordered += unique.filter { $0.kind != .reference }
        var indices = [Identity: Int]()
        for source in ordered {
            let identity = Identity(kind: source.kind, location: source.location)
            guard indices[identity] == nil else { continue }
            indices[identity] = entries.count
            entries.append(Entry(source: source, number: source.kind == .reference ? entries.count + 1 : nil))
        }
        for block in blocks {
            guard let source = paragraph[block.id],
                  let index = indices[Identity(kind: source.kind, location: source.location)] else { continue }
            anchors[block.id] = entries[index].id
            if block.id.hasSuffix(":excerpt") { entries[index].excerpt = block.fallback }
        }
    }

    subscript(block: MessageBlock) -> Entry? {
        guard let key = anchors[block.id] else { return nil }
        return entries.first { $0.id == key }
    }

    func withdrawn(_ block: MessageBlock) -> Bool {
        anchors[block.id] != nil && self[block] == nil
    }

    mutating func revoke(_ entry: Entry) {
        entries.removeAll { ChatCitation.matches($0.source, expected: entry.source) }
    }
}

@MainActor @Observable
final class ChatSources {
    var scope: ChatSourceScope?
    var index: ChatCitationIndex?

    func clear() {
        scope = nil
        index = nil
    }
}

extension EnvironmentValues {
    @Entry var chatSources: ChatSources?
    @Entry var chatCitationMarker: ChatCitationMarker?
}

/// Use only a complete, exact source line. A close match, a repeated passage
/// or a handwritten page number must never pick a different occurrence.
struct ChatSourceExcerpt {
    let before: String
    let line: String
    let after: String

    init?(text: String, quote: String?) {
        guard let quote, !quote.isEmpty else { return nil }
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        let matches = lines.indices.filter { i in
            lines[i].hasPrefix("> ") &&
                lines[i].dropFirst(2).trimmingCharacters(in: .whitespaces).utf8.elementsEqual(quote.utf8)
        }
        guard matches.count == 1, let index = matches.first else { return nil }
        before = lines.prefix(index).joined(separator: "\n")
        line = String(lines[index])
        after = lines.dropFirst(index + 1).joined(separator: "\n")
    }
}
