import AidesCore
import Foundation
import Vapor

/// Retention is independent from transient MLX input. These are exactly the
/// snapshots selected for this turn, never reopened originals or folder lists.
struct ChatSnapshots: Sendable {
    let items: [PreparedArtifact]

    func attach(to message: Message, scope: ResolvedScope, state: inout ServerState) throws -> Message {
        guard !items.isEmpty else { return message }
        var blocks: [MessageBlock] = []
        for item in items {
            let record = item.record
            guard record.workspaceID == scope.workspaceID, record.areaID == scope.areaID,
                  record.projectID == scope.projectID, record.chatID == scope.chatID,
                  record.messageID == message.id, case .snapshot(let id, _) = record.source,
                  let label = message.attachments?.first(where: { $0.id == id }) else {
                throw ArtifactFileError.conflict
            }
            try item.insert(into: &state.artifacts)
            blocks.append(.init(id: id.uuidString, kind: label.isImage == true ? "gallery" : "file",
                                fallback: label.name, artifact: record.ref))
        }
        var result = message
        result.presentation = MessagePresentation(blocks: blocks)
        guard result.presentation != nil else { throw ArtifactFileError.invalid }
        return result
    }
}

extension AidesService {
    /// File I/O happens before the mutation. Acceptance revalidates model,
    /// authorization, device, scope and duplicates inside the transaction.
    func stageSnapshots(_ input: NewMessage, for chatID: UUID, message: UUID, reply: UUID,
                        device: UUID, composerRoute: Bool) async throws -> ChatSnapshots {
        let selected = input.attachments?.filter { $0.keepSnapshot == true } ?? []
        guard !selected.isEmpty else { return .init(items: []) }
        let state = await store.snapshot()
        try state.requirePairedDevice(device)
        guard let chat = state.app.chats.first(where: { $0.id == chatID && $0.archivedAt == nil }) else {
            throw Abort(.notFound)
        }
        let model = try input.selectedModel(for: chat, in: state.app, composerRoute: composerRoute)
        if let selection = input.selection {
            try state.validateSelection(selection, chat: chat, model: model, device: device)
        }
        guard ChatProjection.available, ChatProjection.enabled, model.supportsLocalFiles,
              model.acceptsLocalImages || !selected.contains(where: { $0.image != nil }) else {
            throw Abort(.badRequest, reason: "Choose a local model and a compatible host to keep snapshots.")
        }
        // A transport retry must never resurrect a label-only attachment.
        let ids = Set(selected.map(\.id))
        if chat.messages.contains(where: { $0.attachments?.contains(where: { ids.contains($0.id) }) == true }) {
            return ChatSnapshots(items: [])
        }
        let scope = try state.resolve(chat)
        let files = ArtifactFiles(directory: host.directory)
        return try ChatSnapshots(items: selected.map { attachment in
            let (data, format) = try attachment.snapshotBytes()
            return try files.prepare(data: data, format: format, workspaceID: scope.workspaceID,
                                     chatID: chatID, messageID: message, areaID: scope.areaID, projectID: scope.projectID,
                                     source: .snapshot(attachmentID: attachment.id,
                                                       replyID: attachment.showImageInReply == true ? reply : nil))
        })
    }
}

private extension ChatFileAttachment {
    func snapshotBytes() throws -> (Data, ArtifactFormat) {
        if let image { return (image, .jpeg) }
        guard let text else { throw ArtifactFileError.invalid }
        let data = Data(text.utf8)
        switch (name as NSString).pathExtension.lowercased() {
        case "csv": return (data, .csv)
        case "md", "markdown": return (data, .markdown)
        case "json" where ArtifactFormat.json.accepts(data): return (data, .json)
        default: return (data, .text) // Including the extracted PDF text layer.
        }
    }
}

extension ServerState {
    /// Only this user's matching label owns a snapshot. The optional second
    /// viewer is the explicitly selected reply in this very turn, with no
    /// second file or lease. A shared reference never grants a different use.
    func ownsSnapshot(_ record: ArtifactRecord, in chat: Chat, viewer: Message) -> Bool {
        guard case .snapshot(let attachment, let reply) = record.source,
              let original = chat.messages.first(where: { $0.id == record.messageID }),
              original.role == .user, original.privateReplyExpiry == nil,
              let block = original.presentation?.blocks.first(where: { $0.id == attachment.uuidString }),
              block.artifact == record.ref else { return false }
        switch record.format {
        case .jpeg: guard block.kind == "gallery" else { return false }
        case .text, .markdown, .csv, .json: guard block.kind == "file", reply == nil else { return false }
        default: return false
        }
        if viewer.id == original.id { return viewer.role == .user }
        return viewer.role == .assistant && reply == viewer.id && record.format == .jpeg &&
            viewer.presentation?.blocks.contains(where: { $0.kind == "gallery" && $0.artifact == record.ref }) == true &&
            runs.contains(where: { $0.id == viewer.id && $0.chatID == chat.id && $0.inputMessageID == original.id && $0.status == .completed })
    }
}

extension ServerState {
    func matchesSnapshotRetry(_ attachments: [ChatFileAttachment], message: Message, in chat: Chat) -> Bool {
        let selected = attachments.filter { $0.keepSnapshot == true }
        let blocks = message.presentation?.blocks ?? []
        guard blocks.count == selected.count else { return false }
        if selected.isEmpty { return true }
        guard let task = runs.first(where: { $0.chatID == chat.id && $0.inputMessageID == message.id }) else { return false }
        for (item, block) in zip(selected, blocks) {
            guard block.id == item.id.uuidString,
                  let record = artifacts.values.first(where: { $0.ref == block.artifact }),
                  record.messageID == message.id, record.chatID == chat.id,
                  record.source == .snapshot(attachmentID: item.id, replyID: item.showImageInReply == true ? task.id : nil),
                  let bytes = try? item.snapshotBytes(), bytes.1 == record.format,
                  ArtifactFormat.digest(bytes.0) == record.sha256 else { return false }
        }
        return true
    }
}
