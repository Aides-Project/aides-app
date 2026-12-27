import AidesCore
import Foundation

/// This projection only reads durable, inline content. Copying cannot open
/// a source, materialize an attachment, or retrieve a live component result.
enum ChatReplyCopy {
    static func text(for message: Message) -> String {
        guard ChatPresentationMode.enabled else { return ChatPresentationMode.durableText(message) }
        guard message.privateReplyExpiry == nil, let presentation = message.presentation else { return message.text }
        let parts = presentation.blocks.compactMap { block -> String? in
            if block.kind == "citation" { return nil }
            guard block.artifact == nil else { return block.fallback }
            switch block.kind {
            case "code":
                // Match the actual renderer, including its passive metadata
                // check. Never copy hidden text from a rejected proposal.
                return ChatCodeSnippet(block)?.source ?? block.fallback
            case "math", "mermaid":
                guard block.payload == nil, let value = block.text, !value.isEmpty else { return block.fallback }
                return value
            case "markdown":
                guard let value = block.text, !value.isEmpty else { return block.fallback }
                return value
            case "table":
                guard block.text == nil, let value = block.payload, let table = ChatTable(value) else {
                    return block.fallback
                }
                let rows = table.clipboard(indices: Array(table.rows.indices))
                guard table.totalRows > table.rows.count else { return rows }
                return rows + "\n… (\(table.rows.count)/\(table.totalRows))"
            default:
                return block.fallback
            }
        }
        return parts.isEmpty ? message.text : parts.joined(separator: "\n\n")
    }
}
