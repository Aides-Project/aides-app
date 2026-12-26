import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

private let mixed = MessagePresentation(revision: 7, blocks: [
    MessageBlock(id: "intro", kind: "markdown", fallback: "Trend", text: "**Trend**"),
    MessageBlock(id: "plot", kind: "chart", fallback: "20, 30"),
    MessageBlock(id: "future", kind: "future", fallback: "Plain", text: "not a command"),
    MessageBlock(id: "source", kind: "file", fallback: "Source",
                 artifact: ArtifactRef(id: UUID(), revision: 2))
])

@Test func chatBlocksUseOrderedProjectionInsteadOfDuplicatingTheSummary() throws {
    let message = Message("Summary only", role: .assistant, presentation: mixed)
    let decoded = try JSONDecoder().decode(Message.self, from: JSONEncoder().encode(message))
    guard case .blocks(let body) = ChatReplyBody(decoded, streaming: false) else {
        Issue.record("Lost rich presentation")
        return
    }
    #expect(body.revision == 7)
    #expect(body.blocks.map(\.kind) == ["markdown", "chart", "fallback", "file"])
    #expect(body.blocks.map(\.fallback) == ["Trend", "20, 30", "Plain", "Source"])
    #expect(body.blocks[2].text == nil)
    #expect(body.blocks[3].artifact == mixed.blocks[3].artifact)
    #expect(Set(ChatBlockKind.allCases.map(\.rawValue)) == MessageBlock.supportedKinds)
}

@Test func chatBlocksPreservePlainStreamingAndPrivatePaths() {
    let legacy = Message("Plain", role: .assistant)
    #expect(ChatReplyBody(legacy, streaming: false) == .markdown("Plain", transient: false))
    let reply = Message("Durable", role: .assistant, presentation: mixed)
    #expect(ChatReplyBody(reply, streaming: true) == .markdown("Durable", transient: true))
    let temporary = reply.displaying("Short lived", until: .distantFuture)
    #expect(ChatReplyBody(temporary, streaming: false) == .markdown("Short lived", transient: true))
    let expired = reply.displaying("Short lived", until: .distantPast)
    #expect(ChatReplyBody(expired, streaming: false) == .markdown("Durable", transient: true))
    let invalid = Message("Summary", role: .assistant, presentation: .init(version: 0, blocks: mixed.blocks))
    #expect(ChatReplyBody(invalid, streaming: false) == .markdown("Summary", transient: false))
}

@MainActor
@Test func chatBlocksTieVisibleContentToTheExactMessageAndSession() throws {
    let workspace = Workspace(preview: true)
    let reply = Message("Summary", role: .assistant, presentation: mixed)
    var chat = Chat(title: "Fixture", role: .task)
    chat.messages = [reply]
    workspace.state.chats = [chat]
    let block = try #require(reply.presentation?.blocks.last)
    let scope = ChatBlockScope(workspace, chat, reply, block)
    let lifetime = ChatBlockLifetime()
    let context = ChatBlockContext(workspace: workspace, chat: chat, message: reply, block: block,
                                   scope: scope, lifetime: lifetime)
    #expect(context.isCurrent)
    #expect(!context.isExpanded)
    #expect(context.expanded.isExpanded)
    workspace.state.chats[0].archivedAt = Date()
    #expect(!context.isCurrent)
    workspace.state.chats = [chat]
    workspace.state.chats[0].messages[0].presentation = .init(revision: 8, blocks: mixed.blocks)
    #expect(!context.isCurrent)
    workspace.state.chats = [chat]
    workspace.state.chats[0].messages[0].presentation = nil
    #expect(!context.isCurrent)
    workspace.state.chats = [chat]
    workspace.state.chats[0].areaID = UUID()
    #expect(!context.isCurrent)
    workspace.state.chats = [chat]
    workspace.isConnected = false
    #expect(!context.isCurrent)
    workspace.isConnected = true
    #expect(context.isCurrent)
    workspace.state.revision += 1
    #expect(!context.isCurrent)
    workspace.state.revision -= 1
    #expect(context.isCurrent)
    lifetime.invalidate()
    #expect(!context.isVisible)
    #expect(!context.expanded.isCurrent)
}

@MainActor
@Test func chatBlocksCannotExtendOrReviveAnExpiredPreview() async {
    let lifetime = ChatBlockLifetime()
    let expiry = Date.now.addingTimeInterval(0.01)
    lifetime.limit(to: expiry)
    lifetime.limit(to: .distantFuture)
    lifetime.limit(to: nil)
    #expect(lifetime.expiresAt == expiry)
    await lifetime.waitForExpiry()
    #expect(!lifetime.visible)
    lifetime.limit(to: .distantFuture)
    #expect(!lifetime.visible)
    let late = ChatBlockLifetime()
    late.limit(to: .distantPast)
    #expect(!late.visible)
}

@MainActor
@Test func chatBlocksRequireVisibleCurrentPurposeBoundArtifact() async throws {
    let workspace = Workspace(preview: true)
    let reply = Message("Summary", role: .assistant, presentation: mixed)
    let area = UUID()
    let project = Project(name: "Synthetic", areaID: area)
    workspace.state.projects = [project]
    var chat = Chat(title: "Fixture", role: .project, projectID: project.id)
    chat.messages = [reply]
    workspace.state.chats = [chat]
    let block = try #require(reply.presentation?.blocks.last)
    let scope = ChatBlockScope(workspace, chat, reply, block)
    #expect(scope.areaID == area)
    let lifetime = ChatBlockLifetime()
    let context = ChatBlockContext(workspace: workspace, chat: chat, message: reply, block: block,
                                   scope: scope, lifetime: lifetime)
    #expect(context.isCurrent)
    for purpose in [ArtifactPurpose.model, .run] {
        do {
            _ = try await context.artifact(for: purpose)
            Issue.record("A host-only purpose reached the renderer")
        } catch is CancellationError {}
    }
    workspace.state.projects[0].areaID = UUID()
    #expect(!context.isCurrent)
    workspace.state.projects[0].areaID = area
    lifetime.invalidate()
    do {
        _ = try await context.artifact(for: .display)
        Issue.record("Hidden content retained access")
    } catch is CancellationError {}
}

@Test func chatBlocksOnlyReplaceRetainedUserLabelsByExactID() throws {
    let first = ChatFileAttachment(name: "notes.txt", text: "retained")
    let second = ChatFileAttachment(name: "notes.txt", text: "this turn only")
    let snapshot = MessageBlock(id: first.id.uuidString, kind: "file", fallback: first.name,
                                artifact: ArtifactRef(id: UUID(), revision: 1))
    let original = Message("Compare", role: .user, attachments: [first.label, second.label],
                           presentation: .init(blocks: [snapshot]))
    let decoded = try JSONDecoder().decode(Message.self, from: JSONEncoder().encode(original))
    let rows = ChatAttachmentRows(message: decoded, streaming: false)
    #expect(rows.labels == [second.label])
    #expect(rows.snapshots?.blocks == [snapshot])
    let transient = ChatAttachmentRows(message: decoded, streaming: true)
    #expect(transient.labels == [first.label, second.label])
    #expect(transient.snapshots == nil)
    let other = Message("Older label", role: .user, attachments: [second.label],
                        presentation: .init(blocks: [snapshot]))
    let legacy = ChatAttachmentRows(message: other, streaming: false)
    #expect(legacy.labels == [second.label])
    #expect(legacy.snapshots == nil)
}

@Test func chatBlocksUseOneReaderAndNoDuplicateTaskOrCanvasControls() {
    let readers = ChatBlockKind.allCases.filter(\.usesReadingFrame).map(\.rawValue)
    #expect(Set(readers) == ["gallery", "table", "mermaid", "file", "chart", "component"])
}
