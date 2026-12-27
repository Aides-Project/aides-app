import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct HomeOverviewTests {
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
        #expect(ambiguous.answer.contains("选择"))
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
}
