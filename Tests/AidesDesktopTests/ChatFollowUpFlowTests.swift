import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct ChatFollowUpFlowTests {
    private let origin = Message("Read both reports", role: .user)
    private let task = UUID()
    private let attempt = UUID()
    private let workspace = UUID()
    private let chatID = UUID()

    private func entry(_ sequence: Int, status: ChatFollowUpStatus = .applied) -> ChatFollowUp {
        ChatFollowUp(id: UUID(), chatID: chatID, taskID: task, originMessageID: origin.id,
                     attemptID: attempt, mode: .steer, text: "Q\(sequence)", sequence: sequence,
                     status: status, queuedTaskID: nil)
    }

    private func fixture() -> (Chat, AppState) {
        var chat = Chat(title:"Reports", role:.task, id:chatID)
        chat.messages = [origin]
        var state = AppState()
        state.supportsChatFollowUps = true
        var run = RunSummary(title:"Reply", chatID:chatID, id:task, inputMessageID:origin.id)
        run.status = .running
        run.followUpAttemptID = attempt
        state.tasks = [run]
        return (chat, state)
    }

    @Test func steeringIsOrderedWithinTheParentAndSurvivesReplayWithoutDuplicateReplies() throws {
        var (chat, state) = fixture()
        var first = entry(1)
        first.answer = "Report A passed."
        first.continued = true
        var next = entry(3,status:.received)
        next.answer = "Not yet confirmed"
        state.chatFollowUps = [next, first, first]
        let live = ChatFollowUpFlow(chat:chat,state:state)
        let entries = try #require(live.byOrigin[origin.id])
        #expect(entries.map(\.text) == ["Q1","Q3"])
        #expect(entries.first?.answer == first.answer && entries.first?.continued == true)
        #expect(entries.last?.answer == nil)
        let preview = ReplyPreview(id:task, attemptID:UUID(), chatID:chatID, originMessageID:origin.id,
                                   text:"temporary", ownerAttemptID:attempt, streamGeneration:2)
        #expect(ChatReplyRows.inserting(preview, in:live.visibleMessages(in:chat.messages)).map(\.id) == [origin.id,task])

        chat.messages.append(Message("Delivery",role:.assistant,id:task))
        state.tasks[0].status = .completed
        next.status = .applied
        next.answer = "Delivery"
        state.chatFollowUps = [first,next]
        let restored = ChatFollowUpFlow(chat:chat,state:state)
        let final = try #require(restored.byOrigin[origin.id])
        #expect(final.map(\.id) == entries.map(\.id))
        #expect(final.compactMap(\.answer) == ["Report A passed."])
        #expect(ChatReplyRows.inserting(preview, in:restored.visibleMessages(in:chat.messages)).map(\.text) ==
                ["Read both reports","Delivery"])
    }

    @Test func foreignOrAmbiguousSnapshotsNeverBorrowAnotherParentsOutput() {
        var (chat, state) = fixture()
        let original = entry(1)
        var wrong = entry(2)
        wrong.progress = TaskProgress(workspaceID:workspace, taskID:task, chatID:chatID, originMessageID:UUID(),
                                      attemptID:attempt, sequence:2, status:.running, phase:.verified,
                                      verified:1, missing:0, date:.now)
        state.chatFollowUps = [original,entry(1),wrong]
        let scoped = ChatFollowUpFlow(chat:chat,state:state,workspaceID:workspace)
        #expect(scoped.byOrigin[origin.id]?.map(\.id) == [wrong.id])
        #expect(scoped.byOrigin[origin.id]?.first?.progress == nil)
        state.supportsChatFollowUps = false
        #expect(ChatFollowUpFlow(chat:chat,state:state).byOrigin.isEmpty)
        state.supportsChatFollowUps = true
        chat.messages = [Message("other",role:.user)]
        #expect(ChatFollowUpFlow(chat:chat,state:state).byOrigin.isEmpty)
        chat.messages = [origin]
        state.tasks = [RunSummary(title:"other",chatID:UUID(),id:task,inputMessageID:origin.id)]
        #expect(ChatFollowUpFlow(chat:chat,state:state).byOrigin.isEmpty)
    }

    @Test @MainActor func rejectedSideAnswerDoesNotMarkTheWholeMessageUnused() throws {
        var (chat,state) = fixture()
        var request = ChatFollowUp(id:UUID(),chatID:chatID,taskID:task,originMessageID:origin.id,
                                   attemptID:attempt,mode:.steer,text:"插问：一打是多少？继续用中文。",
                                   sequence:1,status:.unapplied,queuedTaskID:nil)
        request.progress = TaskProgress(workspaceID:workspace,taskID:task,chatID:chatID,originMessageID:origin.id,
                                        attemptID:attempt,sequence:1,status:.running,phase:.started,
                                        verified:0,missing:0,date:.now)
        request.continued = true
        state.chatFollowUps = [request]
        state.tasks[0].status = .completed
        chat.messages.append(Message("两份报告均已核对。",role:.assistant,id:task))
        state.chats = [chat]
        let restored = try JSONDecoder().decode(AppState.self,from:JSONEncoder().encode(state))
        let display = ChatFollowUpFlow(chat:chat,state:restored,workspaceID:workspace)
        let receipt = try #require(display.byOrigin[origin.id]?.first)
        #expect(receipt.text == request.text && receipt.answer == nil)
        #expect(receipt.status == .unapplied && receipt.continued == true)
        #expect(ChatFollowUpSegments.status(receipt) ==
                ccText("No verified answer to the side question","插问没有可核验的答复"))
        request.continued = false
        state.chatFollowUps = [request]
        let waiting = ChatFollowUpFlow(chat:chat,state:state,workspaceID:workspace)
        let sideOnly = try #require(waiting.byOrigin[origin.id]?.first)
        #expect(sideOnly.continued != true && sideOnly.answer == nil)
        #expect(ChatFollowUpSegments.status(sideOnly) == ChatFollowUpSegments.status(receipt))
        var answered = request
        answered.status = .applied
        answered.answer = "12"
        state.chatFollowUps = [answered]
        let separate = ChatFollowUpFlow(chat:chat,state:state,workspaceID:workspace)
        let intermediate = try #require(separate.byOrigin[origin.id]?.first)
        #expect(intermediate.answer == "12" && intermediate.continued == false)
        #expect(ChatFollowUpSegments.status(intermediate) == ccText("Side question answered","插问已答复"))
        #expect(display.visibleMessages(in:chat.messages).map(\.text) == [origin.text,"两份报告均已核对。"])
        request.continued = nil
        state.chatFollowUps = [request]
        let ordinary = ChatFollowUpFlow(chat:chat,state:state,workspaceID:workspace)
        let unaccepted = try #require(ordinary.byOrigin[origin.id]?.first)
        #expect(unaccepted.continued == nil)
        #expect(ChatFollowUpSegments.status(unaccepted) != ChatFollowUpSegments.status(receipt))
    }

    @Test func repeatedProgressIsCompactAndADifferentWorkspaceCannotSupplyAnAnswer() throws {
        let (chat, initial) = fixture()
        var state = initial
        var first = entry(1)
        var second = entry(2)
        let event = TaskProgress(workspaceID:workspace,taskID:task,chatID:chatID,originMessageID:origin.id,
                                 attemptID:attempt,sequence:4,status:.running,phase:.verified,
                                 verified:1,missing:0,date:.now)
        first.progress = event
        second.progress = event
        second.answer = "One item verified."
        state.chatFollowUps = [second,first]
        let same = ChatFollowUpFlow(chat:chat,state:state,workspaceID:workspace)
        let entries = try #require(same.byOrigin[origin.id])
        #expect(entries.compactMap(\.progress) == [event])
        #expect(entries.last?.answer == second.answer)
        let other = ChatFollowUpFlow(chat:chat,state:state,workspaceID:UUID())
        let filtered = try #require(other.byOrigin[origin.id])
        #expect(filtered.compactMap(\.progress).isEmpty)
        #expect(filtered.compactMap(\.answer).isEmpty)
    }

    @Test func resumedQueueMayReportTheHandoffBeforeTheNewAttemptClaimsIt() throws {
        let (chat,initial) = fixture()
        var state = initial
        var receipt = entry(1)
        receipt.answer = "Queued when you asked."
        let cases: [(WorkStatus,TaskPhase,UUID?,Bool)] = [
            (WorkStatus.queued,TaskPhase.resumed,nil,true),
            (.queued,.started,nil,false),
            (.running,.resumed,nil,false),
            (.queued,.resumed,UUID(),false)
        ]
        for (status,phase,owner,accepted) in cases {
            receipt.progress = TaskProgress(workspaceID:workspace,taskID:task,chatID:chatID,originMessageID:origin.id,
                                            attemptID:owner,sequence:6,status:status,phase:phase,
                                            verified:0,missing:0,date:.now)
            state.chatFollowUps = [receipt]
            let flow = ChatFollowUpFlow(chat:chat,state:state,workspaceID:workspace)
            let result = try #require(flow.byOrigin[origin.id]?.first)
            #expect((result.answer != nil) == accepted)
            #expect((result.progress != nil) == accepted)
        }
    }

    @Test func queueLivesOnlyAboveTheComposerUntilActivatedThenAppearsOnce() {
        var (chat, state) = fixture()
        let message = Message("Summarize the result",role:.user)
        let child = UUID()
        chat.messages.append(message)
        state.tasks.append(RunSummary(title:"Queued",chatID:chatID,id:child,inputMessageID:message.id))
        var queued = ChatFollowUp(id:message.id,chatID:chatID,taskID:task,originMessageID:origin.id,attemptID:attempt,
                                  mode:.queue,text:message.text,sequence:1,status:.queued,queuedTaskID:child)
        for status in [ChatFollowUpStatus.queued,.withdrawn,.started] {
            queued.status = status
            state.chatFollowUps = [queued,queued]
            let flow = ChatFollowUpFlow(chat:chat,state:state)
            #expect(flow.byOrigin.isEmpty)
            #expect(flow.visibleMessages(in:chat.messages).map(\.id) ==
                    (status == .started ? [origin.id,message.id] : [origin.id]))
        }
    }

    @Test func verifiedProgressAnswerSurvivesWaitingAndReconnectionWithoutSuggestingResume() throws {
        let (chat,initial) = fixture()
        var state = initial
        state.tasks[0].status = .waiting
        var question = entry(1,status:.received)
        question.progress = TaskProgress(workspaceID:workspace,taskID:task,chatID:chatID,originMessageID:origin.id,
                                         attemptID:attempt,sequence:7,status:.waiting,phase:.waiting,
                                         verified:1,missing:0,date:.now)
        question.answer = "Waiting for approval."
        question.continued = true
        state.chatFollowUps = [question]
        let restored = try JSONDecoder().decode(AppState.self,from:JSONEncoder().encode(state))
        let snapshot = ChatFollowUpFlow(chat:chat,state:restored,workspaceID:workspace)
        let shown = try #require(snapshot.byOrigin[origin.id]?.first)
        #expect(shown.status == .received)
        #expect(shown.answer == question.answer)
        #expect(shown.continued == nil)
        let foreign = ChatFollowUpFlow(chat:chat,state:restored,workspaceID:UUID())
        #expect(foreign.byOrigin[origin.id]?.first?.answer == nil)
    }

    @Test @MainActor func waitingHistoryDoesNotAssumeAnInterruptionOrHideSpecificWarnings() {
        for reason: ProgressReason? in [nil,.interrupted,.approvalChanged,.invalidCheckpoint] {
            let event = TaskProgress(workspaceID:workspace,taskID:task,chatID:chatID,originMessageID:origin.id,
                                     attemptID:attempt,sequence:7,status:.waiting,phase:.waiting,
                                     verified:0,missing:0,reason:reason,date:.now)
            let title = ChatFollowUpSegments.historicalTitle(for:event)
            if reason == nil || reason == .interrupted {
                #expect(title == ccText("Task was waiting","当时正在等待处理"))
            } else {
                #expect(title == L10n.text(event.headline))
            }
        }
    }

    @Test func sameGenerationCannotRegressOrReplaceAlreadyStreamedContent() {
        let (_, state) = fixture()
        let stream = UUID()
        var drafts = ReplyDrafts()
        func preview(_ text:String, _ generation:Int = 1) -> ReplyPreview {
            ReplyPreview(id:task,attemptID:stream,chatID:chatID,originMessageID:origin.id,text:text,
                         ownerAttemptID:attempt,streamGeneration:generation)
        }
        drafts.receive(preview("First paragraph"))
        drafts.receive(preview("First"))
        drafts.receive(preview("Other, longer, but unrelated"))
        #expect(drafts.preview(for:chatID,in:state,progress:nil)?.text == "First paragraph")
        drafts.receive(preview("First paragraph\n\nTwo"))
        #expect(drafts.preview(for:chatID,in:state,progress:nil)?.text == "First paragraph\n\nTwo")
        drafts.receive(preview("",2))
        drafts.receive(preview("First paragraph\n\nTwo",1))
        #expect(drafts.preview(for:chatID,in:state,progress:nil) == nil)
    }

    @Test func waitingQueueHasNoRunningOrDetachedProgressWhenItsParentFinishes() {
        var (chat, state) = fixture()
        let waiting = Message("Check again",role:.user)
        let child = UUID()
        state.tasks[0].status = .completed
        chat.messages += [Message("Finished",role:.assistant,id:task),waiting]
        var next = RunSummary(title:"Queued",chatID:chatID,id:child,inputMessageID:waiting.id)
        next.status = .queued
        state.tasks.append(next)
        state.chatFollowUps = [ChatFollowUp(id:waiting.id,chatID:chatID,taskID:task,originMessageID:origin.id,
                                           attemptID:attempt,mode:.queue,text:waiting.text,sequence:1,
                                           status:.queued,queuedTaskID:child)]
        let snapshot = ChatFollowUpFlow(chat:chat,state:state)
        #expect(snapshot.visibleMessages(in:chat.messages).last?.id == task)
        let tasks = snapshot.visibleTasks(in:state.tasks)
        for ledger in [nil,[:],[child:waiting.id]] as [[UUID:UUID]?] {
            let rows = ChatReplyRows(chat:chat,tasks:tasks,origins:ledger)
            #expect(rows.byOrigin[waiting.id] == nil)
            #expect(!rows.hasDetachedPending)
        }
    }

    @Test @MainActor func firstReceiptOfNextTurnNotifiesEvenAfterSeveralEarlierReceipts() {
        var (chat,state) = fixture()
        let past = Message(origin.text,role:.user)
        let oldTask = UUID()
        chat.messages.insert(contentsOf:[past,Message("Earlier delivery",role:.assistant,id:oldTask)],at:0)
        var done = RunSummary(title:"Earlier",chatID:chatID,id:oldTask,inputMessageID:past.id)
        done.status = .completed
        state.tasks.insert(done,at:0)
        let request = entry(1,status:.received)
        state.chatFollowUps = (1...2).map { ordinal in
            ChatFollowUp(id:UUID(),chatID:chatID,taskID:oldTask,originMessageID:past.id,
                         attemptID:attempt,mode:.steer,text:request.text,sequence:ordinal,
                         status:.applied,queuedTaskID:nil)
        }
        func tail() -> ChatReplyTail {
            ChatReplyTail(chat.messages.last,followUps:ChatFollowUpFlow(chat:chat,state:state).tail)
        }
        let prior = tail()
        state.chatFollowUps.append(request)
        let first = tail()
        #expect(first.id == prior.id && first.text == prior.text)
        #expect(first.hasUpdate(since:prior))
        state.chatFollowUps.reverse()
        #expect(!tail().hasUpdate(since:first))
        state.chatFollowUps.removeAll { $0.id == request.id }
        #expect(!tail().hasUpdate(since:first))
    }

    @Test func restoredAttemptNeverShowsItsPredecessorsPreviewWithoutAJournal() {
        let (_, state) = fixture()
        var drafts = ReplyDrafts()
        drafts.receive(ReplyPreview(id:task,attemptID:UUID(),chatID:chatID,originMessageID:origin.id,
                                    text:"From another attempt",ownerAttemptID:UUID(),streamGeneration:1))
        #expect(drafts.preview(for:chatID,in:state,progress:nil) == nil)
    }

    @Test @MainActor func updatesBelowAreDrivenByReceiptMilestonesEvenWithoutANewMessage() {
        var (chat, state) = fixture()
        let before = ChatReplyTail(origin)
        var request = entry(1,status:.received)
        func tail() -> ChatReplyTail {
            let snapshot = ChatFollowUpFlow(chat:chat,state:state)
            return ChatReplyTail(chat.messages.last,followUps:snapshot.tail)
        }
        state.chatFollowUps = [request]
        let received = tail()
        #expect(received.hasUpdate(since:before))
        state.chatFollowUps = [request,request]
        #expect(!tail().hasUpdate(since:received))
        request.status = .applied
        state.chatFollowUps = [request]
        let applied = tail()
        #expect(applied.hasUpdate(since:received))
        request.answer = "First report verified."
        state.chatFollowUps = [request]
        let interim = tail()
        #expect(interim.hasUpdate(since:applied))
        chat.messages.append(Message("Both reports verified.",role:.assistant,id:task))
        let completed = tail()
        #expect(completed.hasUpdate(since:interim))
        #expect(!ChatReplyTail(nil).hasUpdate(since:completed))
    }
}
