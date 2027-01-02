import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct FirstTitleBoundaryTests {
    @Test func creationDoesNotPublishAnAutomaticFirstLineBeforeAdmission() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let firstLine = "Unsaved message PJ84"
        let examples: [(Bool?, String, String)] = [
            (true, firstLine, "New Chat"), (true, "新建聊天", "新建聊天"),
            (false, firstLine, firstLine), (nil, firstLine, firstLine)
        ]
        for (automatic, proposed, expected) in examples {
            let id = UUID()
            let request = NewChat(title: proposed, role: .task, projectID: nil, areaID: nil, id: id,
                                  automaticallyTitle: automatic)
            let state = try await f.service.createChat(request, deviceID: f.peer)
            let chat = try #require(state.chats.first { $0.id == id })
            #expect(chat.title == expected && chat.messages.isEmpty)
            #expect((chat.awaitsAutomaticTitle == true) == (automatic == true))
        }
    }

    @Test(arguments: ["message", "selection", "attachment", "sensitive", "localSource", "archived",
                      "manual", "ordinary", "medical"])
    func onlyOrdinaryFirstTurnsCanDispatchTitle(_ mode: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let conversation = ContinuityConversation(fixture: f)
        let store = f.service.store
        let placeholder = mode == "manual" ? "User's chosen title" : "New Chat"
        try await store.update { state in
            state.app.chats = [Chat(title: placeholder, role: .task, projectID: f.project.id, areaID: f.chat.areaID,
                                    id: f.chat.id, awaitsAutomaticTitle: mode == "manual" ? nil : true)]
            if mode == "localSource" {
                let rule = ContextNote(scope: .project(f.project.id), type: .instruction, value: "Use heading LOCAL-U27.")
                try state.editMemory(.init(state.contextRevision ?? 0, .save(rule)), device: f.owner)
            }
            state.revise()
        }
        let start = await store.snapshot()
        var selection = TurnSelection(revision: try #require(start.contextRevision))
        selection.modelID = f.model.id
        selection.preferenceRevision = start.app.settings.preferenceRevision
        if mode == "message" { selection.messageOnly = true }
        if mode == "selection" { selection.selectedOnly = true }
        let mayTitle = mode == "ordinary" || mode == "medical"
        let text = switch mode {
        case "sensitive": "Discuss medical record YN56. Passport number: A1234567"
        case "medical": "Discuss medical record YN56."
        default: "Draft the announcement YN56."
        }
        let file = ChatFileAttachment(name: "brief.txt", text: "Notes NP16")
        let route = try #require(ChatModelRoute(f.model, in: start.app))
        let input = NewMessage(text: text, modelID: f.model.id, approveCloud: false, cloudPreferenceRevision: nil,
            computerObservation: nil, attachments: ["attachment","selection"].contains(mode) ? [file] : nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil,
            selection: ["message","selection"].contains(mode) ? selection : nil,
            expectedRoute: route)
        _ = try await f.service.message(in: f.chat.id, input: input, deviceID: f.peer)
        let claim = try #require(try await store.claimQueuedReply())
        let reply = try await conversation.plan(claim)
        if mode == "localSource" { try #require(try reply.input.reviewableText().contains("LOCAL-U27")) }
        try await conversation.complete(claim, reply, answer: "Delivered.")
        let completed = await store.snapshot()
        let first = try #require(completed.app.chats[0].messages.first)
        let title = ContextPlan(purpose: .title, input: ChatTitleGeneration.context(for: first), trace: .init())
        let policy = DispatchPolicy(claim: claim, model: f.model, plan: title, registry: conversation.registry)
        if mode == "archived" {
            // An initially valid title plan loses its source if the opening
            // disappears or another device archives the conversation.
            try policy.validate(completed)
            var missing = completed
            missing.app.chats[0].messages.removeAll { $0.id == claim.origin }
            #expect(ChatTitleGeneration.source(for: claim, in: missing) == nil)
            #expect(throws: ApprovalExpired.self) { try policy.validate(missing) }
            _ = try await f.service.archive(id: f.chat.id, report: nil, deviceID: f.owner)
            let archived = await store.snapshot()
            #expect(ChatTitleGeneration.source(for: claim, in: archived) == nil)
            #expect(throws: ApprovalExpired.self) { try policy.validate(archived) }
        } else if mayTitle { try policy.validate(completed) }
        else { #expect(throws: ApprovalExpired.self) { try policy.validate(completed) } }

        let gateway = ModelGateway(host: f.service.host, store: store, chatGPT: f.service.chatGPT,
                                   localModels: f.service.localModels, client: ModelClient())
        let titles = ReplyFollowUp(gateway: gateway, registry: conversation.registry)
        await titles.schedule(claim)
        if mayTitle {
            for _ in 0..<200 {
                if await store.snapshot().app.chats[0].awaitsAutomaticTitle != true { break }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        if mode != "archived" {
            // A later reply cannot grant naming authority over a withheld first turn.
            let later = try await conversation.reply("Draft a reminder.", file: mayTitle ? file : nil)
            await titles.schedule(later.claim)
            let last = try await conversation.reply("What is next?")
            await titles.schedule(last.claim)
        }
        await titles.stop()
        let end = await store.snapshot()
        let calls = end.context.calls.values.filter { $0.purpose == .title }
        if mayTitle {
            #expect(calls.count == 1 && calls.first?.taskID == claim.run.id)
            #expect(end.app.chats[0].title.contains("YN56"))
        } else {
            #expect(calls.isEmpty)
            #expect(end.app.chats[0].title == placeholder)
        }
    }
}
