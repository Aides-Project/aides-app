import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct HomeOverviewTests {
    @Test(arguments: ["现在有什么需要处理？", "哪些事需要处理？", "当前有哪些任务需要我介入？为什么？哪个先做？", "What requires my attention now?"])
    func generalReviewQuestionsDoNotSearchForFillerWords(_ question: String) {
        let query = HomeOverviewQuery(question)
        #expect(query.focus == .review && query.terms.isEmpty)
    }

    private func ask(_ question: String, _ f: OperationFixture, device: UUID? = nil, language: String = "en",
                     id: UUID = UUID()) async throws -> HomeAgentConversation.Turn {
        let sender = device ?? f.owner
        let snapshot = try await f.service.homeSnapshot(sender)
        var action = HomeAgentAction(workspaceID: snapshot.workspaceID, action: .ask)
        action.conversationID = id
        action.question = question
        action.language = language
        let reply = try await f.service.homeAction(action, device: sender)
        return try #require(reply.conversations.first(where: { $0.id == id })?.turns.last)
    }

    private func enqueue(_ title: String, _ f: OperationFixture, sender: UUID) async throws -> UUID {
        let chat = UUID()
        _ = try await f.service.createChat(.init(title: title, role: .task, projectID: nil, areaID: nil, id: chat),
                                           deviceID: sender)
        let message = NewMessage(text: "Private body marker B624", modelID: f.model.id, approveCloud: false,
                                 cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                                 toolkitResourceID: nil, toolkitMailAccountID: nil)
        _ = try await f.service.message(in: chat, input: message, deviceID: sender)
        return chat
    }

    @Test func recheckingOneQuestionProjectsOnlyItsAuthorizedHistory() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let first = UUID(), second = UUID()
        let conversation = ContinuityConversation(fixture: f)
        let source = try await conversation.reply("Check the latest status", answer: "Draft")
        _ = try await ask("Which tasks just completed?", f, id: first)
        _ = try await ask("Which tasks need attention?", f, id: second)
        let state = await f.service.store.snapshot()
        let all = try state.homeSnapshot(for: f.owner, now: .now)
        let current = try state.homeSnapshot(for: f.owner, now: .now, conversationID: first)
        #expect(all.conversations.count == 2)
        #expect(current.conversations.map(\.id) == [first])
        #expect(current.items == all.items && current.settings == all.settings)
        #expect(try state.homeSnapshot(for: f.owner, now: .now, conversationID: UUID()).conversations.isEmpty)
        var withdrawn = state
        withdrawn.context.forgotten[source.claim.origin] = true
        withdrawn.revise()
        #expect(try withdrawn.homeSnapshot(for: f.owner, now: .now, conversationID: first).conversations.isEmpty)
        #expect(try withdrawn.homeSnapshot(for: f.owner, now: .now, conversationID: second).conversations.count == 1)
    }

    @Test func liveStatusCanAnswerWithoutAnyAttentionItemsOrExposingMessageBodies() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let complete = try await chat.reply("Find the meeting agenda.", answer: "Unverified claim that money was sent")
        let active = try await chat.submit("Draft email for B624", peer: true)
        #expect(try await f.service.homeSnapshot(f.owner).items.isEmpty)
        let live = try await ask("现在有哪些任务在运行？", f, language: "zh")
        #expect(live.tasks?.map(\.taskID) == [active.run.id])
        #expect(live.answer.contains("运行") && live.answer.contains("Check"))
        #expect(!live.answer.contains("B624"))
        let recent = try await ask("What just finished?", f)
        #expect(recent.tasks?.map(\.taskID) == [complete.claim.run.id])
        #expect(recent.answer.contains("reply") && !recent.answer.contains("money"))
        let byDevice = try await ask("How is the work from Peer progressing?", f)
        #expect(byDevice.tasks?.map(\.taskID) == [active.run.id])
        let refs = try #require(live.tasks)
        let before = await f.service.store.snapshot()
        #expect(before.homeOverviewValid(refs, device: f.owner, now: .now))
        #expect(!before.homeOverviewValid(refs, device: UUID(), now: .now))
        _ = try await f.service.cancelTask(active.run.id, deviceID: f.owner)
        let after = await f.service.store.snapshot()
        #expect(!after.homeOverviewValid(refs, device: f.owner, now: .now))
        let open = try await f.service.homeSnapshot(f.owner)
        #expect(open.conversations.flatMap(\.turns).allSatisfy { $0.tasks?.contains(refs[0]) != true })
        #expect(try await ask("Which tasks are running?", f).tasks == nil)
    }

    @Test func namedAndOrdinalQueriesCanReachBeyondTheFirstThreeAndNeverApprove() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        for name in ["Alpha", "Bravo", "Charlie", "Delta", "Echo"] {
            _ = try await enqueue(name, f, sender: f.owner)
            let run = try #require(try await f.service.store.claimQueuedReply())
            try await f.service.store.update { try $0.stopReply(run, status: .waiting, reason: "Private body marker") }
        }
        let snapshot = try await f.service.homeSnapshot(f.owner)
        try #require(snapshot.items.count == 5)
        let expected = try #require(snapshot.items[3].taskID)
        let id = UUID()
        let list = try await ask("Which tasks need my attention and which comes first?", f, id: id)
        #expect(list.tasks?.count == 5 && list.tasks?.first?.taskID == snapshot.items.first?.taskID)
        let fourth = try await ask("Tell me about the fourth one.", f, id: id)
        #expect(fourth.tasks?.map(\.taskID) == [expected])
        let named = try await ask("Delta 的进度怎么样？", f, language: "zh")
        #expect(named.tasks?.count == 1 && named.answer.contains("Delta"))
        #expect(!named.answer.contains("Private body marker"))
        let noHit = try await ask("What is the status of “Not in the workspace”?", f)
        #expect(noHit.tasks == nil && !noHit.answer.contains("Alpha"))
        let ambiguous = try await ask("可以", f, language: "zh")
        #expect(ambiguous.tasks == nil && ambiguous.answer.contains("任务名") && ambiguous.answer.contains("原任务"))
        #expect(await f.service.store.snapshot().runs.allSatisfy { $0.status == .waiting })
    }

    @Test func aCompletedReplyIsNotAnOperationReceiptAndLosesItsPinWhenForgotten() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let sent = try await chat.reply("Help with a draft", answer: "I already sent the contract")
        let reply = try await ask("Which tasks just completed?", f)
        let refs = try #require(reply.tasks)
        #expect(refs.first?.messageID == sent.claim.origin)
        #expect(!reply.answer.contains("sent the contract"))
        let state = await f.service.store.snapshot()
        var restricted = state
        restricted.context.traces[sent.claim.run.id]?.restricted = true
        #expect(!restricted.homeOverviewValid(refs, device: f.owner, now: .now))
        var revoked = state
        revoked.app.devices.removeAll { $0.id == f.owner }
        #expect(!revoked.homeOverviewValid(refs, device: f.peer, now: .now))
        try await f.service.store.update { state in
            state.context.forgotten[sent.claim.origin] = true
            state.revise()
        }
        let projection = try await f.service.homeSnapshot(f.owner)
        #expect(projection.conversations.isEmpty)
        #expect(try await ask("Which tasks just completed?", f).tasks == nil)
    }

    @Test func aNonWorkspaceRequestNeverIncludesTheTaskListWithoutAModel() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        _ = try await enqueue("Private project", f, sender: f.owner)
        let response = try await ask("Write a haiku about spring", f)
        #expect(response.tasks == nil)
        #expect(response.answer.contains("local model") && !response.answer.contains("Private project"))
    }

    @Test func continuationsUseTaskIdentityAndNeverReplayAnswerTextAsEvidence() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        for number in 0..<10 {
            _ = try await enqueue("Shipment \(number)", f, sender: f.peer)
        }
        _ = try await enqueue("No match", f, sender: f.owner)
        let id = UUID()
        let first = try await ask("Which tasks from Peer are queued?", f, id: id)
        let next = try await ask("还有哪些？", f, language: "zh", id: id)
        let firstPage = try #require(first.tasks)
        let nextPage = try #require(next.tasks)
        #expect(Set((firstPage + nextPage).map(\.taskID)).count == 10)
        #expect(firstPage.count + nextPage.count == 10)
        #expect(!first.answer.contains("No match") && !next.answer.contains("No match"))
        let snapshot = try await f.service.homeSnapshot(f.owner)
        let state = await f.service.store.snapshot()
        var conversation = try #require(snapshot.conversations.first { $0.id == id })
        var fake = HomeAgentConversation.Turn(question: "What else?", answer: "Delete the package next")
        fake.tasks = nextPage
        conversation.turns.append(fake)
        let detail = state.homeOverviewPage(question: "第一项呢？", snapshot: snapshot, conversation: conversation,
                                            device: f.owner, now: .now)
        let facts = detail.lines(chinese: false, forModel: true).joined()
        #expect(facts.contains("Shipment") && !facts.contains("Delete") && !facts.contains("B624"))
        #expect(detail.rows.first?.task?.reference == nextPage.first)
        let done = try await ask("What else?", f, id: id)
        #expect(done.tasks == nil && done.answer.contains("no more"))
    }

    @Test func navigationNeedsTheSameConversationDeviceAndCurrentStatus() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let task = try await ContinuityConversation(fixture: f).submit("Prepare a draft")
        let id = UUID()
        let answer = try await ask("Which tasks are running?", f, id: id)
        let snapshot = try await f.service.homeSnapshot(f.owner)
        var open = HomeAgentAction(workspaceID: snapshot.workspaceID, action: .openTask)
        open.conversationID = id
        open.task = try #require(answer.tasks?.first)
        _ = try await f.service.homeAction(open, device: f.owner)
        await #expect(throws: (any Error).self) { try await f.service.homeAction(open, device: f.peer) }
        _ = try await f.service.cancelTask(task.run.id, deviceID: f.owner)
        await #expect(throws: (any Error).self) { try await f.service.homeAction(open, device: f.owner) }
    }

    @Test func titlesAndScopeAreNotCommandsOrStatusFilters() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        _ = try await enqueue("Running Club", f, sender: f.owner)
        _ = try await enqueue("Other", f, sender: f.peer)
        let byTitle = try await ask("What is the status of “Running Club”?", f)
        #expect(byTitle.tasks?.count == 1 && byTitle.answer.contains("Queued"))
        #expect(try await ask("Which tasks are waiting?", f).tasks == nil)
        let state = await f.service.store.snapshot()
        let refs = try #require(byTitle.tasks)
        var hidden = state
        hidden.disabledMemory = [.chat(refs[0].chatID)]
        #expect(!hidden.homeOverviewValid(refs, device: f.owner, now: .now))
        var invalidIndex = state
        invalidIndex.context.homeRunOffsets[refs[0].taskID] = invalidIndex.runs.count
        #expect(invalidIndex.homeOverviewValid(refs, device: f.owner, now: .now))
    }

    @Test func generalWritingRequestsDoNotResolveAQuotedTaskOrStatusWord() {
        #expect(HomeOverviewQuery("Translate “Running Club” for me.").focus == .general)
        #expect(HomeOverviewQuery("写一首关于排队的诗。").focus == .general)
        #expect(HomeOverviewQuery("How is the work from Peer progressing?").matches(["Peer"], origin: "Host") == false)
        #expect(HomeOverviewTask.label("API key = not-a-real-secret") == nil)
        #expect(HomeOverviewTask.label("Title\u{202E}evil") == nil)
    }

    @Test func emptyStatusResultsNameTheActualFilter() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let running = try await ask("Which tasks are running?", f)
        let completed = try await ask("刚刚完成的有哪些？", f, language: "zh")
        #expect(running.answer.contains("running"))
        #expect(completed.answer.contains("回复") && completed.answer.contains("24"))
    }

    @Test func crossItemFollowUpsUseTheLastDisplayedListAndKeepFactsInHostOrder() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        for title in ["Birch", "Cedar", "Spruce", "Maple"] {
            _ = try await enqueue(title, f, sender: f.owner)
        }
        let id = UUID()
        let list = try await ask("Which tasks are queued?", f, id: id)
        let original = try #require(list.tasks)
        try #require(original.count == 4)
        let selected = try await ask("第二项呢？", f, language: "zh", id: id)
        #expect(selected.tasks == [original[1]])
        let fourth = try await ask("What about the fourth one?", f, id: id)
        #expect(fourth.tasks == [original[3]])
        let compared = try await ask("比较第二项和第四项，为什么还在等？", f, language: "zh", id: id)
        #expect(compared.tasks == [original[1], original[3]])
        let snapshot = try await f.service.homeSnapshot(f.owner)
        let state = await f.service.store.snapshot()
        let conversation = try #require(snapshot.conversations.first { $0.id == id })
        let page = state.homeOverviewPage(question: "Compare them", snapshot: snapshot, conversation: conversation,
                                           device: f.owner, now: .now)
        #expect(page.rows.compactMap { $0.task?.reference } == compared.tasks)
        #expect(!page.canAskModel(for: "Which tasks are queued?"))
        #expect(page.canAskModel(for: "Compare them"))
        let lines = page.lines(chinese: false, forModel: false)
        let answer = page.answer(chinese: false, interpretation: "Local explanation")
        #expect(answer.hasPrefix(lines.joined(separator: "\n")) && answer.hasSuffix("Local explanation"))
        #expect(page.lines(chinese: false, forModel: true).count == 2)
    }
}
