import AidesCore
import Foundation

/// Keep the wire format one reference per block. A gallery is a contiguous
/// run in the current message, never an array of IDs supplied by a payload.
enum ChatGallerySequence {
    static func isImage(_ block: MessageBlock) -> Bool {
        block.kind == "gallery" && block.artifact != nil && block.payload == nil && block.text == nil
    }

    static func rows(_ blocks: [MessageBlock]) -> [MessageBlock] {
        var previousWasImage = false
        return blocks.filter { block in
            let image = isImage(block)
            defer { previousWasImage = image }
            return !image || !previousWasImage
        }
    }

    static func items(from first: MessageBlock, in message: Message) -> [MessageBlock] {
        guard isImage(first), let blocks = message.presentation?.blocks,
              let index = blocks.firstIndex(of: first) else { return [] }
        return Array(blocks[index...].prefix(while: isImage))
    }
}

extension ChatBlockContext {
    /// Bound the selection to the owner's live presentation. Each page still
    /// goes through artifact(for:) and its own server-side source checks.
    func galleryPage(_ index: Int) -> ChatBlockContext? {
        guard isCurrent else { return nil }
        let items = ChatGallerySequence.items(from: block, in: message)
        guard items.indices.contains(index) else { return nil }
        let selected = items[index]
        let page = ChatBlockContext(workspace: workspace, chat: chat, message: message, block: selected,
                                    scope: ChatBlockScope(workspace, chat, message, selected), lifetime: lifetime)
        guard page.isCurrent else { return nil }
        return isExpanded ? page.expanded : page
    }
}

/// Optional, user-initiated browsing of other kept snapshots. Remember no
/// pixels or URLs and resolve the exact original message again on each page.
struct ChatGalleryLocator: Equatable {
    let messageID: UUID
    let blockID: String
    let reference: ArtifactRef
}

extension ChatBlockContext {
    func recentImages() -> [ChatGalleryLocator] {
        guard isCurrent, message.role == .user, ChatGallerySequence.isImage(block),
              let owner = workspace.state.chats.first(where: { $0.id == chat.id }) else { return [] }
        var pages: [ChatGalleryLocator] = []
        for item in owner.messages.reversed() where item.role == .user && item.privateReplyExpiry == nil {
            guard let blocks = item.presentation?.blocks else { continue }
            for candidate in blocks.reversed() where ChatGallerySequence.isImage(candidate) {
                guard let ref = candidate.artifact, ref != block.artifact else { continue }
                pages.append(ChatGalleryLocator(messageID: item.id, blockID: candidate.id, reference: ref))
                if pages.count == 7 { return pages }
            }
        }
        return pages
    }

    func retainedPage(_ locator: ChatGalleryLocator) -> ChatBlockContext? {
        guard isCurrent, message.role == .user, ChatGallerySequence.isImage(block),
              let owner = workspace.state.chats.first(where: { $0.id == chat.id }),
              let item = owner.messages.first(where: { $0.id == locator.messageID }),
              item.role == .user, item.privateReplyExpiry == nil,
              let selected = item.presentation?.blocks.first(where: { $0.id == locator.blockID }),
              selected.artifact == locator.reference, ChatGallerySequence.isImage(selected) else { return nil }
        let page = ChatBlockContext(workspace: workspace, chat: owner, message: item, block: selected,
                                    scope: ChatBlockScope(workspace, owner, item, selected), lifetime: lifetime)
        guard page.isCurrent else { return nil }
        return isExpanded ? page.expanded : page
    }
}

extension ChatBlockContext {
    /// One page must not shorten another page's lease or the row's lifetime.
    /// The owner still gates rendering and invalidates its child on teardown.
    func galleryContent(lifetime page: ChatBlockLifetime) -> ChatBlockContext? {
        guard isCurrent, page.visible, ChatGallerySequence.isImage(block) else { return nil }
        page.limit(to: lifetime.expiresAt)
        guard page.visible else { return nil }
        let content = ChatBlockContext(workspace: workspace, chat: chat, message: message, block: block,
                                       scope: scope, lifetime: page)
        return isExpanded ? content.expanded : content
    }

    var canChooseReportCover: Bool {
        isCurrent && message.role == .assistant && ChatGallerySequence.isImage(block) &&
            message.presentation?.blocks.contains {
                $0.id == "weekly-report" && $0.kind == "file" && $0.artifact != nil &&
                    $0.payload == nil && $0.text == nil
            } == true
    }
}
