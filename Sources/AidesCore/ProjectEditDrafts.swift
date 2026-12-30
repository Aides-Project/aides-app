import Foundation

/// Optional, ordered drafts for the project review sheet. This projection
/// never inspects Markdown, determines a filename or grants permission.
public enum ProjectEditDrafts {
    /// A rejected or missing block invalidates the whole ordered list.
    /// Never shift subsequent file contents onto an earlier target.
    public static func texts(reply: Message) -> [String] {
        guard reply.role == .assistant, reply.handoff == nil, reply.privateReplyExpiry == nil,
              reply.notificationKind == nil, reply.attachments == nil,
              let presentation = reply.presentation, presentation.version == 1, presentation.revision == 1,
              (1...16).contains(presentation.blocks.count) else { return [] }
        var drafts = [String]()
        for block in presentation.blocks {
            guard block.id == "draft.\(drafts.count + 1)", block.kind == "code", block.artifact == nil,
                  let text = block.text, text.utf8.count <= ProjectEditChoice.fileLimit,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !text.unicodeScalars.contains(where: {
                      ($0.value < 32 && $0 != "\n" && $0 != "\r" && $0 != "\t") ||
                          (127...159).contains($0.value) || $0.properties.isBidiControl
                  }) else { return [] }
            drafts.append(text)
        }
        return drafts
    }
}
