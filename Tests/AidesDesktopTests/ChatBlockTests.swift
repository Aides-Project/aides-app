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
