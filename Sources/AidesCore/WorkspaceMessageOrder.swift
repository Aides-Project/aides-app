import Foundation
import CryptoKit

/// Client and host must see precisely the same uninterrupted slice.
/// The digest checks the local preview. Authority comes from the existing
/// signed per-message sources, route and device checks.
package struct ReviewedInterval: Codable, Equatable, Sendable {
    package static let turns = 1...18
    // Older hosts supported at least five pairs. Below that threshold
    // the count no longer distinguishes a range from ordinary citations.
    package static let legacyMinimum = 5
    package var shortSelection: Bool { ids.count < Self.legacyMinimum * 2 }
    package static let messageBytes = 4096
    package let chat: UUID
    package let route: ChatModelRoute
    package let ids: [UUID]
    // Explicit, one-request permission to state that the reviewed text
    // starts the chat. Never infer consent from the first selected ID.
    package let confirmedStart: Bool?
    private let digest: Data

    package init?(chat: Chat, messages: ArraySlice<Message>, route: ChatModelRoute, confirmStart: Bool = false) {
        guard !confirmStart || messages.first?.id == chat.messages.first?.id,
              chat.archivedAt == nil, route.kind == .chatGPT, route.connectionID != nil,
              route.method == .chatGPTSubscription, route.credentialRevision != nil,
              messages.count.isMultiple(of: 2), Self.turns.contains(messages.count / 2),
              Set(messages.map(\.id)).count == messages.count else { return nil }
        var hash = SHA256()
        for (n, message) in messages.enumerated() {
            guard Self.supports(message, as: n.isMultiple(of: 2) ? .user : .assistant) else { return nil }
            hash.update(data: Data(SHA256.hash(data: Data(message.text.utf8))))
        }
        confirmedStart = confirmStart ? true : nil
        self.chat = chat.id
        self.route = route
        self.ids = messages.map(\.id)
        digest = Data(hash.finalize())
    }

    // The local picker can filter out incomplete pairs without hashing
    // every message on every keystroke. The host still checks the interval.
    package static func supports(_ message: Message, as role: MessageRole) -> Bool {
        message.role == role && message.attachments?.isEmpty != false && message.notificationKind == nil &&
            message.privateReplyExpiry == nil && message.presentation == nil && message.handoff == nil &&
            !message.text.isEmpty && message.text.utf8.count <= messageBytes
    }

    package func start(in current: Chat) -> Int? {
        guard current.id == chat, let first = ids.first, ids.count <= 2 * Self.turns.upperBound,
              let index = current.messages.firstIndex(where: { $0.id == first }),
              index + ids.count <= current.messages.count,
              Self(chat: current, messages: current.messages[index..<(index + ids.count)], route: route,
                   confirmStart: confirmedStart == true) == self
        else { return nil }
        return index
    }
}

extension TurnSelection {
    package var validIntervalPicks: Bool {
        guard let range = reviewedInterval, let sources = workspaceSources,
              !limitedToMessage, range.route.kind == .chatGPT,
              range.route.modelID == modelID, range.route.connectionID == connectionID,
              range.route.credentialRevision == credentialRevision,
              sources.count.isMultiple(of: 2), ReviewedInterval.turns.contains(sources.count / 2),
              sources.map(\.id) == range.ids, Set(range.ids).count == sources.count else { return false }
        var rest = self
        rest.workspaceSources = nil
        rest.reviewedInterval = nil
        return rest.compatibleWithMessageOnly && sources.enumerated().allSatisfy { n, source in
            (source.intervalOnly == true) == (range.shortSelection || range.confirmedStart == true) &&
                source.confirmedChatStart == (n == 0 ? range.confirmedStart : nil) &&
                source.chat == range.chat && !source.localOnly &&
                source.messageAuthor == (n.isMultiple(of: 2) ? .user : .assistant)
        }
    }
}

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
