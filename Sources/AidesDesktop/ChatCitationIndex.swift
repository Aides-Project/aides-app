import AidesCore
import SwiftUI

/// A display number belongs to a message, not to a trace handle. The same
/// label may refer to two different documents or two immutable revisions.
struct ChatCitationIndex {
    struct Entry: Identifiable {
        let source: ContextCitation
        let number: Int?
        var displayScope: ContextScope?
        var excerpt: String?
        var id: String { source.id }

        @MainActor var title: String {
            let caption = ChatCitation.caption(source)
            guard let number else { return caption }
            let display = ChatCitation.displayNumber(number)
            return L10n.text("\(display)   \(caption)", id: "citation.numbered")
        }
    }

    private struct Identity: Hashable {
        let kind: ContextKind
        let location: SourceLocation
    }

    private(set) var entries = [Entry]()
    private var anchors = [String: String]()
    private var authorized = [String: String]()
    private var aliases = [String: Set<String>]()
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
        var allowed = [String: ContextCitation]()
        for block in blocks {
            guard let key = block.sourcePinKey,
                  let source = unique.first(where: { $0.kind == .reference && $0.id == key }) else { continue }
            let sentence = block.kind == "markdown" &&
                (block.id.hasSuffix(":excerpt") || block.id.hasSuffix(":summary"))
            // Pre-displayPins hosts verified exact anchors only. A live
            // reference alone does not authorize any of its cached blocks.
            if let pins = response.displayPins {
                guard pins[block.id] == key else { continue }
            } else if !sentence { continue }
            if sentence {
                guard block.artifact == nil, block.payload == nil, response.anchors[block.id] == key else { continue }
                ordered.append(source)
                paragraph[block.id] = source
            }
            allowed[block.id] = source
        }
        ordered += unique.filter { $0.kind == .reference }
        ordered += unique.filter { $0.kind != .reference }
        var indices = [Identity: Int]()
        for source in ordered {
            let identity = Identity(kind: source.kind, location: source.location)
            guard indices[identity] == nil else { continue }
            indices[identity] = entries.count
            entries.append(Entry(source: source, number: source.kind == .reference ? entries.count + 1 : nil,
                                 displayScope: response.displayScopes?[source.id]))
        }
        for source in unique {
            guard let index = indices[Identity(kind: source.kind, location: source.location)] else { continue }
            aliases[entries[index].id, default: []].insert(source.id)
        }
        for block in blocks {
            guard let source = allowed[block.id],
                  let index = indices[Identity(kind: source.kind, location: source.location)] else { continue }
            authorized[block.id] = entries[index].id
            guard paragraph[block.id] != nil else { continue }
            anchors[block.id] = entries[index].id
            if block.id.hasSuffix(":excerpt") { entries[index].excerpt = block.fallback }
        }
    }

    subscript(block: MessageBlock) -> Entry? {
        guard let key = anchors[block.id] else { return nil }
        return entries.first { $0.id == key }
    }

    func withdrawn(_ block: MessageBlock) -> Bool {
        guard block.hasSourcePin else { return false }
        guard let key = authorized[block.id] else { return true }
        return !entries.contains { $0.id == key }
    }

    func keys(for entry: Entry) -> Set<String> { aliases[entry.id] ?? [entry.id] }

    mutating func suppress(keys: Set<String>, pins: Set<String>) {
        let hidden = Set(entries.filter { !self.keys(for: $0).isDisjoint(with: keys) }.map(\.id))
        entries.removeAll { hidden.contains($0.id) }
        for pin in pins {
            if let key = anchors.removeValue(forKey: pin), pin.hasSuffix(":excerpt"),
               let index = entries.firstIndex(where: { $0.id == key }) { entries[index].excerpt = nil }
            authorized[pin] = nil
        }
    }

    mutating func revoke(_ entry: Entry) {
        entries.removeAll { ChatCitation.matches($0.source, expected: entry.source) }
    }
}

extension MessageBlock {
    var hasSourcePin: Bool { id.hasPrefix("src1:") }

    var sourcePinKey: String? {
        guard hasSourcePin else { return nil }
        let fields = id.split(separator: ":", omittingEmptySubsequences: false)
        guard fields.count == 4, !fields[2].isEmpty, !fields[3].isEmpty else { return nil }
        return String(fields[1])
    }
}

/// Negative decisions survive lazy row recycling and apply to all open
/// windows sharing this workspace. Do not cache text or positive grants.
@MainActor @Observable
final class ChatSourceRevocations {
    private struct Denied {
        var keys = Set<String>()
        var pins = Set<String>()
    }
    private var denied = [ChatSourceScope: Denied]()

    func record(_ scope: ChatSourceScope, keys: Set<String> = [], pins: Set<String> = []) {
        guard !keys.isEmpty || !pins.isEmpty else { return }
        denied = denied.filter { $0.key.session == scope.session && $0.key.revision == scope.revision &&
            $0.key.workspaceID == scope.workspaceID }
        denied[scope, default: Denied()].keys.formUnion(keys)
        denied[scope, default: Denied()].pins.formUnion(pins)
    }

    func applying(to value: ChatCitationIndex, in scope: ChatSourceScope) -> ChatCitationIndex {
        guard let denial = denied[scope] else { return value }
        var result = value
        result.suppress(keys: denial.keys, pins: denial.pins)
        return result
    }
}

@MainActor @Observable
final class ChatSources {
    private(set) var scope: ChatSourceScope?
    private var resolved: ChatCitationIndex?
    private var revocations: ChatSourceRevocations?
    private(set) var generation = UUID()

    var index: ChatCitationIndex? {
        guard let scope, let resolved, let revocations else { return nil }
        return revocations.applying(to: resolved, in: scope)
    }

    func install(_ response: ChatCitationTrace, blocks: [MessageBlock], in workspace: Workspace,
                 scope: ChatSourceScope, generation: UUID) {
        guard self.generation == generation, scope.session != nil,
              scope == ChatSourceScope(workspace, scope.message) else { return }
        let index = ChatCitationIndex(response, blocks: blocks)
        let missing = blocks.filter(index.withdrawn)
        let live = Set(response.trace.sources.filter { $0.kind == .reference }.map(\.id))
        workspace.sourceRevocations.record(scope, keys: Set(missing.compactMap(\.sourcePinKey)).subtracting(live),
                                            pins: Set(missing.map(\.id)))
        self.scope = scope
        revocations = workspace.sourceRevocations
        resolved = index
    }

    func contains(_ entry: ChatCitationIndex.Entry, in scope: ChatSourceScope) -> Bool {
        self.scope == scope && index?.entries.contains { ChatCitation.matches($0.source, expected: entry.source) } == true
    }

    /// Opening one panel fetches the whole current trace. A vanished or
    /// replaced neighbour is already known to be stale, even before the next
    /// workspace refresh. A plain trace can only remove existing grants.
    func check(_ trace: ContextTrace, in scope: ChatSourceScope) {
        guard self.scope == scope, let index else { return }
        let groups = Dictionary(grouping: trace.sources, by: \.id)
        var denied = Set<String>()
        for entry in index.entries {
            let keys = index.keys(for: entry)
            for key in keys {
                guard let matches = groups[key], matches.count == 1, let current = matches.first,
                      current.kind == entry.source.kind, current.location == entry.source.location else {
                    denied.formUnion(keys)
                    break
                }
            }
        }
        revocations?.record(scope, keys: denied)
    }

    func allowsCopy(_ message: Message, in workspace: Workspace) -> Bool {
        guard let blocks = message.presentation?.blocks, blocks.contains(where: \.hasSourcePin) else { return true }
        guard scope == ChatSourceScope(workspace, message.id), let index else { return false }
        return !blocks.contains(where: index.withdrawn)
    }

    func clear() {
        generation = UUID()
        scope = nil
        resolved = nil
        revocations = nil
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
