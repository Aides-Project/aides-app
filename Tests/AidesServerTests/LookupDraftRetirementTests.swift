import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

struct LookupDraftRetirementTests {
    enum Scenario: CaseIterable, Sendable {
        case empty, directory, amendTwice, unconfirmed, unconfirmedAfterChange, read, queue
    }

    /// The peer sends its correction after the host reserves the first reply,
    /// before the generator emits text. Only the generator is substituted.
    @Test(arguments: Scenario.allCases)
    func retireOnlyAfterAnEmptyPlan(_ scenario: Scenario) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let library = try await ReviewTestLibrary(root: f.root, store: store)
        let model = try #require(await store.snapshot().app.models.first { $0.kind == .mlx && $0.canRun })
        let audit = ReadAudit(.init(workspace: f.service.host.directory))
        let registry = audit.registry
        let catalog = scenario == .directory || scenario == .read
        try await store.update { state in
            if catalog {
                try registry.install(LocalImport(at: ComponentTests.library), state: &state)
                let binding = ComponentBinding(area: try #require(f.project.areaID),
                    component: try #require(state.installed?.keys.first), kind: .connector, entry: "documents")
                try state.bind(binding)
                let bytes = Data("Obsidian samples".utf8)
                let doc = LibraryDocument(binding: binding.id, name: "Cedar.md", digest: LocalImport.digest(bytes), version: 1)
                try LocalImport.makeDirectory(registry.file(doc.id).deletingLastPathComponent())
                try bytes.write(to: registry.file(doc.id))
                state.documents = [doc]
            } else {
                // Make workspace search available without placing any of this
                // unrelated area's data in the caller's own context.
                let area = Area(name: "Travel", icon: .book, sortOrder: 1)
                state.app.areas.append(area)
                let note = ContextNote(scope: .area(area.id), value: "Obsidian samples")
                state.context.notes[note.id] = note
            }
        }
        let goal = catalog ? "Review the fixture" : "核对四位嘉宾的会议安排，起草四人邀请函。"
        let change = "Correction: invite seven guests instead."
        let message = NewMessage(text: goal, modelID: model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, requestID: UUID())
        _ = try await f.service.message(in: f.chat.id, input: message, deviceID: f.owner)
        let claim = try #require(try await store.claimQueuedReply())
        let plans = Mutex(0)
        let replies = Mutex(0)
        let changes = scenario == .amendTwice ? [change, "Now invite nine instead."] :
            [Scenario.empty, .directory, .unconfirmedAfterChange].contains(scenario) ? [change] : []
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
            exchangeLines: { _, _ in throw ModelExecutionError.unavailable },
            localGenerate: { request, _, _ in
                if Flagship.Frame.isLookup(request.context.applicationInstructions) {
                    let n = plans.withLock { $0 += 1; return $0 }
                    #expect(request.localDraft == nil)
                    #expect(request.context.userUpdates == Array(changes.prefix(n - 1)))
                    if scenario == .unconfirmed || (scenario == .unconfirmedAfterChange && n == 2) {
                        throw ModelExecutionError.outputLimit
                    }
                    let proposal = scenario == .read && n == 1
                        ? #"{"requests":[{"op":"search_resources","handle":"r1","query":"Obsidian"}]}"#
                        : #"{"action":"answer"}"#
                    return ModelOutput(text: proposal, inputTokens: 17, outputTokens: 3)
                }
                let n = replies.withLock { $0 += 1; return $0 }
                #expect(request.context.currentMessage.text == goal)
                #expect(request.context.userUpdates == Array(changes.prefix(n - 1)))
                #expect(request.context.blocks.contains { $0.text.contains("Obsidian") } == (scenario == .read))
                let replace = n <= changes.count
                if replace || (n == 1 && scenario == .queue) {
                    let receipt = try await f.sendFollowUp(to: claim, mode: replace ? .steer : .queue,
                                                          replace ? changes[n - 1] : change)
                    #expect((receipt.replacesDraft == true) == replace)
                    #expect((request.localDraft?.isSuperseded == true) == replace)
                    if replace && request.localDraft?.isSuperseded == true {
                        throw StoppedLocalDraft(inputTokens: 11, outputTokens: 2, reachedLimit: false)
                    }
                } else if n == 1 || scenario == .unconfirmedAfterChange {
                    #expect(request.localDraft == nil)
                } else {
                    #expect(n == changes.count + 1 && request.localDraft != nil)
                }
                return ModelOutput(text: n == 1 ? "Original." : "Revised.", inputTokens: 13, outputTokens: 5)
            })
        let gateway = ModelGateway(host: f.service.host, store: store, chatGPT: f.service.chatGPT,
                                   localModels: library.library, client: client)
        let status = await AgentRuntime(claim, gateway: gateway, notifications: f.service.jobs.notifications,
                                        registry: registry, useLoop: true).run()
        let state = await store.snapshot()
        try #require(status == .completed)
        let sent = state.context.calls.values.filter { $0.taskID == claim.run.id }
        #expect(sent.filter { $0.purpose == .lookup }.count == (scenario == .read ? 2 : changes.count + 1))
        #expect(sent.filter { $0.purpose == .reply }.count == changes.count + 1)
        #expect(audit.opened.count == (scenario == .read ? 1 : 0))
        #expect(state.agentReceipts(claim.run.id).isEmpty)
        if !changes.isEmpty && scenario != .unconfirmedAfterChange {
            #expect(sent.allSatisfy { $0.receivedAt != nil })
            let count = 2 * (changes.count + 1)
            let tokens = 17 * (changes.count + 1) + 11 * changes.count + 13
            #expect(state.context.traces[claim.run.id]?.calls == count)
            #expect(state.context.traces[claim.run.id]?.inputTokens == tokens)
            #expect(state.app.metrics.requests == count && state.app.metrics.outputTokens == 5 * changes.count + 8)
            #expect(state.app.chats.first { $0.id == f.chat.id }?.messages.last?.text == "Revised.")
        }
    }
}
