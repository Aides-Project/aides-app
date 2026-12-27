import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ChatGalleryCoverTests {
    @Test func coverIsAnExplicitSameReplyPointerAndSiblingLeasesStayIndependent() throws {
        let workspace = Workspace(preview: true)
        let pictures = (1...3).map { index in
            MessageBlock(id: "p-\(index)", kind: "gallery", fallback: "cover.png",
                         artifact: .init(id: UUID(), revision: 1))
        }
        let report = MessageBlock(id: "weekly-report", kind: "file", fallback: "阅读周报.md",
                                  artifact: .init(id: UUID(), revision: 1))
        let reply = Message("周报", role: .assistant, presentation: .init(blocks: pictures + [report]))
        let other = Message("另一次对话", role: .assistant, presentation: reply.presentation)
        let photos = Message("图库", role: .assistant, presentation: .init(blocks: pictures))
        var chat = Chat(title: "Fixture", role: .task)
        chat.messages = [reply, other, photos]
        workspace.state.chats = [chat]
        let row = ChatBlockLifetime()
        func context(_ message: Message, _ block: MessageBlock) -> ChatBlockContext {
            ChatBlockContext(workspace: workspace, chat: chat, message: message, block: block,
                             scope: .init(workspace, chat, message, block), lifetime: row)
        }
        let first = context(reply, pictures[0])
        let second = try #require(first.galleryPage(1)?.galleryContent(lifetime: ChatBlockLifetime()))
        let third = try #require(first.expanded.galleryPage(2)?.galleryContent(lifetime: ChatBlockLifetime()))
        let preview = context(reply, report)
        let draft = ChatReportDraft()
        #expect(first.canChooseReportCover && second.canChooseReportCover && third.canChooseReportCover)
        #expect(!context(photos, pictures[1]).canChooseReportCover)
        #expect(!preview.canChooseReportCover)
        #expect(third.isExpanded)
        #expect(draft.selection(for: preview) == nil)

        second.lifetime.limit(to: .distantPast)
        #expect(!second.isCurrent && !second.canChooseReportCover)
        #expect(row.visible && third.isCurrent && first.isCurrent)
        #expect(first.galleryContent(lifetime: second.lifetime) == nil)
        draft.selectCover(context: second, reference: try #require(second.block.artifact), expiresAt: nil)
        #expect(draft.selection(for: preview) == nil)
        let reference = try #require(third.block.artifact)
        draft.selectCover(context: third, reference: reference, expiresAt: .distantFuture)
        let selection = try #require(draft.selection(for: preview))
        #expect(selection.cover == reference && selection.plan == nil && selection.canvas == nil)
        #expect(draft.selection(for: context(other, report)) == nil)
        #expect(workspace.state.chats[0].messages == chat.messages)
        draft.clearCover(context: third)
        #expect(draft.selection(for: preview) == nil)
        draft.selectCover(context: third, reference: reference, expiresAt: .distantPast)
        #expect(draft.selection(for: preview) == nil)
        draft.selectCover(context: third, reference: reference, expiresAt: nil)
        workspace.state.revision += 1
        #expect(draft.selection(for: preview) == nil)
        #expect(!third.isCurrent && !first.isCurrent)
    }
}
