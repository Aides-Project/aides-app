import Foundation

/// The relative order of the picked messages, never their offsets in the chat.
/// This projection grants no access. The host still authenticates and opens each source.
package enum WorkspaceMessageOrder {
    package static func resolve(_ sources: [WorkspaceSource], in state: AppState) -> [WorkspaceSource]? {
        guard (2...8).contains(sources.count), let first = sources.first, let id = first.chat,
              sources.allSatisfy({ $0.kind == .message && $0.workspace == first.workspace &&
                  $0.chat == id && $0.area == first.area && $0.project == first.project &&
                  $0.messageAuthor != nil }),
              let chat = state.chats.first(where: { $0.id == id && $0.archivedAt == nil }) else { return nil }
        var pending = [UUID: WorkspaceSource]()
        for source in sources {
            guard pending.updateValue(source, forKey: source.id) == nil else { return nil }
        }
        var ordered = [WorkspaceSource]()
        for message in chat.messages {
            guard let source = pending[message.id] else { continue }
            guard message.role.rawValue == source.position else { return nil }
            ordered.append(source)
        }
        guard ordered.count == sources.count, Set(ordered).count == sources.count else { return nil }
        return ordered
    }
}

extension WorkspaceSource {
    package var messageAuthor: MessageRole? {
        guard kind == .message, let role = MessageRole(rawValue: position), role != .system else { return nil }
        return role
    }
}
