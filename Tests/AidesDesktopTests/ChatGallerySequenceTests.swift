import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

private func galleryItem(_ id: String) -> MessageBlock {
    MessageBlock(id: id, kind: "gallery", fallback: id, artifact: ArtifactRef(id: UUID(), revision: 1))
}

@Test func galleryUsesAdjacentIndependentImagesOnly() {
    let first = galleryItem("first")
    let second = galleryItem("second")
    let inline = MessageBlock(id: "inline", kind: "gallery", fallback: "No artifact",
                              text: "https://example.invalid/a.png")
    let forged = MessageBlock(id: "forged", kind: "gallery", fallback: "Untrusted",
                              payload: .string("/some/path"), artifact: first.artifact)
    let blocks = [first, second, inline, galleryItem("third"), forged, galleryItem("fourth"),
                  MessageBlock(id: "text", kind: "markdown", fallback: "Below"), galleryItem("last")]
    let message = Message("Images", role: .assistant, presentation: .init(blocks: blocks))
    #expect(ChatGallerySequence.rows(blocks).map(\.id) == ["first", "inline", "third", "forged", "fourth", "text", "last"])
    #expect(ChatGallerySequence.items(from: first, in: message) == [first, second])
    #expect(ChatGallerySequence.items(from: forged, in: message).isEmpty)
    #expect(ChatGallerySequence.items(from: inline, in: message).isEmpty)
    #expect(ChatGallerySequence.items(from: galleryItem("first"), in: message).isEmpty)
    #expect(ChatGallerySequence.items(from: first, in: message.displaying("Private", until: .distantFuture)).isEmpty)
}

@MainActor
@Test func gallerySelectionCannotCrossTheMessageOrSurviveRevocation() throws {
    let first = galleryItem("first")
    let second = galleryItem("second")
    let message = Message("Images", role: .assistant, presentation: .init(blocks: [first, second]))
    let workspace = Workspace(preview: true)
    var chat = Chat(title: "Fixture", role: .task)
    chat.messages = [message]
    workspace.state.chats = [chat]
    let lifetime = ChatBlockLifetime()
    let root = ChatBlockContext(workspace: workspace, chat: chat, message: message, block: first,
                                scope: ChatBlockScope(workspace, chat, message, first), lifetime: lifetime)
    #expect(root.galleryPage(-1) == nil)
    #expect(root.galleryPage(2) == nil)
    let selected = try #require(root.expanded.galleryPage(1))
    #expect(selected.block == second)
    #expect(selected.scope.artifactID == second.artifact?.id)
    #expect(selected.isExpanded)
    workspace.state.chats[0].messages[0].presentation = .init(blocks: [first, galleryItem("second")])
    #expect(!selected.isCurrent)
    #expect(root.galleryPage(1) == nil)
    workspace.state.chats = [chat]
    workspace.state.revision += 1
    #expect(root.galleryPage(1) == nil)
    workspace.state.revision -= 1
    lifetime.invalidate()
    #expect(!selected.isCurrent)
    #expect(root.galleryPage(0) == nil)
}

@MainActor
@Test func galleryBrowsingUsesOnlyTheOriginalKeptUserImagesInThisChat() throws {
    func snapshot(_ index: Int, kept: Bool = true) -> Message {
        let label = ChatFileAttachment(name: "image-\(index).jpg", image: Data()).label
        let block = MessageBlock(id: label.id.uuidString, kind: "gallery", fallback: label.name,
                                 artifact: ArtifactRef(id: UUID(), revision: 1))
        return Message("Attached", role: .user, attachments: [label],
                       presentation: kept ? .init(blocks: [block]) : nil)
    }
    let workspace = Workspace(preview: true)
    var chat = Chat(title: "Owner", role: .task)
    var other = Chat(title: "Other", role: .task)
    let current = snapshot(1)
    let block = try #require(current.presentation?.blocks.first)
    let assistant = Message("Other", role: .assistant, presentation: current.presentation)
    let previous = snapshot(2)
    let foreign = snapshot(3)
    chat.messages = (10...25).map { snapshot($0) } + [previous, assistant, snapshot(0, kept: false), current]
    other.messages = [foreign]
    workspace.state.chats = [chat, other]
    let context = ChatBlockContext(workspace: workspace, chat: chat, message: current, block: block,
                                   scope: ChatBlockScope(workspace, chat, current, block), lifetime: ChatBlockLifetime())
    let pages = context.recentImages()
    #expect(pages.count == 7)
    let latest = try #require(pages.first)
    #expect(latest.messageID == previous.id)
    let page = try #require(context.retainedPage(latest))
    #expect(page.scope.messageID == previous.id)
    #expect(page.block.artifact == previous.presentation?.blocks.first?.artifact)
    let foreignBlock = try #require(foreign.presentation?.blocks.first)
    let ref = try #require(foreignBlock.artifact)
    #expect(context.retainedPage(.init(messageID: foreign.id, blockID: foreignBlock.id, reference: ref)) == nil)
    let original = try #require(block.artifact)
    #expect(context.retainedPage(.init(messageID: assistant.id, blockID: block.id, reference: original)) == nil)
    workspace.state.chats[0].messages.removeAll { $0.id == previous.id }
    #expect(context.retainedPage(latest) == nil)
    #expect(!page.isCurrent)
    context.lifetime.invalidate()
    #expect(context.recentImages().isEmpty)
}
