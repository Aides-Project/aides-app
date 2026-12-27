import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ChatSettingsSheetTests {
    @Test func archiveAllowsAnOptionalReportForOneLiveChatWithNoUnfinishedTask() async throws {
        let workspace = Workspace(preview: true)
        let chat = Chat(title: "同名", role: .task)
        let other = Chat(title: chat.title, role: .task)
        workspace.state.chats = [chat, other]
        let edit = ChatSettingEdit.archive(chat: chat.id, area: nil, project: nil)
        let request = try #require(ChatSettingRequest(edit, in: workspace))
        var draft = SettingsFieldDraft("")
        for value in ["", " \n\t "] {
            draft.value = value
            #expect(edit.accepts(draft))
        }
        for value in [String(repeating: "好", count: 3001), String(repeating: "👩‍💻", count: 1200)] {
            draft.value = value
            #expect(!edit.accepts(draft))
        }
        draft.value = String(repeating: "好", count: 3000)
        #expect(edit.accepts(draft))
        workspace.state.tasks = [RunSummary(title: "Example", chatID: other.id)]
        #expect(!edit.hasPendingTask(in: workspace.state))
        workspace.state.tasks.append(RunSummary(title: "Example", chatID: chat.id))
        #expect(edit.hasPendingTask(in: workspace.state))
        workspace.state.tasks[1].status = .cancelled
        #expect(!edit.hasPendingTask(in: workspace.state))
        workspace.state.chats[0].areaID = UUID()
        #expect(!request.current(in: workspace))
        workspace.state.chats = [chat, other]
        #expect(request.current(in: workspace))
        #expect(await workspace.archive(chat.id, report: "已完成"))
        #expect(workspace.state.chats.first { $0.id == chat.id }?.report == "已完成")
        #expect(workspace.state.chats.first { $0.id == other.id }?.archivedAt == nil)
        #expect(!request.current(in: workspace))
        #expect(await workspace.archive(other.id, report: nil))
        #expect(workspace.state.chats.first { $0.id == other.id }?.archivedAt != nil)
        #expect(workspace.state.chats.first { $0.id == other.id }?.report == nil)
    }

    @Test func preferenceKeepsConflictingDraftAndRejectsChangedSessions() throws {
        let workspace = Workspace(preview: true)
        let edit = ChatSettingEdit.preference
        let request = try #require(ChatSettingRequest(edit, in: workspace))
        var draft = SettingsFieldDraft("Old")
        draft.value = "  Old "
        #expect(!edit.accepts(draft))
        draft.value = "更简短"
        draft.receive("Synced")
        #expect(draft.conflict && !edit.accepts(draft) && draft.value == "更简短")
        draft.keepDraft()
        #expect(edit.accepts(draft))
        draft.value = String(repeating: "a", count: 2001)
        #expect(!edit.accepts(draft))
        draft.value = ""
        #expect(edit.accepts(draft))
        #expect(request.current(in: workspace))
        workspace.deviceID = UUID()
        #expect(!request.current(in: workspace))
    }

    @Test func projectSelectionStaysLocalToTheNextTurnAndRechecksScope() throws {
        let workspace = Workspace(preview: true)
        let local = try #require(workspace.state.chatModels.first { $0.kind.isLocal })
        let area = UUID()
        var project = Project(name: "Test", areaID: area)
        project.checkBinding = CheckBinding(id: UUID(), platform: .trustedMac, canReport: true)
        workspace.state.projects = [project]
        var chat = Chat(title: "Example", role: .task, projectID: project.id, areaID: area)
        chat.modelID = local.id
        workspace.state.chats = [chat]
        let review = try #require(ProjectCheckReview(workspace: workspace, chat: chat, model: local))
        #expect(review.available(in: workspace, chat: chat))
        #expect(review.choice(run: true, report: "review.md")?.report == "review.md")
        #expect(review.choice(run: true, report: "../report.md") == nil)
        #expect(review.choice(run: false, report: "report.md") == nil)
        #expect(workspace.projectSelections.isEmpty)
        workspace.state.chats[0].modelID = nil
        #expect(!review.available(in: workspace, chat: chat))
        workspace.state.chats = [chat]
        workspace.state.projects[0].checkBinding = CheckBinding(id: UUID(), platform: .untrustedMac, canReport: false)
        #expect(!review.available(in: workspace, chat: chat))
        let inspect = try #require(ProjectCheckReview(workspace: workspace, chat: chat, model: local))
        #expect(inspect.choice(run: true, report: nil) == nil)
        #expect(inspect.choice(run: false, report: nil) != nil)
        workspace.state.chats[0].areaID = UUID()
        #expect(!inspect.approval.available(in: workspace))
        workspace.state.chats = [chat]
        workspace.state.chats[0].approval = ApprovalSetting(.delegate)
        #expect(!inspect.approval.available(in: workspace))
    }

    @Test func filteringKeepsApprovedItemsAndDoesNotReplaceConcurrentChoices() {
        let skill = TurnOption(UUID(), .skill, "会议", "Private", eligible: false)
        let first = TurnOption(UUID(), .reference, "Notes", "", eligible: true)
        let second = TurnOption(UUID(), .reference, "Notes", "", eligible: true)
        let choices = [skill, first, second]
        let result = ChatReviewOptions.visible(choices, search: "notes", requested: second.id, approved: [skill.id])
        #expect(result.map(\.id) == [second.id, skill.id, first.id])
        #expect(ChatReviewOptions.visible(choices, search: "会", requested: nil, approved: []).map(\.id) == [skill.id])
        #expect(ChatReviewOptions.visible(choices, search: "Private", requested: nil, approved: []).isEmpty)
        var selection = TurnSelection(revision: 2)
        #expect(ChatReviewBaseline(nil).matches(nil))
        #expect(!ChatReviewBaseline(nil).matches(selection))
        selection.approved = [skill.id]
        let snapshot = ChatReviewBaseline(selection)
        #expect(snapshot.matches(selection))
        selection.handoffChatID = UUID()
        #expect(!snapshot.matches(selection))
        selection.handoffChatID = nil
        selection.approvePreference = true
        #expect(!snapshot.matches(selection))
        #expect(!snapshot.matches(nil))
    }

    @Test func cannotReferencePrivateSystemHandoffOrArchivedMessages() {
        var chat = Chat(title: "Example", role: .task)
        let ordinary = Message("Public", role: .user)
        let temporary = Message("Short lived", role: .assistant).displaying("Private", until: .distantFuture)
        var handoff = Message("For another chat", role: .user)
        handoff.handoff = HandoffNotice(status: .delivered, incoming: true)
        chat.messages = [ordinary, temporary, handoff, Message("System", role: .system)]
        var state = AppState()
        state.chats = [chat]
        #expect(ChatTurnSources.availableReference(ordinary.id, in: state))
        for message in chat.messages.dropFirst() {
            #expect(!ChatTurnSources.availableReference(message.id, in: state))
        }
        state.chats[0].archivedAt = .now
        #expect(!ChatTurnSources.availableReference(ordinary.id, in: state))
    }

    @Test func canvasReviewPinsSourceVersionAndTurn() throws {
        let workspace = Workspace(preview: true)
        let chat = Chat(title: "Canvas", role: .task)
        let model = try #require(workspace.state.chatModels.first)
        let target = try #require(ChatTurnTarget(workspace, chat: chat, model: model))
        let message = Message("Canvas", role: .assistant)
        let id = UUID()
        func scope(_ version: Int) -> ChatBlockScope {
            let block = MessageBlock(id: "demo", kind: "canvas", fallback: "Demo",
                                     artifact: ArtifactRef(id: id, revision: version))
            return ChatBlockScope(workspace, chat, message, block)
        }
        let review = CanvasSourceReview(scope: scope(1), target: target)
        #expect(review.matches(scope(1), target: target))
        #expect(!review.matches(scope(2), target: target))
        #expect(!review.matches(scope(1), target: nil))
        workspace.state.revision += 1
        #expect(!review.matches(scope(1), target: ChatTurnTarget(workspace, chat: chat, model: model)))
    }

    @Test func sheetsFitSmallParentsAndExposeTranslatedLabels() {
        let compact = CGSize(width: 320, height: 300)
        for font in [CGFloat(13), 20] {
            #expect(ChatEditSheet<EmptyView>.preferred(available: compact, font: font) == compact)
        }
        let large = CGSize(width: 1160, height: 780)
        #expect(ChatEditSheet<EmptyView>.preferred(available: large, font: 20).width >
                ChatEditSheet<EmptyView>.preferred(available: large, font: 13).width)
        for label in ["Search skills and references",
                      "This preference applies to future replies in every chat on all workspace devices.",
                      "Shorten this text to at most [[1]] characters.",
                      "This chat’s sources changed in another window. Close and review them again.",
                      "Clear the previous selection before choosing sources again."] {
            #expect(L10n.lookup(label, language: .english) == label)
            #expect(L10n.lookup(label, language: .simplifiedChinese) != label)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_COMPOSER_RENDER"] != nil))
    func returnRestoresTheOriginalUTF16SelectionWithoutMutatingTheDraft() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 320, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let draft = "草稿 📖 English"
        let range = (draft as NSString).range(of: "📖 English")
        let field = ComposerTextView(usingTextLayoutManager: false)
        field.string = draft
        window.contentView = field
        let editor = ChatComposerFocus()
        editor.field = field
        try #require(window.makeFirstResponder(field))
        field.setSelectedRange(range)
        editor.save()
        window.makeFirstResponder(nil)
        field.setSelectedRange(NSRange(location: 0, length: 0))
        editor.restore()
        #expect(window.firstResponder === field)
        #expect(field.selectedRange() == range && field.string == draft)
        let reading = SelectionTextView(usingTextLayoutManager: false)
        reading.string = draft
        reading.isEditable = false
        reading.isSelectable = true
        window.contentView = reading
        try #require(window.makeFirstResponder(reading))
        reading.setSelectedRange(range)
        let anchor = ManagementFocus()
        anchor.capture(in: window)
        window.makeFirstResponder(nil)
        reading.setSelectedRange(NSRange(location: 0, length: 0))
        anchor.restore(in: window)
        #expect(window.firstResponder === reading)
        #expect(reading.selectedRange() == range && reading.string == draft)
    }
}
