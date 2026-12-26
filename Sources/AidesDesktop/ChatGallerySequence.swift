import AidesCore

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
