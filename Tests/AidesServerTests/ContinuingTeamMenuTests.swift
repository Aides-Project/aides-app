#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

struct ContinuingTeamMenuTests {
    @Test func onlyTheReviewedVersionHasOpenOrdinals() throws {
        let jobs = (1...4).map { ["source": "message", "goal": "Check \($0)"] }
        let frame = try SubagentProtocol.json(["spawn": jobs])
        #expect(throws: SubagentProtocol.Invalid.self) { try SubagentProtocol.spawn(frame, local: true) }
        #expect(try SubagentProtocol.spawn(frame, local: true, continuing: true)?.count == 4)
        let stop = #"{"cancel":[4]}"#
        #expect(throws: SubagentProtocol.Invalid.self) { try SubagentProtocol.instruction(stop, local: true) }
        guard case .cancel([4]) = try SubagentProtocol.instruction(stop, local: true, continuing: true) else {
            Issue.record("Expected cancellation of one worker")
            return
        }
        for invalid in [#"{"cancel":[0]}"#, #"{"cancel":[4,4]}"#, #"{"cancel":[4.0]}"#,
                        #"{"cancel":[4],"action":"wait"}"#, #"{"follow":[{"id":4,"goal":" "}]}"#] {
            #expect(throws: SubagentProtocol.Invalid.self) {
                try SubagentProtocol.instruction(invalid, local: true, continuing: true)
            }
        }
        let fractional = #"{"spawn":[{"goal":"Check","handle":"o1","input":{"limit":2,"offset":1e0}}]}"#
        #expect(throws: SubagentProtocol.Invalid.self) {
            try SubagentProtocol.spawn(fractional, local: true, continuing: true)
        }
    }

    @Test(arguments: [false, true])
    func resumeOnlyFromTheExactCursorAndProjection(titles: Bool) throws {
        var action = SubagentPagedScopeTests.action()
        if !titles { action.listFieldNames = [] }
        let fields = CJ.object(["limit": .int(2), "offset": .int(2)])
        let proof = try RecordRestriction(action, input: fields, column: nil, local: false)
        let raw = CJ.object(["revision": .int(9), "total": .int(7), "partial": .bool(true),
                              "items": .array(["a", "b"].map { .object(["id": .string($0), "title": .string("Same")]) })])
        let projection = try SubagentProtocol.json(proof.project(raw))
        #expect(projection.contains("Same") == titles)
        #expect(!projection.contains(#""id":"#))
        func receipt(column: String? = nil) throws -> VerifiedEvidence.Read {
            let read = Lookup(op: .read_operation, handle: nil, query: nil, filter: nil, input: fields, column: column)
            return .init(operation: .read_operation, target: action.location, fingerprint: try read.key(for: action.location),
                         outcome: .hit, points: [.init(action.location, projection)])
        }
        var page = try receipt()
        let next = CJ.object(["limit": .int(2), "offset": .int(4)])
        #expect(try proof.continuation(page, result: raw) == nil)
        #expect(try proof.continuation(page, result: raw, continuing: true) == next)
        #expect(try RecordRestriction.continuedPage(page, projection: projection, revision: 9) == nil)
        page.nextTeamOffset = 4
        let saved = try AppJSON.encoder().encode(page)
        let restored = try AppJSON.decoder().decode(VerifiedEvidence.Read.self, from: saved)
        #expect(try RecordRestriction.continuedPage(restored, projection: projection, revision: 9) == next)
        #expect(throws: CheckpointError.self) {
            try RecordRestriction.continuedPage(restored, projection: projection + " ", revision: 9)
        }
        #expect(throws: CheckpointError.self) {
            try RecordRestriction.continuedPage(restored, projection: projection, revision: 10)
        }
        var column = try receipt(column: "title")
        #expect(try proof.continuation(column, result: raw, continuing: true) == nil)
        column.nextTeamOffset = 4
        page.nextTeamOffset = 3
        for substituted in [column, page] {
            #expect(throws: CheckpointError.self) {
                try RecordRestriction.continuedPage(substituted, projection: projection, revision: 9)
            }
        }
    }

    enum Scenario: Sendable {
        case shared, independent, repeated, invalidLast, unselected
        var expectsReads: Bool { self == .shared || self == .independent }
    }
    private static let titles = ["Peach", "Iris", "Cobalt", "Gold"]
    private actor Reader {
        let scenario: Scenario
        private(set) var plans = 0
        private(set) var workers = [Int: [Int]]()
        private(set) var answers = 0

        init(_ scenario: Scenario) { self.scenario = scenario }

        private func distinctPages(_ handle: String) throws -> String {
            let assignments = titles.indices.map { index -> CJ in
                let last = index == titles.count - 1
                let offset = last && scenario == .repeated ? 0 : index
                return .object([
                    "handle": .string(last && scenario == .invalidLast ? "unknown" : handle),
                    "goal": .string(last && scenario == .repeated ? " Verify  count " : "Verify count"),
                    "input": .object(["limit": .int(1), "offset": .int(offset)])
                ])
            }
            return try SubagentProtocol.json(["spawn": assignments])
        }

        func receive(_ input: ModelContext) throws -> String {
            let rules = input.applicationInstructions
            let wire = try input.reviewableText()
            #expect(!wire.contains("privateID"))
            if rules.contains("Read-only subagent") {
                let packet = try #require(input.blocks.first { $0.citation == "job" })
                let job = try JSONDecoder().decode(CJ.self, from: Data(packet.text.utf8))
                let id = try #require(job["id"]?.intValue)
                let round = try #require(job["round"]?.intValue)
                workers[id, default: []].append(round)
                let references = input.blocks.filter { $0.kind == .reference }
                if scenario == .independent {
                    try #require((1...titles.count).contains(id) && round == 1)
                    let own = titles[id - 1]
                    #expect(references.count == 1 && references.first?.text.contains(own) == true)
                    #expect(!titles.contains { $0 != own && wire.contains($0) })
                    return #"{"report":"Verified row","quotes":["\#(own)"]}"#
                }
                try #require(scenario == .shared && (1...2).contains(id) && (1...titles.count).contains(round))
                #expect(references.count == round)
                for (index, title) in titles.enumerated() {
                    #expect(references.contains { $0.text.contains(title) } == (index < round))
                }
                #expect(rules.contains(#"{"read":"next"}"#) == (round < titles.count))
                if round < titles.count { return #"{"read":"next"}"# }
                return #"{"report":"Verified final row","quotes":["Gold"]}"#
            }
            if rules.contains("Subagent coordinator") { return #"{"action":"wait"}"# }
            if rules.contains("\"spawn\"") || Flagship.Frame.isLookup(rules) {
                plans += 1
                try #require(plans <= 3 && rules.contains("\"spawn\""))
                if !scenario.expectsReads && plans > 1 {
                    #expect(rules.contains("Invalid choice format"))
                    #expect(workers.isEmpty)
                    return #"{"action":"answer"}"#
                }
                let offers = input.blocks.flatMap { $0.offers ?? [] }
                if scenario == .unselected {
                    #expect(!offers.contains { $0.op == "read_operation" })
                    return #"{"spawn":[{"goal":"Check order","handle":"o1","input":{"limit":1}}]}"#
                }
                let handle = try #require(offers.first { $0.op == "read_operation" }?.handle)
                if scenario != .shared { return try distinctPages(handle) }
                if plans == 1 { return #"{"requests":[{"op":"search_operations","query":"*"}]}"# }
                if plans == 2 {
                    return #"{"requests":[{"op":"read_operation","handle":"\#(handle)","input":{"limit":1}}]}"#
                }
                return #"{"spawn":[{"goal":"Verify count","handle":"\#(handle)","input":{"limit":1}},{"goal":"Check order","handle":"\#(handle)","input":{"limit":1}}]}"#
            }
            answers += 1
            if !scenario.expectsReads {
                #expect(input.blocks.allSatisfy { $0.citation != "checks" && $0.kind != .reference })
                return "No verified rows."
            }
            let packet = try #require(input.blocks.first { $0.citation == "checks" })
            let jobs = try JSONDecoder().decode(CJ.self, from: Data(packet.text.utf8))
            let quotes = jobs.list.compactMap { $0["result"]?["quotes"]?.list.first?["text"]?.stringValue }
            #expect(quotes == (scenario == .independent ? titles : ["Gold", "Gold"]))
            return "Gold"
        }
    }

    @Test(.timeLimit(.minutes(1))) func lookupThenTwoWorkersAdvanceOneVerifiedPageAtATime() async throws {
        try await exercise(.shared)
    }

    @Test(arguments: [Scenario.independent, .repeated, .invalidLast, .unselected])
    func approveAllSelectorsBeforeTheFirstBatch(_ scenario: Scenario) async throws {
        try await exercise(scenario)
    }

    private func exercise(_ scenario: Scenario) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "team-pages-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try AidesServer.Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path,
                                                       "AIDES_MODEL_CACHE_DIR": root.appending(path: "models").path])
        let service = try await AidesService(host: host, cloudCatalog: { _, _ in throw ModelExecutionError.unavailable })
        let owner = try await service.pair(code: host.createInvite(), name: "Fixture").deviceID
        let library = try await ReviewTestLibrary(root: root, store: service.store).library
        let model = try #require(await service.store.snapshot().app.models.first { $0.kind == .mlx && $0.canRun })
        let registry = ComponentRegistry(workspace: host.directory)
        let area = Area(name: "Synthetic", icon: .book, sortOrder: 0)
        let chat = Chat(title: "Reports", role: .task, areaID: area.id)
        try await service.store.update { state in
            state.app.areas = [area]
            state.app.chats = [chat]
            state.revise()
        }
        try await AgentScaleTests().install(1, enabled: 1, perPackage: 1, service: service, area: area.id,
                                            paged: true, offset: true, titled: true)
        try await service.store.update { state in
            let id = try #require(state.components.datasets.keys.first)
            state.components.datasets[id]?.records["rows"] = Self.titles.enumerated().map { index, title in
                .object(["id": .string("privateID\(index)"), "title": .string(title)])
            }
            state.revise()
        }
        let state = await service.store.snapshot()
        let question = "Verify count and check order."
        let route = try #require(ChatModelRoute(model, in: state.app))
        var selection = TurnSelection(revision: try #require(state.contextRevision))
        selection.modelID = model.id
        selection.preferenceRevision = state.app.settings.preferenceRevision
        selection.lookup = true
        selection.subagents = true
        selection.sharedSubagentInput = SharedSubagentInput(question, continuing: true)
        let binding = try #require(state.bindings?.first { $0.kind == .connector })
        if scenario != .unselected { selection.approved = [binding.id] }
        let input = NewMessage(text: question, modelID: model.id, approveCloud: false, cloudPreferenceRevision: nil,
            computerObservation: nil, attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil,
            selection: selection, expectedRoute: route, requestID: UUID())
        _ = try await service.message(in: chat.id, input: input, deviceID: owner)
        let claim = try #require(try await service.store.claimQueuedReply())
        let provider = Reader(scenario)
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
            exchangeLines: { _, _ in throw ModelExecutionError.unavailable }, localGenerate: { request, location, emit in
                try #require(request.provider == .mlx && request.context.localOnly && location.modelID == model.model)
                if request.context.blocks.contains(where: { $0.citation == "checks" }) {
                    let current = await service.store.snapshot()
                    let excerpts = current.agentReceipts(claim.run.id).map(\.1)
                    #expect(excerpts.count == 4 && excerpts.allSatisfy { $0["status"] == .string("excerpt") })
                    #expect(excerpts.allSatisfy { $0["binding"]?.uuid == binding.id })
                    #expect(Set(excerpts.compactMap { $0["actionKey"]?.stringValue }).count == 4)
                }
                let value = try await provider.receive(request.context)
                await emit(value)
                return ModelOutput(text: value, inputTokens: 41, outputTokens: 12)
            })
        let gateway = ModelGateway(host: host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: library, client: client)
        let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(), registry: registry, useLoop: true)
        let invocations = Mutex(0)
        let status = await ListReadProbe.$observe.withValue({ task, event in
            if task == claim.run.id, case .invoking = event { invocations.withLock { $0 += 1 } }
        }) { await runtime.run() }
        let end = await service.store.snapshot()
        try end.validateSubagentCalls()
        #expect(status == .completed)
        let expectedPlans = scenario == .shared ? 3 : (scenario.expectsReads ? 1 : 2)
        #expect(await provider.plans == expectedPlans)
        #expect(await provider.answers == 1)
        #expect(end.agentReceipts(claim.run.id).isEmpty)
        let reads = invocations.withLock { $0 }
        if !scenario.expectsReads {
            #expect(reads == 0)
            #expect(end.context.calls.values.allSatisfy { $0.subagent == nil })
            #expect(await provider.workers.isEmpty)
            #expect(end.app.chats.first?.messages.map(\.text) == [question, "No verified rows."])
            return
        }
        #expect(end.app.chats.first?.messages.map(\.text) == [question, "Gold"])
        let workers = await provider.workers
        if scenario == .shared {
            #expect(workers == [1: [1, 2, 3, 4], 2: [1, 2, 3, 4]])
        } else {
            #expect(workers == [1: [1], 2: [1], 3: [1], 4: [1]])
        }
        #expect(reads == 4)
    }
}
#endif
