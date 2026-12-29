#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

@Suite(.serialized, .enabled(if: RealComponentFixture.enabled))
struct SubagentSingleTitleTests {
    static let question = "只查任务中题为「Pine」的记录的状态。不要查笔记，也不要启动子助手。"

    enum Mode: CaseIterable, Sendable {
        case limited, defaultLimit, both, reverse, absent, wrong
    }

    @Test(arguments: Mode.allCases)
    func parentAnswersFromOneVerifiedReference(_ mode: Mode) async throws {
        let title = mode == .absent ? "Absent" : "Pine"
        let question = Self.question.replacingOccurrences(of: "Pine", with: title)
        // Leave both sources and delegation enabled in the ordinary grant.
        // The request itself restricts this to a parent-only Tasks read.
        let result = try await SubagentFixture.run(question, grants: "both") { data in
            var request = URLRequest(url: URL(fileURLWithPath: "/"))
            request.httpBody = data
            let frame = try Flagship.Frame(request)
            let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let rules = try #require(json["instructions"] as? String)
            let wire = String(decoding: data, as: UTF8.self)
            #expect(frame.pages.isEmpty && !rules.contains("\"spawn\""))
            #expect(!rules.contains(title))
            let hidden = Flagship.Package.allCases.flatMap(\.ids) +
                ["Kite", "Cedar", "Lake", "Orchid", "2027-04-", "Quartz", "Drift", "Spruce"]
            #expect(!hidden.contains(where: wire.contains))
            let refs = frame.blocks.filter { $0.kind == .reference }
            if rules.contains("Next step only.") {
                #expect(refs.isEmpty && !rules.contains("Host verification for "))
                let op = try #require(frame.reads.count == 1 ? frame.reads.first : nil)
                #expect(op.name.contains("Tasks"))
                let filter = ["title": mode == .wrong ? "Cedar" : title]
                let limited: [String: Any] = ["filter": filter, "limit": 1]
                let original: [String: Any] = ["filter": filter]
                let inputs: [[String: Any]] = switch mode {
                case .defaultLimit: [original]
                case .both: [limited, original]
                case .reverse: [original, ["filter": filter, "limit": 1, "offset": 0]]
                default: [limited]
                }
                let reads = inputs.map {
                    ["op": "read_operation", "handle": op.handle, "input": $0] as [String: Any]
                }
                return String(decoding: try JSONSerialization.data(withJSONObject: ["requests": reads]), as: UTF8.self)
            }
            if mode == .wrong {
                #expect(refs.isEmpty && !rules.contains("Host verification for "))
                return "Unverified."
            }
            let ref = try #require(refs.count == 1 ? refs.first : nil)
            #expect(ref.label.hasPrefix("Tasks"))
            #expect(rules.contains("Host verification for \(ref.citation):"))
            if mode == .absent {
                #expect(ref.text == #"{"matched":false}"#)
                #expect(!rules.contains("exactly one matching record"))
                return "No match."
            }
            #expect(ref.text == #"{"items":[{"status":"open"}]}"#)
            #expect(rules.contains("exact title filter") && rules.contains("exactly one matching record"))
            return "Open."
        }
        #expect(result.status == .completed)
        #expect(result.receipts.map(\.package) == (mode == .wrong ? [] : ["tasks"]))
        #expect(result.calls.filter { $0.purpose == .lookup }.count == 1)
        #expect(result.calls.filter { $0.purpose == .reply }.count == 1)
        #expect(result.calls.allSatisfy { $0.subagent == nil })
        #expect(result.answer == (mode == .wrong ? "Unverified." : mode == .absent ? "No match." : "Open."))
    }

    /// With two real rows of the same title, limit 1 is incomplete. A
    /// wider exact-title request is legitimate and must not be deduplicated.
    @Test(arguments: [false, true], [false, true])
    func replayRebuildsTheProofWithoutCountingARequestAsAMatch(_ duplicate: Bool, paired: Bool) async throws {
        try await RealComponentFixture.isolated(syntheticSubscription: true) { fixture in
            let tasks = try await fixture.install(.tasks, eligibleForSubscription: true)
            let service = fixture.service
            let store = service.store
            if duplicate {
                // Seed only the disposable test component, before consent.
                try await store.update { state in
                    let package = try #require(state.installed?[tasks.key])
                    let binding = try #require(state.bindings?.first { $0.id == tasks.connector })
                    let operations = try #require(package.definition(binding)?["operations"]?.list)
                    let save = try #require(operations.first { $0["id"] == .string("save") })
                    var dataset = try #require(state.components.datasets[tasks.dataset])
                    var fields = try #require(Flagship.Package.tasks.records[1].objectValue)
                    fields["id"] = .string("T94")
                    fields["title"] = .string("Pine")
                    let input = CJ.object(["records": .array([.object(fields)]), "revision": .int(dataset.revision)])
                    try ComponentSchema.check(input, try #require(save["input"]))
                    _ = try dataset.perform(try #require(save["execution"]), input: input,
                        effects: Set(save["effects"]?.strings ?? []), installation: try #require(package.installation))
                    try dataset.validate()
                    state.components.datasets[tasks.dataset] = dataset
                    state.revise()
                }
            }
            let notes = paired ? try await fixture.install(.notes, eligibleForSubscription:true) : nil
            let latest: @Sendable () async -> ServerState = { await store.snapshot() }
            let profile = try await SubscriptionBudgetTests.authorize(service, device: fixture.owner)
            let id = try #require(profile.connectionID)
            let enabled = try await service.enableCloudConnection(id, deviceID: fixture.owner)
            let model = try #require(enabled.chatModels.first { $0.id == profile.id && $0.kind == .chatGPT })
            let route = try #require(ChatModelRoute(model, in: enabled))
            var selection = TurnSelection(revision: await latest().contextRevision ?? 0)
            selection.modelID = route.modelID
            selection.connectionID = route.connectionID
            selection.credentialRevision = route.credentialRevision
            selection.preferenceRevision = enabled.settings.preferenceRevision
            selection.lookup = true
            selection.approved = [tasks.connector]
            if let notes { selection.approved = [notes.connector,tasks.connector] }
            let pairedQuestion = SubagentNaturalFieldTests.Request.addressed.text.replacingOccurrences(of:"Kite",with:"Pine")
            let input = NewMessage(text: paired ? pairedQuestion : Self.question, modelID: route.modelID, approveCloud: true,
                cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                toolkitResourceID: nil, toolkitMailAccountID: nil, selection: selection, expectedRoute: route, requestID: UUID())
            _ = try await service.message(in: fixture.chat.id, input: input, deviceID: fixture.peer)
            let claim = try #require(try await store.claimQueuedReply())
            func open(recovering: Bool) async throws -> TurnSession {
                let state = await latest()
                let request = try #require(state.context.requests[claim.run.id])
                let base = try ChatContextPreparation.prepare(work: claim.run, model: model, snapshot: state)
                return try await TurnSession(request, latest: latest, work: claim.run, model: model,
                    registry: fixture.registry, base: base, recovering: recovering, componentStore: store, componentHost: service.host)
            }
            var turn = try await open(recovering: false)
            var loop = AgentLoop()
            var query: [String: CJ] = ["filter": .object(["title": .string("Pine")]), "limit": .int(1)]
            // The Notes absence is definitive. The Tasks source has one
            // or two matches. Only the latter requires a second exact read.
            if paired {
                let plan = try turn.plan(.lookup, model:model)
                let note = try #require(plan.input.blocks.flatMap { $0.offers ?? [] }.first { $0.name.contains("Notes") })
                _ = loop.observe(try await turn.evaluate(RealComponentFixture.proposal(note.handle,query),latest:latest))
                #expect(!loop.finished && loop.missing > 0)
                #expect(turn.needsLookup && turn.titleFieldProofs.map(\.count) == [0])
            }
            for step in 0..<(duplicate ? 2 : 1) {
                let plan = try turn.plan(.lookup, model: model)
                let offer = try #require(plan.input.blocks.flatMap { $0.offers ?? [] }.first { $0.op == "read_operation" && $0.name.contains("Tasks") })
                if step == 1 {
                    #expect(!plan.input.applicationInstructions.contains("exactly one matching record"))
                    if !paired { #expect(plan.input.applicationInstructions.contains("Never drop the filter.")) }
                    query["limit"] = nil
                }
                let request = try RealComponentFixture.proposal(offer.handle, query)
                _ = loop.observe(try await turn.evaluate(request, latest: latest))
                if step == 0 && duplicate {
                    // The first list may already have been completed. A hit
                    // on the other list is insufficient to end the loop.
                    #expect(!loop.finished && loop.missing > 0)
                    #expect(turn.needsLookup && turn.titleFieldEvidence == nil)
                    let partial = try turn.plan(.reply, model: model)
                    #expect(!partial.input.applicationInstructions.contains("exactly one matching record"))
                    let incomplete = #"{"evidence":"incomplete"}"#
                    let expected = paired ? [#"{"matched":false}"#,incomplete] : [incomplete]
                    #expect(partial.input.blocks.filter { $0.kind == .reference }.map(\.text) == expected)
                    if !paired { #expect(!partial.input.applicationInstructions.contains("Host verification for ")) }
                }
            }
            let count = duplicate ? 2 : 1
            let counts = paired ? [0, count] : [count]
            #expect(loop.missing == 0)
            #expect(!turn.needsLookup && turn.titleFieldProofs.map(\.count).sorted() == counts)
            if !paired { #expect(turn.titleFieldEvidence?.count == count) }
            let saved = try turn.evidence()
            var restored = try await open(recovering: true)
            try await restored.restore(saved, latest: latest)
            #expect(!restored.needsLookup && restored.titleFieldProofs.map(\.count).sorted() == counts)
            if !paired { #expect(restored.titleFieldEvidence?.count == count) }
            let reply = try restored.plan(.reply, model: model)
            let rules = reply.input.applicationInstructions
            let phrase = duplicate ? "multiple matching records" : "exactly one matching record"
            if !paired { #expect(restored.planningConstraint?.contains(phrase) == true) }
            if let notes {
                #expect(rules.contains("matched no records"))
                var retry = try await open(recovering:true)
                try await fixture.manage("remove",["binding":.id(notes.connector)])
                await #expect(throws:(any Error).self) { try await retry.restore(saved,latest:latest) }
            }
            #expect(rules.contains(phrase) && !rules.contains("Pine"))
            #expect(rules.contains("exactly one matching record") == !duplicate)
            #expect(await latest().agentReceipts(claim.run.id).count == count + (paired ? 1 : 0))
        }
    }
}
#endif
