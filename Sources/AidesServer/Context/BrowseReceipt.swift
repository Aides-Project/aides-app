import AidesCore
import Foundation

/// The trace stores this host-issued locator separately from any citation
/// text the assistant may put in its answer. Offsets refer to the original
/// message, not its rendering, and are half-open UTF-8 byte positions.
enum BrowseReceipt {
    static func label(_ position: String, role: String, bounds: Range<Int>) -> String {
        "\(position) \(role) UTF-8 [\(bounds.lowerBound),\(bounds.upperBound))"
    }

    static func excerpt(_ original: String, citation: ContextCitation, position: String,
                        role: String, index: Int, offerVersion: Int) throws -> String {
        let unavailable = OperationGateway.Denied()
        guard let key = citation.id.wholeMatch(of: /W([1-9][0-9]*)-([1-9][0-9]*)/),
              let step = Int(key.1), Int(key.2) == index,
              // Historical offers could issue at most six pages. A newer
              // reader must not make a previously invalid old locator valid.
              (1...AgentToolOffer.currentVersion).contains(offerVersion), offerVersion >= 4 || step <= 6,
              let range = citation.label.firstMatch(of: /UTF-8 \[([0-9]+),([0-9]+)\)$/),
              let start = Int(range.1), let end = Int(range.2),
              start < end, end <= original.utf8.count,
              citation.label.utf8.elementsEqual(label(position, role: role, bounds: start..<end).utf8),
              let text = String(bytes: original.utf8.dropFirst(start).prefix(end - start), encoding: .utf8)
        else { throw unavailable }
        return text
    }
}

extension ServerState {
    /// Called after resolving the saved citation and re-reading the signed,
    /// still-authorized original through the page gateway. A partial read
    /// must not turn into a whole-message preview on a paired device.
    func receivedWorkspaceText(task: UUID, key: String, original: String) throws -> String {
        guard let pin = context.requests[task], let grant = pin.selection?.chatBrowse else {
            return try receivedOrdinaryPage(task: task, key: key, original: original)
        }
        let unavailable = OperationGateway.Denied()
        guard let entries = context.traces[task]?.sources.filter({ $0.id == key }),
              entries.count == 1, let citation = entries.first, citation.kind == .reference,
              let source = citation.location.workspaceSource, source.kind == .message,
              let group = grant.chats.firstIndex(where: { $0.chat == source.chat }),
              let chat = app.chats.first(where: { $0.id == source.chat }),
              let first = chat.messages.firstIndex(where: { $0.id == grant.chats[group].firstUser }),
              let item = chat.messages.firstIndex(where: { $0.id == source.id }),
              item >= first, item - first < 2 * grant.chats[group].turns,
              chat.messages[item].text.utf8.elementsEqual(original.utf8)
        else { throw unavailable }
        let n = item - first + 1
        if pin.basis?.target.provider == .chatGPT, grant.chats.map(\.chat) == [pin.scope.chatID] {
            // CurrentChatLoop publishes only whole messages, numbered within the selection.
            guard key == "R\(n)" else { throw unavailable }
            return original
        }
        return try BrowseReceipt.excerpt(original, citation: citation, position: "C\(group+1).\(n)",
                                         role: source.position, index: n, offerVersion: grant.offer.version)
    }
}
