import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor struct ChatReportDraftTests {
    @Test func grantScopeAndExpiryAreIndependent() throws {
        let workspace = Workspace(preview: true)
        var chat = Chat(title: "Synthetic", role: .task)
        let cover = ArtifactRef(id: UUID(), revision: 1)
        let canvas = ArtifactRef(id: UUID(), revision: 1)
        let report = ArtifactRef(id: UUID(), revision: 1)
        let gallery = MessageBlock(id: "cover", kind: "gallery", fallback: "Cover", artifact: cover)
        let work = MessageBlock(id: "plan", kind: "canvas", fallback: "Forecast", artifact: canvas)
        let file = MessageBlock(id: "weekly-report", kind: "file", fallback: "Report", artifact: report)
        let presentation = MessagePresentation(blocks: [gallery, work, file])
        let first = Message("First", role: .assistant, presentation: presentation)
        let second = Message("Second", role: .assistant, presentation: presentation)
        chat.messages = [first, second]
        workspace.state.chats = [chat]
        func context(_ block: MessageBlock, _ message: Message) -> ChatBlockContext {
            ChatBlockContext(workspace: workspace, chat: chat, message: message, block: block,
                             scope: .init(workspace, chat, message, block), lifetime: .init())
        }
        let draft = ChatReportDraft()
        let plan = try #require(WeeklyCanvasPlan(weekday: 40, saturday: 60, sunday: 45))
        let photo = context(gallery, first)
        let slider = context(work, first)
        let reader = context(file, first)
        draft.selectCover(context: photo, reference: canvas, expiresAt: nil)
        #expect(draft.selection(for: reader) == nil)
        let earlier = Date().addingTimeInterval(600)
        let later = earlier.addingTimeInterval(200)
        reader.lifetime.limit(to: later)
        draft.selectCover(context: photo, reference: cover, expiresAt: earlier)
        draft.selectPlan(context: slider, plan: plan)
        slider.lifetime.invalidate()
        let selected = try #require(draft.selection(for: reader))
        #expect(draft.deadline(for: reader) == earlier)
        #expect(selected.cover == cover && selected.canvas == canvas && selected.plan?.total == 305)
        #expect(draft.selection(for: context(file, second)) == nil)
        workspace.state.chats[0].messages[0].presentation = MessagePresentation(blocks: [work, file])
        #expect(reader.isCurrent)
        #expect(draft.selection(for: reader)?.cover == nil)
        #expect(draft.selection(for: reader)?.plan == plan)
        #expect(draft.deadline(for: reader) == later)
        workspace.state.chats = [chat]
        draft.selectCover(context: photo, reference: cover, expiresAt: .distantPast)
        #expect(draft.selection(for: reader)?.cover == nil)
        #expect(draft.selection(for: reader)?.plan == plan)
        workspace.state.revision += 1
        #expect(draft.selection(for: reader) == nil)
        #expect(draft.selection(for: context(file, first)) == nil)
        draft.reset()
    }
}
