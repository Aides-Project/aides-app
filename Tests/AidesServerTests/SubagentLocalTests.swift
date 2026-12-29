import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

/// Ordinary local chat, including admission, document reads, request projection,
/// gateway, receipts and final delivery. Only MLX generation is simulated.
struct SubagentLocalTests {
    enum Scenario: CaseIterable, Sendable {
        case greeting, solo, inline, localDestination, wrongQuote, documents

        var delegated: Bool { self != .greeting && self != .solo }
        var question: String {
            if self == .greeting { return "Hello" }
            let scope = self == .documents ? "the selected documents" : "the records below"
            let destination = self == .localDestination ? "只在本机处理，不能发往云端。" : ""
            let opening = destination + "Check the weekly sales in \(scope) independently for each branch and verify the number of units sold against the number available."
            let closing = "Compare the proportions sold and identify which branch performed better. Show the original fractions and percentages rounded to the nearest whole percent."
            return ([opening] + (self == .documents ? [] : SubagentLocalTests.records) + [closing]).joined(separator: "\n")
        }
        var answer: String {
            if self == .greeting { return "Hi!" }
            let gap = self == .wrongQuote ? " The second check failed, so I used the original." : ""
            return "East 83/120 (69%) exceeds West 46/70 (66%)." + gap
        }
    }

    private static let records = ["East sold 83 of 120 units.", "West sold 46 of 70 units."]
    private static let fragments = ["83 of 120", "46 of 70"]
    private static let goals = ["Compute east rate", "Compute west rate"]
    private static let findings = ["East rate 69%", "West rate 66%"]

    private struct Update: Decodable {
        struct Result: Decodable {
            struct Quote: Decodable {
                let text: String
                let citation: String
            }
            let report: String
            let quotes: [Quote]
        }
        let id: Int
        let status: SubagentProgress.Stage
        let result: Result?
    }

    private static func respond(_ input: ModelContext, scenario: Scenario) throws -> String {
        let wire = try input.reviewableText()
        let rules = input.applicationInstructions
        let references = input.blocks.filter { $0.kind == .reference }
        let selectors = scenario == .documents ? ["D1", "D2"] : ["I1", "I2"]
        #expect(!wire.contains("UnselectedLiteral") && !wire.contains("ForgedFinding"))
        #expect(!rules.contains("read-only document analyst"))
        if rules.contains("Read-only subagent") {
            let packet = try #require(input.blocks.first { $0.citation == "job" })
            let index = try #require(goals.firstIndex { packet.text.contains($0) })
            let other = 1 - index
            #expect(input.history.isEmpty && input.excerpts.isEmpty && input.attachments.isEmpty)
            #expect(input.preference == nil && input.userUpdates.isEmpty)
            #expect(input.blocks.allSatisfy { $0.offers == nil && ($0.kind == .progress || $0.kind == .reference) })
            #expect(!wire.contains(goals[other]) && !wire.contains(findings[other]))
            #expect(!wire.contains(fragments[other]) && !wire.contains(other == 0 ? "East" : "West"))
            let visible = input.currentMessage.text
            #expect(visible.contains("Check the weekly sales") && visible.contains("nearest whole percent"))
            if scenario == .localDestination { #expect(visible.contains("只在本机处理")) }
            if scenario == .documents {
                #expect(visible == scenario.question)
                #expect(references.count == 1 && references.first?.text.contains(records[index]) == true)
            } else {
                #expect(references.isEmpty && visible.contains(records[index]))
            }
            if scenario == .wrongQuote && index == 1 {
                // A verbatim fragment of I1 must still be refused as evidence for I2.
                return #"{"report":"ForgedFinding","quotes":["83 of 120"]}"#
            }
            return #"{"report":"\#(findings[index])","quotes":["\#(fragments[index])"]}"#
        }
        #expect(input.currentMessage.text == scenario.question)
        if rules.contains("Subagent coordinator") {
            #expect(scenario.delegated && input.blocks.allSatisfy { $0.offers == nil })
            return #"{"action":"wait"}"#
        }
        if rules.contains("\"spawn\"") {
            #expect(scenario != .greeting)
            let catalog = input.blocks.map(\.text).joined(separator: "\n")
            for index in selectors.indices {
                #expect(catalog.contains(selectors[index]) && catalog.contains(fragments[index]))
            }
            if scenario == .solo { return #"{"action":"answer"}"# }
            let jobs = selectors.indices.map { ["goal": goals[$0], "source": selectors[$0]] }
            return try String(decoding: JSONEncoder().encode(["spawn": jobs]), as: UTF8.self)
        }
        let checks = input.blocks.first { $0.citation == "checks" }
        #expect(rules.contains("the planner had the option to delegate") == (scenario == .solo))
        guard scenario.delegated else {
            #expect(checks == nil)
            return scenario.answer
        }

        // Locate originals independently of any quoted text in the progress block.
        let data = try #require(checks?.text)
        let updates = try JSONDecoder().decode([Update].self, from: Data(data.utf8))
        try #require(updates.map(\.id) == [1, 2])
        #expect(references.count == (scenario == .documents ? 2 : 0))
        for index in records.indices {
            let citation: String
            if scenario == .documents {
                let original = try #require(references.first { $0.text.contains(records[index]) })
                citation = original.citation
            } else {
                try #require(input.currentMessage.text.contains(records[index]))
                citation = selectors[index]
            }
            if scenario == .wrongQuote && index == 1 {
                #expect(updates[index].status == .failed && updates[index].result == nil)
                continue
            }
            #expect(updates[index].status == .completed)
            let result = try #require(updates[index].result)
            #expect(result.report == findings[index])
            #expect(result.quotes.map(\.text) == [fragments[index]])
            #expect(result.quotes.map(\.citation) == [citation])
        }
        return scenario.answer
    }

    private static func installDocuments(_ registry: ComponentRegistry, area: Area, in state: inout ServerState) throws -> [UUID] {
        try registry.install(LocalImport(at: ComponentTests.library), state: &state)
        let component = try #require(state.installed?.keys.first)
        var binding = ComponentBinding(area: area.id, component: component, kind: .connector, entry: "documents")
        binding.eligible = true
        try state.bind(binding)
        let contents = records + ["UnselectedLiteral"]
        let documents = try contents.enumerated().map { index, content in
            let bytes = Data(content.utf8)
            let document = LibraryDocument(binding: binding.id, name: "Sales-\(index).md",
                                           digest: LocalImport.digest(bytes), version: 1)
            let file = registry.file(document.id)
            try LocalImport.makeDirectory(file.deletingLastPathComponent())
            try bytes.write(to: file)
            return document
        }
        state.documents = documents
        return documents.prefix(2).map(\.id)
    }

    @Test(.timeLimit(.minutes(1)), arguments: Scenario.allCases)
    func localOnly(_ scenario: Scenario) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try AidesServer.Host(environment: [
            "AIDES_DATA_DIR": root.appending(path: "workspace").path,
            "AIDES_MODEL_CACHE_DIR": root.appending(path: "models").path
        ])
        let service = try await AidesService(host: host, cloudCatalog: { _, _ in
            Issue.record("Unexpected cloud model discovery")
            throw ModelExecutionError.unavailable
        })
        let device = try await service.pair(code: host.createInvite(), name: "Fixture").deviceID
        let library = try await ReviewTestLibrary(root: root, store: service.store).library
        let model = try #require(await service.store.snapshot().app.models.first { $0.kind == .mlx && $0.canRun })
        let registry = ComponentRegistry(workspace: host.directory)
        let area = Area(name: "Synthetic", icon: .book, sortOrder: 0)
        let chat = Chat(title: "Sales", role: .task, areaID: area.id)
        let documents = try await service.store.update { state -> [UUID] in
            state.app.areas = [area]
            state.app.chats = [chat]
            guard scenario == .documents else { return [] }
            return try Self.installDocuments(registry, area: area, in: &state)
        }
        var selection: TurnSelection?
        if scenario == .documents {
            let snapshot = await service.store.snapshot()
            let options = try OperationGateway(registry: registry).options(OptionsRequest(chat), device: device, in: snapshot)
            var choice = TurnSelection(revision: options.scope.revision)
            choice.modelID = model.id
            choice.documents = documents
            choice.approved = documents
            selection = choice
        }
        if scenario != .greeting { try #require(scenario.question.utf8.count > 240) }
        let input = NewMessage(text: scenario.question, modelID: model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, selection: selection, requestID: UUID())
        _ = try await service.message(in: chat.id, input: input, deviceID: device)
        let claim = try #require(try await service.store.claimQueuedReply())
        let task = claim.run.id
        let pin = try #require(await service.store.snapshot().context.requests[task])
        try #require(pin.permitsSubagents && pin.selection?.analysisDocuments == nil && pin.connectionID == nil)
        let requests = Mutex<[String]>([])
        let client = ModelClient(exchange: { _ in
            Issue.record("Unexpected HTTP dispatch")
            throw ModelExecutionError.unavailable
        }, exchangeLines: { _, _ in
            Issue.record("Unexpected streaming HTTP dispatch")
            throw ModelExecutionError.unavailable
        }, localGenerate: { request, location, emit in
            requests.withLock { $0.append(request.context.applicationInstructions) }
            #expect(request.provider == .mlx && request.context.localOnly)
            #expect(location.modelID == model.model && request.model == model.model)
            #expect(request.apiKey == nil && request.cloudMethod == nil)
            let text = try Self.respond(request.context, scenario: scenario)
            await emit(text)
            return ModelOutput(text: text, inputTokens: 35, outputTokens: 7)
        })
        let gateway = ModelGateway(host: host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: library, client: client)
        let status = await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                        registry: registry, useLoop: true).run()
        try #require(status == .completed)
        let state = await service.store.snapshot()
        let calls = Array(state.context.calls.values)
        let progress = try await service.taskProgress(task, after: 0, deviceID: device)
        let final = try #require(state.chatState(for: device).chats.first { $0.id == chat.id })
        #expect(final.messages.filter { $0.role == .assistant }.map(\.text) == [scenario.answer])
        #expect(state.runs.map(\.id) == [task])
        let instructions = requests.withLock { $0 }
        #expect(calls.count == instructions.count)
        let plans = instructions.filter { $0.contains("\"spawn\"") }
        #expect(plans.count == (scenario == .greeting ? 0 : 1))
        #expect(instructions.filter { $0.contains("Read-only subagent") }.count == (scenario.delegated ? 2 : 0))
        #expect(calls.allSatisfy { $0.taskID == task && $0.attemptID == claim.owner.attemptID &&
            $0.modelID == model.id && $0.receivedAt != nil && ($0.networkBytes ?? 0) == 0 })
        #expect(calls.filter { $0.purpose == .reply }.count == 1)
        #expect(calls.filter { $0.purpose == .lookup && $0.subagent == nil }.count == (scenario == .greeting ? 0 : 1))
        #expect(state.context.traces[task]?.calls == calls.count)
        guard scenario.delegated else {
            #expect(calls.count == (scenario == .greeting ? 1 : 2))
            #expect(calls.allSatisfy { $0.subagent == nil })
            #expect(progress.events.allSatisfy { $0.subagents == nil })
            return
        }
        let children = try #require(progress.summary?.subagents)
        let source: SubagentProgress.Source = scenario == .documents ? .document : .message
        #expect(children.map(\.source) == [source, source])
        #expect(children.allSatisfy { $0.local && $0.round == 1 })
        #expect(children.map(\.stage) == [.completed, scenario == .wrongQuote ? .failed : .completed])
        let ids = calls.compactMap { $0.subagent?.id }
        #expect(ids.count == 2 && Set(ids) == Set(children.map(\.id)))
        let team = calls.compactMap(\.subagent)
        #expect(team.contains { $0.id == nil } && team.count <= SubagentDispatch.callsPerRun)
        #expect(state.subagentCalls(task) == team.count)
        try state.validateSubagentCalls()
    }
}
