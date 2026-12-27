import Foundation
import SwiftUI

/// A jump is scoped to one rendering of one Markdown block, never another
/// answer, host-issued citation, or an address supplied by a model.
struct ChatMarkdownLocation: Hashable {
    let document: Namespace.ID
    let section: Int
}

private struct ChatMarkdownJumpKey: EnvironmentKey {
    static let defaultValue: (@MainActor (ChatMarkdownLocation) -> Void)? = nil
}

extension EnvironmentValues {
    var chatMarkdownJump: (@MainActor (ChatMarkdownLocation) -> Void)? {
        get { self[ChatMarkdownJumpKey.self] }
        set { self[ChatMarkdownJumpKey.self] = newValue }
    }
}

struct ChatMarkdownNote: AttributedStringKey {
    static let name = "aides.chat.footnote"
    struct Value: Hashable {
        let key: String
        let definition: Bool
    }
}

/// Foundation treats a single-word footnote definition as a link destination
/// and silently consumes it. Protect matching markers before parsing. Restore
/// the exact marker for selection, including in code where it is inert.
struct ChatMarkdownNotes {
    let markdown: String
    private var prefix = ""
    private var markers: [String: ChatMarkdownNote.Value] = [:]

    init(_ source: String) {
        guard source.contains("[^"), source.contains("]:") else { markdown = source; return }
        let label = #"[\p{L}\p{N}_.-]{1,64}"#
        let definitions = try? NSRegularExpression(pattern: #"(?m)^ {0,3}\[\^("# + label + #")\]:[ \t]*\S"#)
        let full = NSRange(source.startIndex..., in: source)
        var keys = Set<String>()
        var starts = Set<Int>()
        for match in definitions?.matches(in: source, range: full) ?? [] {
            guard let range = Range(match.range(at: 1), in: source) else { continue }
            keys.insert(String(source[range]))
            starts.insert(match.range(at: 1).location)
        }
        guard !keys.isEmpty, let matcher = try? NSRegularExpression(
            pattern: #"(?<![\\!])\[\^("# + label + #")\](?![\[(])"#
        ) else { markdown = source; return }
        prefix = "AIDESNOTE" + UUID().uuidString.replacing("-", with: "") + "X"
        var start = source.startIndex
        var result = ""
        for match in matcher.matches(in: source, range: full) {
            guard let range = Range(match.range, in: source),
                  let keyRange = Range(match.range(at: 1), in: source) else { continue }
            let key = String(source[keyRange])
            guard keys.contains(key) else { continue }
            let token = prefix + String(markers.count) + "Z"
            markers[token] = .init(key: key, definition: starts.contains(match.range(at: 1).location))
            result += source[start..<range.lowerBound] + token
            start = range.upperBound
        }
        markdown = result + source[start...]
    }

    var isEmpty: Bool { markers.isEmpty }

    func restore(_ input: AttributedString, active: Bool) -> AttributedString {
        guard !markers.isEmpty else { return input }
        var output = AttributedString()
        for run in input.runs {
            var text = String(input[run.range].characters)[...]
            while let range = text.range(of: prefix),
                  let end = text[range.upperBound...].firstIndex(of: "Z"),
                  let note = markers[String(text[range.lowerBound...end])] {
                output.append(AttributedString(String(text[..<range.lowerBound]), attributes: run.attributes))
                var marker = AttributedString("[^\(note.key)]", attributes: run.attributes)
                if active { marker[ChatMarkdownNote.self] = note }
                output.append(marker)
                text = text[text.index(after: end)...]
            }
            output.append(AttributedString(String(text), attributes: run.attributes))
        }
        return output
    }

    /// Never open an external URL that was changed by placeholder substitution.
    func isUnchanged(_ url: URL) -> Bool { markers.isEmpty || !url.absoluteString.contains(prefix) }
}

struct ChatMarkdownNoteIndex {
    var definitions: [String: Int] = [:]
    var references: [String: Int] = [:]

    init(_ sections: [ChatMarkdownDocument.Section]) {
        for (index, section) in sections.enumerated() {
            guard case .block(let block) = section else { continue }
            for run in block.text.runs {
                guard let note = run[ChatMarkdownNote.self] else { continue }
                if note.definition { definitions[note.key] = definitions[note.key] ?? index }
                else { references[note.key] = references[note.key] ?? index }
            }
        }
    }

    func linked(_ value: AttributedString) -> AttributedString {
        var result = value
        for run in value.runs {
            guard let note = run[ChatMarkdownNote.self],
                  definitions[note.key] != nil, references[note.key] != nil else { continue }
            let action = note.definition ? "back" : "read"
            result[run.range].link = URL(string: "aides-footnote://\(action)/\(note.key)")
        }
        return result
    }

    func target(for url: URL, returningTo: [String: Int]) -> Int? {
        guard url.scheme == "aides-footnote" else { return nil }
        let key = url.lastPathComponent
        switch url.host {
        case "read": return definitions[key]
        case "back": return returningTo[key] ?? references[key]
        default: return nil
        }
    }
}
