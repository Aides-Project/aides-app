import AidesCore
@testable import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct CompactLocalReplyTests {
    @Test func onlyAnExplicitDecisionAfterAListMenuCanFinishWithoutReading() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed, claim) = try await RecordBindingTests().prepare(f, "Compare the cards.", ordinary: true)
        let store = f.service.store
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        var turn = seed
        guard case .request = try turn.prepareLookup(model: f.model) else {
            Issue.record("Expected the list menu")
            return
        }
        try #require(turn.offers.contains { $0.op == "read_operation" })
        #expect(!turn.declinedListLookup)
        do {
            _ = try await turn.evaluate(#"{"action":"answer","requests":[]}"#, latest: latest)
            Issue.record("Mixed answer and request accepted")
        } catch LookupFailure.invalidResponse {}
        #expect(!turn.declinedListLookup)
        let localOnly = ModelProfile(name: "Local", kind: .mlx, endpoint: "", model: "offline-test")
        let rejected = try turn.plan(.reply, model: localOnly)
        #expect(!rejected.input.applicationInstructions.contains("Host lookup record:"))
        var clipped = turn
        clipped.retainOffers([])
        let decision = try await clipped.evaluate(#"{"action":"answer"}"#, latest: latest)
        #expect(decision.answer && !clipped.declinedListLookup)
        let noMenu = try clipped.plan(.reply, model: localOnly)
        #expect(!noMenu.input.applicationInstructions.contains("Host lookup record:"))
        let result = try await turn.evaluate(#"{"action":"answer"}"#, latest: latest)
        #expect(result.answer && turn.declinedListLookup)
        let standard = try turn.plan(.reply, model: f.model)
        #expect(!standard.prefersDirectLocalResponse)
        let local = ModelProfile(name: "Local", kind: .mlx, endpoint: "", model: "offline-test")
        var answer = try turn.plan(.reply, model: local)
        #expect(answer.prefersDirectLocalResponse && !answer.includesCheckedList)
        #expect(answer.input.applicationInstructions.contains("Table reads were available. You chose to finish before reading them."))
        #expect(answer.input.applicationInstructions.contains("No table access decision was made."))
        #expect(answer.input.applicationInstructions.contains("Device location does not establish a permission denial."))
        #expect(!standard.input.applicationInstructions.contains("Host lookup record:"))
        #expect(!answer.input.applicationInstructions.contains("Host table record:"))
        #expect(answer.input.blocks.allSatisfy { $0.kind != .reference })
        answer.sideQuestionID = UUID()
        #expect(!answer.prefersDirectLocalResponse)
        #expect(await latest().agentReceipts(claim.run.id).isEmpty)
    }

    @Test(arguments: ["North", "Absent"])
    func listTemplateRequiresAFittedReceipt(_ title: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let binding = RecordBindingTests()
        let (seed, claim) = try await binding.prepare(f, "Check North and Absent.", ordinary: true)
        let store = f.service.store
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        var turn = seed
        let initial = try turn.plan(.reply, model: f.model)
        #expect(!initial.includesCheckedList && !initial.prefersDirectLocalResponse)
        guard case let .request(plan) = try turn.prepareLookup(model: f.model) else {
            Issue.record("Missing list proposal")
            return
        }
        #expect(!plan.prefersDirectLocalResponse)
        let handle = try #require(turn.offers.first { $0.op == "read_operation" }?.handle)
        let arguments = #"{"limit":1,"filter":{"title":"\#(title)"}}"#
        _ = try await turn.evaluate(binding.read(handle, arguments, column: "note"), latest: latest)
        var restored = seed
        let checkpoint = try turn.evidence()
        try await restored.restore(checkpoint, latest: latest)
        for var current in [turn, restored] {
            var final = try current.plan(.reply, model: f.model)
            let block = try #require(final.input.blocks.first { $0.kind == .reference })
            let result = try ComponentJSONDocument.decode(Data(block.text.utf8), path: "test")
            #expect(result["total"]?.intValue == (title == "Absent" ? 0 : 1))
            #expect(final.includesCheckedList && final.prefersDirectLocalResponse)
            #expect(!final.input.applicationInstructions.contains("Host lookup record:"))
            // Refit both a live and a recovered receipt for a local model.
            // The notice and display options must leave the source intact.
            let local = ModelProfile(name: "Local", kind: .mlx, endpoint: "", model: "offline-test")
            var delivered = try current.plan(.reply, model: local)
            let offer = try #require(delivered.presentationOffer)
            #expect(offer.sources == [block.citation])
            #expect(offer.kinds.contains("table") && offer.kinds.contains("chart"))
            #expect(delivered.input.applicationInstructions.contains("Host table record:"))
            #expect(delivered.input.applicationInstructions.contains("No assistants were dispatched."))
            #expect(delivered.input.applicationInstructions.contains("workspace host's table tools"))
            #expect(delivered.input.applicationInstructions.contains("Attribute values to their tables."))
            #expect(delivered.input.applicationInstructions.contains(offer.header))
            #expect(delivered.input.blocks.first { $0.kind == .reference }?.text == block.text)
            let data = #"{"status":"open"}"#
            #expect(PresentationProposal.parse(data, offer: offer).text == data)
            let payload = #"{"summary":"Checked","blocks":[{"kind":"markdown","text":"Checked"}]}"#
            #expect(PresentationProposal.parse(payload, offer: offer).blocks.isEmpty)
            #expect(PresentationProposal.parse(offer.header + "\n" + payload, offer: offer).blocks.count == 1)
            let dropped = try delivered.trimOptional()
            #expect(dropped && delivered.includesCheckedList && delivered.presentationOffer == nil)
            #expect(!delivered.input.applicationInstructions.contains("Host table record:"))
            #expect(delivered.input.blocks.first { $0.kind == .reference }?.text == block.text)
            final.sideQuestionID = UUID()
            #expect(!final.prefersDirectLocalResponse)
            final.sideQuestionID = nil
            let point = try #require(final.checkedListResults.first)
            final.checkedListResults = [.init(point.location, block.text + " ")]
            #expect(!final.includesCheckedList && !final.prefersDirectLocalResponse)
            final.selectPresentation(for: local)
            #expect(!final.input.applicationInstructions.contains("Host table record:"))
        }
        #expect(await latest().agentReceipts(claim.run.id).count == 1)
    }

    @Test func noPromptShapeOrThreadLengthForcesTheTemplate() {
        for ask in ["Reply only with OK.", "写一份五月三日的邀请函。", "Compute 41 × 31.", "如果船班晚点呢？"] {
            for count in [0, 2, 4] {
                let history = (0..<count).map {
                    ModelMessage(role: $0.isMultiple(of: 2) ? .user : .assistant, text: "Short message.")
                }
                let input = ModelContext(applicationInstructions: "Test", history: history,
                    currentMessage: .init(role: .user, text: ask))
                for purpose in [ContextPurpose.reply, .lookup] {
                    var plan = ContextPlan(purpose: purpose, input: input, trace: .init())
                    #expect(!plan.prefersDirectLocalResponse)
                    plan.verifiedReport = true
                    #expect(plan.prefersDirectLocalResponse == (purpose == .reply))
                    plan.unresolved = 1
                    #expect(!plan.prefersDirectLocalResponse)
                }
            }
        }
    }

    @Test(arguments: [OperationReviewerModel.qwen4B, .qwen9B], [
        "用两句话给晨练小组写一封感谢信。",
        "署名小涟，写一条通知，请大家于7月16日下午在展台集合。",
        "Draft a welcome note for 15 November at booth G24.",
        "Write an invitation for June 7 at 12:10, room 136.",
        "Draft a welcome note. On 23 August meet at scanner R27.",
        "请写一份通知，5月9日在北侧4号储物柜见面。",
        "Write a short reminder to meet at pier 18 on May 30 at 12:10."
    ])
    func shortTextThroughTheHost(_ variant: OperationReviewerModel, _ text: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let library = try await ReviewTestLibrary(root: f.root, store: store)
        let model = try #require(await store.snapshot().app.models.first { $0.model == variant.rawValue && $0.canRun })
        let send = NewMessage(text: text, modelID: model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, requestID: UUID())
        _ = try await f.service.message(in: f.chat.id, input: send, deviceID: f.peer)
        let claim = try #require(try await store.claimQueuedReply())
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
            exchangeLines: { _, _ in throw ModelExecutionError.unavailable },
            localGenerate: { request, _, emit in
                #expect(request.context.currentMessage.text == text)
                #expect(!request.prefersDirectLocalResponse)
                #expect(!request.greedyLocalDecoding && !request.requiresCompleteOutput)
                #expect(request.maxOutputTokens == 2048 && request.recordsLocalFailureUsage)
                await emit("Thanks for joining.")
                return ModelOutput(text: "Thanks for joining.", inputTokens: 242, outputTokens: 5)
            })
        let gateway = ModelGateway(host: f.service.host, store: store, chatGPT: f.service.chatGPT,
                                   localModels: library.library, client: client)
        let runtime = AgentRuntime(claim, gateway: gateway, notifications: f.service.jobs.notifications,
            registry: .init(workspace: f.service.host.directory), useLoop: true)
        #expect(await Task { await runtime.run() }.value == .completed)
        let state = await store.snapshot()
        let calls = state.context.calls.values.filter { $0.taskID == claim.run.id && $0.dispatchedAt != nil }
        #expect(calls.count == 1 && calls.first?.purpose == .reply)
    }
}
