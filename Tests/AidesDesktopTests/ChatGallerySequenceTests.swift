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
