import AidesCore
@testable import AidesExecution
import Foundation
import Testing
@testable import AidesServer

extension AgentScaleTests {
    enum LookupOpportunity: CaseIterable, Sendable {
        case forbidden, count, missingGuide, missingChoice, priorChoice, load, appendix, search

        var question: String {
            switch self {
            case .forbidden: "Can you explain the available operations? Please do not run them."
            case .count: "查看 Catalog 0 的前几笔。"
            case .missingGuide: "Follow the inspection guide to check Catalog 0. Ask if it is missing."
            case .missingChoice, .priorChoice: "Check Catalog 0 using the agreed limit."
            case .load, .appendix: "Use the Reading guide to check Catalog 0."
            case .search: "Do you remember the earlier packing decision?"
            }
        }
    }

    @Test(arguments: LookupOpportunity.allCases)
    func onlyStopDispatch(_ scenario: LookupOpportunity) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let store = f.service.store
        var selection: TurnSelection?
        if scenario == .search {
            let note = ContextNote(scope: .chat(f.chat.id), type: .fact, topic: "Packing", value: "Wrap individually.")
            try await store.update { state in
                try state.editMemory(.init(state.contextRevision ?? 0, .save(note)), device: f.owner)
            }
        } else {
            let guide = scenario == .load || scenario == .appendix ? "Check a sample of one row." : nil
            try await install(1, enabled: 1, perPackage: 1, on: f, guidance: guide, paged: true)
            if scenario == .appendix {
                let state = await store.snapshot()
                var chosen = TurnSelection(revision: state.contextRevision ?? 0)
                chosen.modelID = f.model.id
                chosen.skill = try #require(state.bindings?.first { $0.kind == .skill }?.id)
                selection = chosen
            }
            if scenario == .priorChoice || scenario == .missingChoice {
                let once = scenario == .missingChoice ? ChatFileAttachment(name: "once.txt", text: "Do not replay.") : nil
                try await chat.reply("Correction: only inspect two rows of Catalog 0.", file: once, answer: "Okay.")
            }
        }
        let claim = try await chat.submit(scenario.question, peer: true, selection: selection)
        let state = await store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        var probe = try await TurnSession(pin, latest: fixedState(state), work: claim.run, model: f.model,
            registry: chat.registry, base: base, componentStore: store, componentHost: f.service.host)
        // Probe the real authorized menu independently. An empty set of
        // handles does not rule out searching for the next source.
        let wire = try probe.plan(.lookup, model: f.model).input.reviewableText()
        let blocked: Bool
        switch scenario {
        case .forbidden, .count, .missingGuide, .missingChoice:
            blocked = true
            #expect(wire.contains("No requests.") && probe.offers.isEmpty)
        case .load, .appendix, .priorChoice:
            blocked = false
            let op = scenario == .load ? "load_skill" : scenario == .appendix ? "read_resource" : "read_operation"
            #expect(probe.offers.contains { $0.op == op })
        case .search:
            blocked = false
            #expect(probe.offers.isEmpty && wire.contains("search_memory(query)"))
        }
        if scenario == .load || scenario == .missingChoice {
            if scenario == .load {
                let handle = try #require(probe.offers.first { $0.op == "load_skill" }?.handle)
                _ = try await probe.evaluate(#"{"requests":[{"op":"load_skill","handle":"\#(handle)"}]}"#,
                                             latest: fixedState(state))
            }
            let live = fixedState(state)
            var resumed = try await TurnSession(pin, latest: live, work: claim.run, model: f.model,
                registry: chat.registry, base: base, recovering: true, componentStore: store, componentHost: f.service.host)
            try await resumed.restore(probe.evidence(), latest: live)
            let previousReads = resumed.reads
            let previousUses = resumed.consulted
            switch try resumed.prepareLookup(model: f.model) {
            case .request:
                #expect(scenario == .load && resumed.calls == 1)
                #expect(resumed.offers.contains { $0.op == "read_resource" })
            case .missingPrerequisite:
                #expect(scenario == .missingChoice && resumed.calls == 0)
                #expect(resumed.consulted == previousUses && resumed.planningIncomplete)
            case .denied: Issue.record("A missing decision must not be recorded as a prohibition.")
            }
            #expect(resumed.reads == previousReads && resumed.verifiedCount == 0)
        }
        let gateway = ModelGateway(host: f.service.host, store: store, chatGPT: f.service.chatGPT,
                                   localModels: f.service.localModels, client: ModelClient())
        let preparation = TurnPreparation(claim: claim, gateway: gateway, registry: chat.registry,
                                          clock: .init(), useLoop: true)
        let final = try await preparation.prepare(f.model, state: state)
        let end = await store.snapshot()
        let calls = end.consumedLookups(for: claim.run.id)
        // The deterministic client loads an offered guide on the first
        // step, then gets a separate opportunity to open its appendix.
        let expected = blocked ? 0 : scenario == .load ? 2 : 1
        #expect(calls == expected)
        #expect(preparation.lookupUsage(in: end).calls == calls)
        #expect(final.trace.calls == calls + 1)
        #expect(end.agentReceipts(claim.run.id).isEmpty)
        if blocked {
            #expect(final.coverage.verified == 0 && final.coverage.missing > 0)
            let reason = try #require(probe.readConstraint)
            #expect(final.input.applicationInstructions.contains(reason))
            #expect(final.trace.inputTokens == 0)
        }
    }
}
