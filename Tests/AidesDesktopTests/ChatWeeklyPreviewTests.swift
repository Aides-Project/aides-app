import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ChatWeeklyPreviewTests {
    let cover = ArtifactRef(id: UUID(), revision: 1)
    let canvas = ArtifactRef(id: UUID(), revision: 1)
    let report = ArtifactRef(id: UUID(), revision: 1)

    private func context() -> ChatBlockContext {
        let workspace = Workspace(preview: true)
        var chat = Chat(title: "Test", role: .task)
        let file = MessageBlock(id: "weekly-report", kind: "file", fallback: "Weekly reading report.md", artifact: report)
        let blocks = [MessageBlock(id: "snapshot", kind: "gallery", fallback: "Photo", artifact: cover),
                      MessageBlock(id: "weekly-forecast", kind: "canvas", fallback: "Estimate", artifact: canvas), file]
        let item = Message("Report", role: .assistant, presentation: MessagePresentation(blocks: blocks))
        chat.messages = [item]
        workspace.state.chats = [chat]
        return ChatBlockContext(workspace: workspace, chat: chat, message: item, block: file,
                                scope: .init(workspace, chat, item, file), lifetime: .init())
    }

    @Test func changingGoalsKeepsOnlyTheSameValidatedSources() throws {
        let file = context()
        let first = try #require(WeeklyCanvasPlan(weekday: 35, saturday: 60, sunday: 45))
        let second = try #require(WeeklyCanvasPlan(weekday: 40, saturday: 60, sunday: 45))
        let draft = ChatReportDraft.Selection(cover: cover, canvas: canvas, plan: first)
        let inputs = try #require(ChatWeeklyInputs(report: file, selection: draft))
        #expect(inputs.matches(.init(cover: cover, canvas: canvas, plan: second)))
        #expect(second.total - first.total == 25)
        #expect(!inputs.matches(.init(cover: nil, canvas: canvas, plan: first)))
        #expect(!inputs.matches(.init(cover: cover, canvas: nil, plan: nil)))
        #expect(!inputs.matches(.init(cover: cover, canvas: canvas, plan: nil)))
        inputs.lifetime.limit(to: .distantPast)
        #expect(!inputs.matches(draft))
        #expect(file.isCurrent)
    }

    @Test func mismatchedRevisionRoleAndSameRevisionRedactionAreRejected() throws {
        let file = context()
        let plan = try #require(WeeklyCanvasPlan(weekday: 35, saturday: 60, sunday: 45))
        let stale = ArtifactRef(id: cover.id, revision: 2)
        for invalid in [
            ChatReportDraft.Selection(cover: stale, canvas: nil, plan: nil),
            .init(cover: canvas, canvas: nil, plan: nil), .init(cover: nil, canvas: cover, plan: plan),
            .init(cover: report, canvas: nil, plan: nil), .init(cover: nil, canvas: nil, plan: plan),
            .init(cover: nil, canvas: canvas, plan: nil), .init(cover: nil, canvas: nil, plan: nil)
        ] {
            #expect(ChatWeeklyInputs(report: file, selection: invalid) == nil)
        }
        let selection = ChatReportDraft.Selection(cover: cover, canvas: nil, plan: nil)
        let inputs = try #require(ChatWeeklyInputs(report: file, selection: selection))
        let remaining = try #require(file.message.presentation?.blocks.filter { $0.artifact != cover })
        file.workspace.state.chats[0].messages[0].presentation = .init(blocks: remaining)
        #expect(!inputs.matches(selection))
        #expect(ChatWeeklyInputs(report: file, selection: selection) == nil)
        let planOnly = ChatReportDraft.Selection(cover: nil, canvas: canvas, plan: plan)
        let forecast = try #require(ChatWeeklyInputs(report: file, selection: planOnly))
        #expect(forecast.matches(planOnly))
        file.workspace.state.revision += 1
        #expect(!forecast.matches(planOnly))
    }

    @Test func savePanelPinsExactGoalsAndEarlierExpiry() async throws {
        let file = context()
        let draft = ChatReportDraft()
        let first = try #require(WeeklyCanvasPlan(weekday: 35, saturday: 60, sunday: 45))
        let second = try #require(WeeklyCanvasPlan(weekday: 40, saturday: 60, sunday: 45))
        let selection = ChatReportDraft.Selection(cover: cover, canvas: canvas, plan: first)
        let inputs = try #require(ChatWeeklyInputs(report: file, selection: selection))
        let photo = try #require(inputs.cover)
        let work = try #require(inputs.canvas)
        let limit = Date.now.addingTimeInterval(120)
        draft.selectCover(context: photo, reference: cover, expiresAt: limit)
        draft.selectPlan(context: work, plan: first)
        let digest = ArtifactFormat.digest(Data("Synthetic".utf8))
        let export = ChatWeeklyExport(inputs: inputs, selection: selection, draft: draft, coverDigest: digest)
        #expect(export.isCurrent)
        #expect(export.expiresAt == limit)
        #expect(!ChatWeeklyExport(inputs: inputs, selection: selection, draft: draft, coverDigest: nil).isCurrent)
        draft.selectCover(context: photo, reference: cover, expiresAt: .distantFuture)
        #expect(export.expiresAt == limit)
        draft.selectPlan(context: work, plan: second)
        #expect(inputs.matches(selection))
        #expect(!export.isCurrent)
        await #expect(throws: CancellationError.self) { try await export.download(originalDigest: digest) }
        let changed = try #require(draft.selection(for: file))
        let updated = ChatWeeklyExport(inputs: inputs, selection: changed, draft: draft, coverDigest: digest)
        #expect(updated.isCurrent)
        draft.clearCover(context: file)
        #expect(!updated.isCurrent)
        #expect(file.isCurrent)
        draft.reset()
    }
}
