import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ChatFollowUpTests {
    @MainActor struct Scenario {
        let id = UUID()
        let device = UUID()
        let target: ChatFollowUpTarget
        var state: AppState

        init(cloud: Bool = false) throws {
            var state = AppState()
            state.supportsChatFollowUps = true
            if cloud {
                let connection = CloudPreviewData.save(.openAIKey, to: &state)
                try #require(state.enableCloudConnection(connection) == true)
            } else {
                state.models = [ModelProfile(name: "Local", kind: .mock, endpoint: "", model: "context-fixture")]
            }
            let model = try #require(state.chatModels.first)
            var chat = Chat(title: "Compare", role: .task)
            let origin = Message("Compare two drafts.", role: .user)
            chat.messages = [origin]
            chat.modelID = model.id
            var task = RunSummary(title: "Compare", chatID: chat.id, modelID: model.id, inputMessageID: origin.id)
            task.status = .waiting
            task.followUpAttemptID = UUID()
            state.chats = [chat]
            state.tasks = [task]
            let current = ChatFollowUpTarget(task: task, chat: chat, state: state,
                workspaceID: id, route: ChatModelRoute(model, in: state))
            target = try #require(current)
            self.state = state
        }

        @discardableResult mutating func receipt(for request: ChatFollowUpRequest) -> ChatFollowUp {
            let message = ChatSubmission.messageID(device: device, chat: target.chatID, request: request.requestID)
            let child = request.mode == .queue ? UUID() : nil
            let item = ChatFollowUp(id: message, chatID: target.chatID, taskID: target.taskID,
                originMessageID: target.originMessageID, attemptID: target.attemptID, mode: request.mode,
                text: request.text, sequence: state.chatFollowUps.count + 1,
                status: child == nil ? .received : .queued, queuedTaskID: child)
            state.chatFollowUps.append(item)
            if let child {
                state.tasks.append(RunSummary(title: "Next", chatID: target.chatID, modelID: target.route.modelID,
                                              id: child, inputMessageID: message))
            }
            return item
        }
    }

    @Test func defaultAndLocalizations() {
        #expect(ChatFollowUpMode.initial == .steer)
        #expect(ChatFollowUpMode.initial.other == .queue)
        for choice in ChatFollowUpMode.allCases {
            #expect(choice.other != choice)
            #expect(choice.other.other == choice)
        }
        for text in ["Queue", "Steer", "Follow-up behavior", "排队", "追加", "跟进消息行为"] {
            #expect(SettingsPane.general.matches(text))
        }
        #expect(L10n.lookup("Steer", language: .simplifiedChinese) == "追加")
        #expect(L10n.lookup("Queue", language: .simplifiedChinese) == "排队")
        #expect(L10n.lookup("Steer the current task", language: .simplifiedChinese) == "追加到当前任务")
        #expect(L10n.lookup("Queue after the current task", language: .simplifiedChinese) == "排在当前任务之后")
    }

    @Test func targetStaysOnWaitingParentAndExpiresWithAttemptOrLease() throws {
        var s = try Scenario()
        let target = s.target
        s.receipt(for: target.request(UUID(), mode: .queue, text: "Next"))
        #expect(target.current(in: s.state, workspace: s.id))
        #expect(!target.current(in: s.state, workspace: nil))
        #expect(!target.current(in: s.state, workspace: UUID()))
        for status in [WorkStatus.running, .queued, .waiting] {
            s.state.tasks[0].status = status
            #expect(ChatFollowUpTarget.active(in: target.chatID, state: s.state)?.id == target.taskID)
            #expect(target.current(in: s.state, workspace: s.id))
        }
        var legacy = s.state
        legacy.supportsChatFollowUps = false
        #expect(!target.current(in: legacy, workspace: s.id))
        var missing = s.state
        missing.chats[0].messages.removeAll()
        #expect(!target.current(in: missing, workspace: s.id))
        s.state.tasks[0].followUpAttemptID = UUID()
        #expect(!target.current(in: s.state, workspace: s.id))
        s.state.tasks[0].status = .cancelled
        #expect(!target.current(in: s.state, workspace: s.id))
    }

    @Test func identicalTextDoesNotConfirmADifferentSubmission() throws {
        var s = try Scenario()
        let target = s.target
        let key = UUID()
        let original = target.request(key, mode: .steer, text: "Keep it short.")
        s.receipt(for: original)
        #expect(!original.approveCloud)
        #expect(original.accepted(in: s.state, device: s.device))
        #expect(!original.accepted(in: s.state, device: UUID()))
        #expect(!target.request(UUID(), mode: .steer, text: original.text).accepted(in: s.state, device: s.device))
        #expect(!target.request(key, mode: .queue, text: original.text).accepted(in: s.state, device: s.device))
        #expect(!target.request(key, mode: .steer, text: original.text + " ").accepted(in: s.state, device: s.device))
        s.state.chatFollowUps[0].status = .started
        #expect(!original.accepted(in: s.state, device: s.device))
    }

    @Test func aQueueHeadWaitingForTheExecutorCanOnlyBeWithdrawn() throws {
        var s = try Scenario()
        let item = s.receipt(for: s.target.request(UUID(), mode: .queue, text: "Next"))
        s.state.chats[0].messages.append(Message(item.text, role: .user, id: item.id))
        s.state.tasks[0].status = .cancelled
        let child = s.state.tasks[1]
        let chat = s.state.chats[0]
        #expect(ChatFollowUpTarget.firstUnfinished(in: chat.id, state: s.state)?.id == child.id)
        #expect(ChatFollowUpTarget.active(in: chat.id, state: s.state) == nil)
        #expect(ChatFollowUpTarget(task: child, chat: chat, state: s.state,
            workspaceID: s.id, route: s.target.route) == nil)
        #expect(item.withdrawal(in: s.state, workspace: s.id)?.queuedTaskID == child.id)
        s.state.chatFollowUps[0].status = .started
        #expect(item.withdrawal(in: s.state, workspace: s.id) == nil)
        #expect(ChatFollowUpTarget.active(in: chat.id, state: s.state)?.id == child.id)
        #expect(ChatFollowUpTarget(task: child, chat: chat, state: s.state,
            workspaceID: s.id, route: s.target.route) != nil)
    }

    @Test func pendingDeliveryRequiresTheSameRequestAndPayloadAfterTheParentEnds() throws {
        var s = try Scenario()
        let text = "Keep the comparison read-only."
        let delivery = try ChatFollowUpDelivery(target: s.target, mode: .steer, text: text,
            device: s.device, chat: s.state.chats[0])
        #expect(delivery.matches(text, in: s.state.chats[0]))
        #expect(!delivery.matches("Next draft", in: s.state.chats[0]))
        #expect(!delivery.matches(text, in: Chat(title: "Other", role: .task)))
        s.receipt(for: s.target.request(UUID(), mode: .steer, text: text))
        s.state.tasks[0].status = .cancelled
        #expect(!delivery.confirmed(in: s.state))
        var tampered = s
        tampered.receipt(for: s.target.request(delivery.id, mode: .steer, text: "Something else"))
        #expect(!delivery.confirmed(in: tampered.state))
        s.receipt(for: s.target.request(delivery.id, mode: .steer, text: text))
        s.state.chatFollowUps[1].status = .unapplied
        #expect(delivery.confirmed(in: s.state))
        #expect(ChatFollowUpTarget.active(in: s.target.chatID, state: s.state) == nil)
    }

    @Test func withdrawalIsOnlyForTheSelectedUnstartedChild() throws {
        var s = try Scenario()
        let target = s.target
        let request = target.request(UUID(), mode: .queue, text: "Summarize")
        let first = s.receipt(for: request)
        let second = s.receipt(for: target.request(UUID(), mode: .queue, text: request.text))
        s.state.chatFollowUps.reverse()
        #expect(request.accepted(in: s.state, device: s.device))
        #expect(ChatFollowUpReceipts.pending(in: s.state, chatID: target.chatID) == [first, second])
        #expect(ChatFollowUpReceipts.pending(in: s.state, chatID: UUID()).isEmpty)
        #expect(first.withdrawal(in: s.state, workspace: nil) == nil)
        let withdrawal = try #require(first.withdrawal(in: s.state, workspace: s.id))
        #expect(withdrawal.id == first.id)
        #expect(withdrawal.queuedTaskID == first.queuedTaskID)
        #expect(withdrawal.queuedTaskID != target.taskID)
        s.state.tasks[1].status = .running
        #expect(first.withdrawal(in: s.state, workspace: s.id) == nil)
        #expect(ChatFollowUpReceipts.pending(in: s.state, chatID: target.chatID) == [second])
        s.state.chatFollowUps[0].status = .withdrawn
        #expect(second.withdrawal(in: s.state, workspace: s.id) == nil)
        #expect(ChatFollowUpReceipts.pending(in: s.state, chatID: target.chatID).isEmpty)
    }

    @Test func cloudReviewIsForOneTextRouteAndMode() throws {
        var s = try Scenario(cloud: true)
        let workspace = Workspace(preview: true)
        let session = try #require(ChatSession(workspace))
        let text = "Use the latest version."
        let target = s.target
        #expect(!target.route.kind.isLocal)
        #expect(ChatFollowUpReview(target: target, mode: .steer, text: "verification code: 123456", session: session) == nil)
        for mode in ChatFollowUpMode.allCases {
            let review = try #require(ChatFollowUpReview(target: target, mode: mode, text: text, session: session))
            #expect(review.recipient.contains(target.route.model))
            let approved = target.request(UUID(), mode: mode, text: text, review: review)
            #expect(approved.approveCloud)
            #expect(approved.cloudPreferenceRevision == s.state.settings.preferenceRevision)
            #expect(!target.request(UUID(), mode: mode, text: text).approveCloud)
            #expect(!target.request(UUID(), mode: mode.other, text: text, review: review).approveCloud)
            #expect(!target.request(UUID(), mode: mode, text: text + " Again.", review: review).approveCloud)
            var changed = s.state
            changed.settings.preferenceRevision += 1
            #expect(!target.current(in: changed, workspace: s.id))
            let next = try #require(ChatFollowUpTarget(task: changed.tasks[0], chat: changed.chats[0],
                state: changed, workspaceID: s.id, route: target.route))
            #expect(!next.request(UUID(), mode: mode, text: text, review: review).approveCloud)
            #expect(!review.consume(for: target, mode: mode, text: text, session: nil))
            #expect(review.consume(for: target, mode: mode, text: text, session: session))
            #expect(!review.consume(for: target, mode: mode, text: text, session: session))
        }
        s.state.cloudConnections?[0].credentialRevision = 125
        #expect(!target.current(in: s.state, workspace: s.id))
    }
}
