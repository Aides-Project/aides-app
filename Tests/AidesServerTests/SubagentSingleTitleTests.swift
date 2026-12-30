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

        var invalid: Bool { self == .defaultLimit || self == .both || self == .reverse }
        var answer: String {
            if invalid || self == .wrong { return "Unverified." }
            return self == .absent ? "No match." : "Open."
        }
    }

    private actor Receiver {
        var proposed = false

        func respond(_ data: Data, mode: Mode, title: String) throws -> String {
            var request = URLRequest(url: URL(fileURLWithPath: "/"))
            request.httpBody = data
            let frame = try Flagship.Frame(request)
            let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let rules = try #require(json["instructions"] as? String)
            let wire = String(decoding: data, as: UTF8.self)
            #expect(!rules.contains("\"spawn\"") && !rules.contains("Host verification for "))
            #expect(!rules.contains(title))
            let hidden = Flagship.Package.allCases.flatMap(\.ids) +
                ["Kite", "Cedar", "Lake", "Orchid", "2027-04-", "Quartz", "Drift", "Spruce"]
            #expect(!hidden.contains(where: wire.contains))
            let refs = frame.blocks.filter { $0.kind == .reference }
            if Flagship.Frame.isLookup(rules) {
                #expect(refs.isEmpty)
                if proposed { return #"{"action":"answer"}"# }
                proposed = true
                try #require(frame.reads.count == 2 && frame.reads.contains { $0.name.contains("Notes") })
                let op = try #require(frame.reads.first { $0.name.contains("Tasks") })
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
                    ["op": "read_operation", "handle": op.handle, "input": $0, "column": "status"] as [String: Any]
                }
                return String(decoding: try JSONSerialization.data(withJSONObject: ["requests": reads]), as: UTF8.self)
            }
            try #require(proposed)
            if mode.invalid {
                #expect(refs.isEmpty)
                return mode.answer
            }
            let ref = try #require(refs.count == 1 ? refs.first : nil)
            #expect(ref.label.hasPrefix("Tasks"))
            let page = try AppJSON.decoder().decode(Flagship.Page.self, from: Data(ref.text.utf8))
            // A filter inside the approved table is a model choice. The host
            // reports that actual row, never a claim about the question.
            let cells: [CJ] = mode == .absent ? [] :
                [.object(["status": .string(mode == .wrong ? "done" : "open")])]
            #expect(page.items == cells && page.total == cells.count && !page.partial)
            return mode.answer
        }
    }

    @Test(arguments: Mode.allCases)
    func parentAnswersFromOneVerifiedReference(_ mode: Mode) async throws {
        let title = mode == .absent ? "Absent" : "Pine"
        let question = Self.question.replacingOccurrences(of: "Pine", with: title)
        let receiver = Receiver()
        let result = try await SubagentFixture.run(question, grants: "tasks", solo: true) { data in
            try await receiver.respond(data, mode: mode, title: title)
        }
        #expect(result.status == .completed)
        #expect(result.receipts.map(\.package) == (mode.invalid ? [] : ["tasks"]))
        #expect((1...2).contains(result.calls.filter { $0.purpose == .lookup }.count))
        #expect(result.calls.filter { $0.purpose == .reply }.count == 1)
        #expect(result.calls.allSatisfy { $0.subagent == nil })
        #expect(result.answer == mode.answer)
    }

    /// With two real rows of the same title, limit 1 is incomplete. A
    /// wider exact-title request is legitimate and must not be deduplicated.
    @Test(arguments: [false, true], [false, true])
    func replayPreservesPartialAndCompletePagesWithoutClaimingUniqueness(_ duplicate: Bool, paired: Bool) async throws {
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
            let pairedQuestion = "Check Notes and Tasks separately for Pine."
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
            func read(_ offer: ContextBlock.Offer, column: String, limit: Int) -> String {
                #"{"requests":[{"op":"read_operation","handle":"\#(offer.handle)","column":"\#(column)","input":{"filter":{"title":"Pine"},"limit":\#(limit)}}]}"#
            }

            if paired {
                _ = try turn.prepareLookup(model: model)
                let note = try #require(turn.offers.first { $0.op == "read_operation" && $0.name.contains("Notes") })
                _ = try await turn.evaluate(read(note,column:"title",limit:1),latest:latest)
                let noteReply = try turn.plan(.reply, model:model)
                let page = try #require(Flagship.Page.from(noteReply.input.blocks).first)
                #expect(page.total == 0 && page.items.isEmpty && !page.partial)
                #expect(turn.needsLookup && turn.confirmedEmpty)
            }
            let count = duplicate ? 2 : 1
            for limit in 1...count {
                _ = try turn.prepareLookup(model:model)
                let task = try #require(turn.offers.first { $0.op == "read_operation" && $0.name.contains("Tasks") })
                _ = try await turn.evaluate(read(task,column:"status",limit:limit),latest:latest)
                let plan = try turn.plan(.reply, model: model)
                let pages = Flagship.Page.from(plan.input.blocks)
                let current = try #require(pages.first { $0.items.count == limit })
                #expect(current.total == count && current.partial == (limit < count))
                let expected = limit == 1 ? ["open"] : ["done","open"]
                #expect(current.items.compactMap { $0["status"]?.text }.sorted() == expected)
                #expect(current.items.allSatisfy { $0.objectValue?.count == 1 })
                #expect(!plan.input.applicationInstructions.contains("exactly one matching record"))
            }
            let original = try turn.plan(.reply,model:model).input.blocks.filter { $0.kind == .reference }
            let saved = try turn.evidence()
            var restored = try await open(recovering: true)
            try await restored.restore(saved, latest: latest)
            let reply = try restored.plan(.reply, model: model)
            #expect(reply.input.blocks.filter { $0.kind == .reference } == original)
            #expect(restored.verifiedIDs == Set(selection.approved))
            #expect(reply.fittedReads?.reads.count == count + (paired ? 1 : 0))
            #expect(!reply.input.applicationInstructions.contains("Host verification for "))
            if let notes {
                var retry = try await open(recovering:true)
                try await fixture.manage("remove",["binding":.id(notes.connector)])
                await #expect(throws:(any Error).self) { try await retry.restore(saved,latest:latest) }
            }
            #expect(await latest().agentReceipts(claim.run.id).count == count + (paired ? 1 : 0))
        }
    }
}
#endif
