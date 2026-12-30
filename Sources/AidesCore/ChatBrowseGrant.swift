import CryptoKit
import Foundation

/// A snapshot of what the sender reviewed. This digest is never a capability.
/// The host validates the slice and independently checks every original.
package struct ChatBrowseSelection: Codable, Equatable, Sendable {
    package let chat: UUID
    package let firstUser: UUID
    package let lastReply: UUID
    package let turns: Int
    package let digest: String

    package init?(chat: Chat, firstUser: UUID, lastReply: UUID, in state: AppState) {
        guard chat.archivedAt == nil, chat.role == .task,
              let first = chat.messages.firstIndex(where: { $0.id == firstUser }),
              let last = chat.messages.firstIndex(where: { $0.id == lastReply }),
              first < last, last - first < ChatBrowseGrant.maxTurns * 2 else { return nil }
        let slice = chat.messages[first...last]
        guard slice.count.isMultiple(of: 2), Set(slice.map(\.id)).count == slice.count else { return nil }
        let project = state.projects.first { $0.id == chat.projectID }
        let areaID = project?.areaID ?? chat.areaID
        let area = state.areas.first { $0.id == areaID }
        guard project?.id == chat.projectID, area?.id == areaID else { return nil }
        var hash = SHA256()
        func include(_ value: String) {
            hash.update(data: Data(SHA256.hash(data: Data(value.utf8))))
        }
        for label in [chat.id.uuidString, chat.title, chat.areaID?.uuidString ?? "",
                      areaID?.uuidString ?? "", area?.name ?? "",
                      project?.id.uuidString ?? "", project?.name ?? ""] { include(label) }
        for (n, item) in slice.enumerated() {
            guard item.role == (n.isMultiple(of: 2) ? .user : .assistant),
                  item.attachments?.isEmpty != false, item.notificationKind == nil,
                  item.privateReplyExpiry == nil, item.handoff == nil, item.presentation == nil,
                  !item.text.isEmpty else { return nil }
            include(item.id.uuidString)
            include(item.text)
        }
        self.chat = chat.id
        self.firstUser = firstUser
        self.lastReply = lastReply
        turns = slice.count / 2
        digest = Data(hash.finalize()).base64EncodedString()
    }
}

package struct ChatBrowseGrant: Codable, Equatable, Sendable {
    package static let maxChats = 32
    package static let maxTurns = 1024
    package let version: Int
    package let id: UUID
    package let offer: AgentToolOffer
    package let chats: [ChatBrowseSelection]
    package let reviewer: UUID?

    package init(offer: AgentToolOffer, chats: [ChatBrowseSelection], reviewer: UUID? = nil) {
        version = 1
        id = UUID()
        self.offer = offer
        self.chats = chats
        self.reviewer = reviewer
    }

    package var valid: Bool {
        // Admit both persisted formats for reading old receipts. Dispatch
        // separately checks equality to a new offer from this host.
        version == 1 && (offer.version == 1 || offer.version == AgentToolOffer.currentVersion) && (1...Self.maxChats).contains(chats.count) &&
            Set(chats.map(\.chat)).count == chats.count &&
            chats.allSatisfy { (1...Self.maxTurns).contains($0.turns) && $0.firstUser != $0.lastReply } &&
            chats.reduce(0) { $0 + $1.turns } <= Self.maxTurns
    }
}

extension TurnSelection {
    package var permitsChatBrowse: Bool {
        guard chatBrowse?.valid == true, lookup, messageOnly != true else { return false }
        var copy = self
        copy.chatBrowse = nil
        copy.lookup = false
        return copy.compatibleWithMessageOnly
    }
}
