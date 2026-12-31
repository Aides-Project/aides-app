#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

extension SubagentComparisonDesktopTests {
    @Test func noSubtasksReceiptMustMatchTheDeliveredTurn() throws {
        let workspace = UUID(), chat = UUID(), taskID = UUID(), question = UUID()
        let body = "Two assistants independently verified the quote."
        func receipt(_ id: UUID, in room: UUID, origin: UUID?) -> RunSummary {
            var task = RunSummary(title: "Reply", chatID: room, id: id, inputMessageID: origin)
            task.status = .completed
            task.noSubtasksDispatched = true
            return task
        }
        func message(id: UUID? = nil, role: MessageRole = .assistant, owner: UUID? = nil,
                     room: UUID? = nil, task: UUID? = nil, origin: UUID? = nil) -> Message {
            var answer = Message(body, role: role, id: id ?? taskID)
            answer.turnIdentity = .init(workspaceID: owner ?? workspace, areaID: nil, projectID: nil,
                chatID: room ?? chat, originMessageID: origin ?? question, taskID: task ?? taskID, attemptID: UUID())
            return answer
        }
        func shows(_ task: RunSummary?, _ answer: Message) -> Bool {
            ChatReplyResultSlot.confirmsNoSubtasks(task, message: answer, chat: chat, workspaceID: workspace)
        }
        let answer = message()
        let original = receipt(taskID, in: chat, origin: question)
        let signed = try AppJSON.decoder().decode(RunSummary.self, from: AppJSON.encoder().encode(original))
        #expect(shows(signed, answer))
        #expect(!shows(nil, answer))
        for hint in [nil, false] as [Bool?] {
            var unconfirmed = signed
            unconfirmed.noSubtasksDispatched = hint
            #expect(!shows(unconfirmed, answer))
        }
        for status in [WorkStatus.queued, .running, .waiting, .cancelled, .failed] {
            var unfinished = signed
            unfinished.status = status
            #expect(!shows(unfinished, answer))
        }
        #expect(!ChatReplyResultSlot.confirmsNoSubtasks(signed, message: answer, chat: chat, workspaceID: nil))
        #expect(!shows(receipt(taskID, in: UUID(), origin: question), answer))
        #expect(!shows(receipt(UUID(), in: chat, origin: question), answer))
        #expect(!shows(receipt(taskID, in: chat, origin: UUID()), answer))
        #expect(!shows(receipt(taskID, in: chat, origin: nil), answer))
        var restricted = answer.displaying("Private", until: .distantFuture)
        restricted.turnIdentity = answer.turnIdentity
        var handoff = answer
        handoff.handoff = .init(status: .completed, incoming: false, destination: .init(chat: UUID(), message: UUID()))
        for other in [restricted, handoff, Message(body, role: .assistant, id: taskID), message(id: UUID()),
                      message(role: .user), message(owner: UUID()), message(room: UUID()),
                      message(task: UUID()), message(origin: UUID())] {
            #expect(!shows(signed, other))
        }
        #expect(ChatReplyCopy.text(for: answer) == body)
    }

    @Test func noSubtasksReceiptUsesThisProjectAndAttemptEvenWithoutProgress() {
        let workspace = UUID(), area = UUID(), attempt = UUID()
        let project = Project(name: "Estimates", areaID: area)
        let other = Project(name: project.name, areaID: area)
        var chat = Chat(title: "Review", role: .task, projectID: project.id, areaID: area)
        let question = Message("Compare the two estimates.", role: .user)
        var reply = Message("A is cheaper.", role: .assistant)
        reply.turnIdentity = .init(workspaceID: workspace, areaID: area, projectID: project.id, chatID: chat.id,
                                   originMessageID: question.id, taskID: reply.id, attemptID: attempt)
        chat.messages = [question, reply]
        var task = RunSummary(title: "Reply", chatID: chat.id, id: reply.id, inputMessageID: question.id)
        task.status = .completed
        task.followUpAttemptID = attempt
        task.noSubtasksDispatched = true
        func rows(_ room: Chat, _ owner: Project?, origins: [UUID: UUID]? = [:]) -> ChatReplyRows {
            ChatReplyRows(chat: room, tasks: [task], origins: origins, workspaceID: workspace, project: owner)
        }
        let saved = [reply.id: question.id]
        for origins in [nil, [:]] as [[UUID: UUID]?] {
            let short = rows(chat, project, origins: origins)
            #expect(short.confirmedNoSubtasks == [reply.id])
            #expect(short.byAnswer.isEmpty && short.byOrigin.isEmpty && !short.hasDetachedPending)
        }
        let withProgress = rows(chat, project, origins: saved)
        #expect(withProgress.confirmedNoSubtasks == [reply.id])
        #expect(withProgress.byAnswer[reply.id]?.id == task.id && withProgress.byOrigin.isEmpty)
        task.followUpAttemptID = UUID()
        #expect(rows(chat, project).confirmedNoSubtasks.isEmpty)
        #expect(rows(chat, project, origins: saved).confirmedNoSubtasks.isEmpty)
        task.followUpAttemptID = attempt
        #expect(rows(chat, nil).confirmedNoSubtasks.isEmpty)
        #expect(rows(chat, other).confirmedNoSubtasks.isEmpty)
        var moved = project
        moved.areaID = UUID()
        #expect(rows(chat, moved).confirmedNoSubtasks.isEmpty)
        var mixed = chat
        mixed.messages[1].turnIdentity = .init(workspaceID: workspace, areaID: area, projectID: other.id,
            chatID: chat.id, originMessageID: question.id, taskID: reply.id, attemptID: attempt)
        #expect(rows(mixed, project, origins: saved).confirmedNoSubtasks.isEmpty)
        chat.archivedAt = .now
        #expect(rows(chat, project, origins: saved).confirmedNoSubtasks.isEmpty)
    }

    private enum ReceiptCase: String, CaseIterable {
        case confirmed, archived, legacy, wrongOwner, wrongOrigin, missingQuestion
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEAM_REVIEW_SCREENSHOTS"] != nil))
    func noSubtasksReceiptInTheActualTranscript() async throws {
        try #require(ChatPresentationMode.enabled && ProcessInfo.processInfo.environment["AIDES_CHAT_TIMELINE_LIVE"] != "1")
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_TEAM_REVIEW_SCREENSHOTS"])
        let base = URL(fileURLWithPath: path, isDirectory: true)
        let directory = base.deletingLastPathComponent().appending(path: base.lastPathComponent + "-receipts")
        try #require(path.hasPrefix("/") && !FileManager.default.fileExists(atPath: directory.path))
        for language in [AppLanguage.simplifiedChinese, .english] {
            let suite = "synthetic.chat.team.receipt." + UUID().uuidString
            let preferences = try #require(UserDefaults(suiteName: suite))
            defer { preferences.removePersistentDomain(forName: suite) }
            let localization = DesktopLocalization(preferences: preferences)
            localization.language = language
            try await ReadingBaselineWindowTests.withLanguage(language) {
                try await DesktopLocalization.$shared.withValue(localization) {
                    for sample in ReceiptCase.allCases {
                        try await exerciseReceipt(sample, zh: language == .simplifiedChinese, directory: directory)
                    }
                }
            }
        }
    }

    private func exerciseReceipt(_ sample: ReceiptCase, zh: Bool, directory: URL) async throws {
        let question = Message(zh ? "请分别核价。" : "Check the two prices independently.", role: .user)
        let taskID = UUID()
        // A short completion can have no progress row after a restart.
        // A conflicting row, unlike a missing row, contradicts the binding.
        let archived: [UUID: UUID]? = switch sample {
        case .archived: [taskID: question.id]
        case .wrongOrigin: [taskID: UUID()]
        default: nil
        }
        try await isolated(window: true, archivedProgress: archived) { peer in
            let workspace = peer.workspace
            let owner = try #require(workspace.currentWorkspaceID)
            var chat = peer.chat
            let raw = zh ? "两位助手分别核价，甲比乙便宜 10 元。" :
                "Two assistants checked the prices. A costs $10 less than B."
            var answer = Message(raw, role: .assistant, id: taskID)
            answer.turnIdentity = .init(workspaceID: sample == .wrongOwner ? UUID() : owner,
                areaID: chat.areaID, projectID: chat.projectID, chatID: chat.id,
                originMessageID: question.id, taskID: taskID, attemptID: UUID())
            var task = RunSummary(title: "Reply", chatID: chat.id, modelID: chat.modelID,
                                  id: taskID, inputMessageID: question.id)
            task.status = .completed
            task.noSubtasksDispatched = sample == .legacy ? nil : true
            if sample == .archived {
                // A saved, four-event run has an origin in the compact index.
                // The transcript must restore its details from the actual GET.
                let turn = try #require(answer.turnIdentity)
                func event(_ sequence: Int, _ status: WorkStatus, _ phase: TaskPhase) -> TaskProgress {
                    TaskProgress(workspaceID: owner, taskID: taskID, chatID: chat.id, originMessageID: question.id,
                                 attemptID: status == .queued ? nil : turn.attemptID, sequence: sequence,
                                 status: status, phase: phase, verified: 0, missing: 0, date: task.updatedAt)
                }
                let saved = event(4, .completed, .completed)
                try #require(saved.needsProgressRow(hasOperations: false) && saved.isResult(for: turn))
                peer.restoredProgress = TaskProgressPage(summary: saved, events: [
                    event(1, .queued, .queued), event(2, .running, .started), event(3, .running, .ready), saved
                ], reset: false, hasMore: false)
            }
            chat.messages = sample == .missingQuestion ? [answer] : [question, answer]
            peer.state.chats = [chat]
            peer.state.tasks = [task]
            workspace.state = peer.state
            #expect(workspace.replyOrigins?[taskID] == archived?[taskID])
            let view = ChatTimelineFixture(workspace: workspace, chat: chat, width: 460, height: 750,
                                           dark: !zh, type: .init(ui: 18, content: 18))
            defer { view.window.close() }
            try await view.settle {
                view.find(SelectionTextView.self).contains { !$0.visibleRect.isEmpty && $0.string == raw }
            }
            let marker = "chat-no-subtasks-dispatched"
            let notice = zh ? "本次未启动子任务（主机已确认）。" : "The host confirmed that no subtasks were started."
            let expected = sample == .confirmed || sample == .archived
            if expected {
                try await view.waitForElement { node in
                    guard node.accessibilityIdentifier?() == marker else { return false }
                    let value = (node.accessibilityValue?() as Any?) as? String
                    return [node.accessibilityLabel?(), node.accessibilityTitle?(), value].contains(notice)
                }
            }
            if sample == .archived {
                let saved = zh ? "回复已保存" : "Reply saved"
                try await view.waitForElement { node in
                    node.accessibilityIdentifier?() == "reply-plan" &&
                        (node.accessibilityLabel?() == saved || node.accessibilityTitle?() == saved)
                }
            }
            try await view.settle()
            _ = view.host.accessibilityHitTest(view.window.convertPoint(toScreen: .init(x: 20, y: 20)))
            let events = FollowUpInteractionTests()
            let visible = events.element(in: view.host) { $0.accessibilityIdentifier?() == marker }
            #expect(visible == expected)
            let loading = zh ? "正在载入步骤" : "Loading steps"
            let spinner = events.element(in: view.host) {
                $0.accessibilityLabel?() == loading || $0.accessibilityTitle?() == loading
            }
            try #require(!spinner)
            let plan = events.element(in: view.host) { $0.accessibilityIdentifier?() == "reply-plan" }
            #expect(plan == (sample == .archived))
            let requested = "GET /api/v1/tasks/\(taskID.uuidString)/progress?after=0"
            #expect(peer.progressRequests == (sample == .archived ? [requested] : []))
            let delivered = try #require(workspace.state.chats.first?.messages.last)
            #expect(delivered.text == raw && ChatReplyCopy.text(for: delivered) == raw)
            #expect(!view.find(SelectionTextView.self).contains { $0.string.contains(notice) })
            #expect(peer.probes.isEmpty && peer.messagePaths.isEmpty)
            let prefix = zh ? "zh" : "en"
            try view.capture(to: directory.appending(path: "\(prefix)-\(sample.rawValue).png"))
        }
    }
}
#endif
