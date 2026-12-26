import AidesCore

extension MessageBlock {
    /// Only generated scalars can be inline. Source-backed datasets use
    /// the separate, purpose-checked chart/file artifact path.
    static func proposedTable(_ block: PresentationProposal.Block) -> MessageBlock? {
        guard block.kind == "table", block.source == nil, block.text == nil,
              let payload = block.payload, ChatTable(payload) != nil else { return nil }
        return MessageBlock(id: block.id, kind: block.kind, fallback: block.fallback, payload: payload)
    }
}
