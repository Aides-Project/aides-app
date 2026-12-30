import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct ProjectEditInquiryTests {
    @Test func questionsDoNotCreateReceipts() async throws {
        try await checkOrdinaryProjectRequests(["刚才改了哪些文件？", "请问，上一轮你修改了哪些文件", "刚才哪些文件被修改了？"])
        try await checkOrdinaryProjectRequests(["Which files did you just change?", "What files were modified in the previous turn?",
                     "Show me which files have you edited."])
        try await checkOrdinaryProjectRequests(["Which files should I change?", "刚才改了哪些文件？再修改 README.md",
                     "Translate 'Which files did you just change?'", "修改哪些文件比较好？"])
    }

    static func ask(_ f: OperationFixture, text: String, chat: UUID? = nil,
                    messageOnly: Bool = false) async throws -> Run {
        // Replay the same historical receipt under two explicitly different
        // source ceilings. An ordinary nil selection is not an exclusion.
        let draft = await f.service.store.snapshot()
        let route = try #require(ChatModelRoute(f.model, in: draft.app))
        var selection = TurnSelection(revision: draft.contextRevision ?? 0)
        selection.modelID = f.model.id
        selection.lookup = !messageOnly
        if messageOnly {
            selection.messageOnly = true
            selection.preferenceRevision = draft.app.settings.preferenceRevision
        }
        let input = NewMessage(text: text, modelID: f.model.id, approveCloud: false,
                               cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                               toolkitResourceID: nil, toolkitMailAccountID: nil,
                               selection: selection, expectedRoute: route, requestID: UUID())
        _ = try await ChatProjection.$projectEditEnabled.withValue(true) {
            try await f.service.message(in: chat ?? f.chat.id, input: input, deviceID: f.owner)
        }
        let store = f.service.store
        let claim = try #require(try await store.claimQueuedReply())
        try await f.restoreHistoricalInquiry(claim)
        let state = await store.snapshot()
        let run = try #require(state.runs.last)
        #expect(run.editSeal == nil && run.operationSeal == nil)
        #expect(run.editInquiry != nil)
        let basis = try #require(state.context.requests[run.id]?.basis)
        #expect(basis.blocksDiscovery == messageOnly)
        #expect(state.hasRecordedEditInquiry(run) == !messageOnly)
        if messageOnly {
            #expect(!basis.defaultTools && basis.workspaceRead == nil && basis.operationGrants == nil)
        }
        #expect(state.context.traces[run.id]?.calls == 0)
        #expect(state.context.traces[run.id]?.restricted == true)
        #expect(!state.context.calls.values.contains { $0.taskID == run.id })
        return run
    }

    @Test func selectedMaterialCannotBeReplacedByAPreviousEditReceipt() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let tool = try await ProjectEditToolGatewayTests.Tool(f, directive: .files(.create, ["private.md"]))
        _ = try await tool.execute([tool.edit("private.md", "private test body", new: true)])
        _ = try await f.service.cancelTask(tool.claim.run.id, deviceID: f.owner)
        let store = f.service.store
        for explicit in [true, false] {
            var selection = TurnSelection(revision: await store.snapshot().contextRevision ?? 0)
            selection.modelID = f.model.id
            selection.selectedOnly = true
            let input = NewMessage(text: explicit ? "Which files were changed?" : "只看附件，修改了哪些文件？",
                modelID:f.model.id, approveCloud:false, cloudPreferenceRevision:nil, computerObservation:nil,
                attachments:[.init(name:"diff.txt", text:"changed file B.swift")], toolkitResourceID:nil,
                toolkitMailAccountID:nil, selection:explicit ? selection : nil, requestID:UUID())
            _ = try await ChatProjection.$projectEditEnabled.withValue(true) {
                try await f.service.message(in:f.chat.id, input:input, deviceID:f.owner)
            }
            let claim = try #require(try await store.claimQueuedReply())
            let state = await store.snapshot()
            #expect(state.context.requests[claim.run.id]?.selection?.selectedOnly == (explicit ? true : nil))
            #expect(!state.hasRecordedEditInquiry(claim.run))
            let gateway = ModelGateway(host:f.service.host, store:store, chatGPT:f.service.chatGPT,
                localModels:f.service.localModels, client:ModelClient())
            let status = await AgentRuntime(claim, gateway:gateway, notifications:ReplyNotifications(),
                registry:.init(workspace:f.service.host.directory), useLoop:true).run()
            try #require(status == .completed)
            let next = await store.snapshot()
            #expect(next.runs.last?.editInquiry == nil)
            #expect(next.context.traces[claim.run.id]?.calls == 1)
            #expect(next.context.traces[claim.run.id]?.attachmentLabels?.first?.contains("diff.txt") == true)
            #expect(next.app.chats.first { $0.id == f.chat.id }?.messages.last?.text.contains("private.md") == false)
        }
        let inquiry = try await Self.ask(f,text:"Which files were changed?")
        #expect(inquiry.projectEditHistory == tool.claim.run.id)
    }

    @Test func sameNameNeverSelectsAnotherConversation() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let tool = try await ProjectEditToolGatewayTests.Tool(f, directive: .files(.create, ["private.md"]))
        _ = try await tool.execute([tool.edit("private.md", "private text", new: true)])
        _ = try await f.service.cancelTask(tool.claim.run.id, deviceID: f.owner)
        let other = Chat(title: f.chat.title, role: .task, projectID: f.project.id, areaID: f.project.areaID)
        try await f.service.store.update {
            $0.app.chats.append(other)
            $0.revise()
        }
        let empty = try await Self.ask(f, text: "Which files did you just change?", chat: other.id)
        #expect(empty.projectEditHistory == nil)
        let query = try await Self.ask(f, text: "刚才改了哪些文件？")
        #expect(query.projectEditHistory == tool.claim.run.id)
        let summary = try AppJSON.encoder().encode(query.summary())
        #expect(try AppJSON.decoder().decode(RunSummary.self, from: summary).projectEditHistory == tool.claim.run.id)
        let state = await f.service.store.snapshot()
        let answer = try #require(state.app.chats.first?.messages.first { $0.id == query.id })
        #expect(!answer.text.contains("private"))
        #expect(state.app.metrics.requests == 0)
        #expect(try String(contentsOf: f.folder.appending(path: "private.md"), encoding: .utf8) == "private text")
    }
}
