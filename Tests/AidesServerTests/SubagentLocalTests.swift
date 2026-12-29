import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing
import struct Vapor.Abort

/// Ordinary local chat, including admission, document reads, request projection,
/// gateway, receipts and final delivery. Only MLX generation is simulated.
struct SubagentLocalTests {
    enum Scenario: CaseIterable, Sendable {
        case greeting, unapproved, lookupOnly, solo, inline, localDestination, wrongQuote, documents

        var scoped: Bool { self == .solo || self == .inline || self == .localDestination || self == .wrongQuote }
        var approved: Bool { scoped || self == .documents }
        var plans: Bool { approved && self != .localDestination }
        var delegated: Bool { approved && self != .solo }
        var question: String {
            if self == .greeting { return "Hello" }
            let scope = self == .documents ? "the selected documents" : "the figures below"
            let destination = self == .localDestination || self == .documents ? "只在本机处理，不能发往云端。" : ""
            let opening = destination + "Check the weekly sales in \(scope) independently for each branch and verify the number of units sold against the number available."
            let closing = "Compare the proportions sold and identify which branch performed better. Show the original fractions and percentages rounded to the nearest whole percent."
            if self == .documents { return [opening, closing].joined(separator: "\n") }
            return ([opening, closing, "Use BaseA.", "Use BaseB.", "Use FormatQ.", "WithheldZ."]
                + SubagentLocalTests.records).joined(separator: "\n")
        }

        func reviewed() throws -> ComparisonDelivery? {
            guard scoped else { return nil }
            var draft = try #require(ComparisonDraft.inline(question))
            try #require(draft.originals == SubagentLocalTests.records)
            draft.choices = draft.slots.map { slot in
                switch slot {
                case "Use BaseA.": .firstAndMain
                case "Use BaseB.": .secondAndMain
                case "Use FormatQ.": .main
                case "WithheldZ.": .withheld
                default: .checksAndMain
                }
            }
            draft.separateChecks = self == .localDestination
            let delivery = try #require(draft.delivery)
            try #require(draft.hasWithheld && !delivery.question(for: .answer).contains("WithheldZ"))
            return delivery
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
        let id: Int?
        let source: String?
        let status: SubagentProgress.Stage
        let result: Result?
    }

    private static func respond(_ input: ModelContext, scenario: Scenario, delivery: ComparisonDelivery?) throws -> String {
        let wire = try input.reviewableText()
        let rules = input.applicationInstructions
        let references = input.blocks.filter { $0.kind == .reference }
        let selectors = scenario == .documents ? ["D1", "D2"] : ["I1", "I2"]
        #expect(!wire.contains("UnselectedLiteral") && !wire.contains("ForgedFinding"))
        #expect(!rules.contains("read-only document analyst"))
        if let delivery {
            #expect(!wire.contains("WithheldZ"))
            #expect(input.history.isEmpty && input.excerpts.isEmpty && input.attachments.isEmpty)
            #expect(input.preference == nil && input.userUpdates.isEmpty)
            if rules.contains("Inline comparison planner") || rules.contains("Subagent coordinator") {
                #expect(input.currentMessage.text == delivery.question(for: .planning))
                for marker in fragments + findings + ["BaseA", "BaseB", "FormatQ", "Check the weekly sales"] {
                    #expect(!wire.contains(marker))
                }
                if rules.contains("Subagent coordinator") {
                    try #require(scenario.delegated && input.blocks.map(\.citation) == ["job"])
                    let rows = try #require(JSONSerialization.jsonObject(with: Data(input.blocks[0].text.utf8)) as? [[String: Any]])
                    #expect(rows.allSatisfy { Set($0.keys) == ["id", "source", "status"] })
                    #expect(rows.compactMap { $0["source"] as? String } == selectors)
                    return #"{"action":"wait"}"#
                }
                try #require(scenario.plans && input.blocks.isEmpty)
                if scenario == .solo { return #"{"action":"answer"}"# }
                return #"{"spawn":[{"source":"I2","focus":"requirements"},{"source":"I1","focus":"requirements"}]}"#
            }
        }
        if rules.contains("Read-only subagent") {
            try #require(scenario.delegated)
            let index: Int
            if let delivery {
                try #require(input.blocks.isEmpty)
                index = try #require(selectors.firstIndex { rules.contains("Check original \($0).") })
                let expected = delivery.question(for: index == 0 ? .first : .second)
                #expect(input.currentMessage.text.utf8.elementsEqual(expected.utf8))
                #expect(wire.contains(index == 0 ? "BaseA" : "BaseB"))
                #expect(!wire.contains(index == 0 ? "BaseB" : "BaseA") && !wire.contains("FormatQ"))
            } else {
                let packet = try #require(input.blocks.first { $0.citation == "job" })
                index = try #require(goals.firstIndex { packet.text.contains($0) })
            }
            let other = 1 - index
            #expect(input.history.isEmpty && input.excerpts.isEmpty && input.attachments.isEmpty)
            #expect(input.preference == nil && input.userUpdates.isEmpty)
            #expect(input.blocks.allSatisfy { $0.offers == nil && ($0.kind == .progress || $0.kind == .reference) })
            #expect(!wire.contains(goals[other]) && !wire.contains(findings[other]))
            #expect(!wire.contains(fragments[other]) && !wire.contains(other == 0 ? "East" : "West"))
            let visible = input.currentMessage.text
            #expect(visible.contains("Check the weekly sales") && visible.contains("nearest whole percent"))
            if scenario == .localDestination || scenario == .documents { #expect(visible.contains("只在本机处理")) }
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
        #expect(input.currentMessage.text == (delivery?.question(for: .answer) ?? scenario.question))
        if let delivery {
            #expect(rules.contains("Inline comparison answer"))
            #expect(["BaseA", "BaseB", "FormatQ"].allSatisfy { input.currentMessage.text.contains($0) })
            #expect(input.blocks.map(\.citation) == (scenario.delegated ? ["checks"] : []))
            #expect(delivery.originals.allSatisfy { input.currentMessage.text.contains($0) })
        }
        if rules.contains("Subagent coordinator") {
            #expect(scenario.delegated && input.blocks.allSatisfy { $0.offers == nil })
            return #"{"action":"wait"}"#
        }
        if rules.contains("\"spawn\"") {
            try #require(scenario == .documents)
            let catalog = input.blocks.map(\.text).joined(separator: "\n")
            for index in selectors.indices {
                #expect(catalog.contains(selectors[index]) && catalog.contains(fragments[index]))
            }
            let jobs = selectors.indices.map { ["goal": goals[$0], "source": selectors[$0]] }
            return try String(decoding: JSONEncoder().encode(["spawn": jobs]), as: UTF8.self)
        }
        let checks = input.blocks.first { $0.citation == "checks" }
        #expect(rules.contains("Solo comparison.") == (scenario == .solo))
        guard scenario.delegated else {
            #expect(checks == nil)
            return scenario.answer
        }

        // Locate originals independently of any quoted text in the progress block.
        let data = try #require(checks?.text)
        let updates = try JSONDecoder().decode([Update].self, from: Data(data.utf8))
        try #require(updates.count == 2)
        if delivery != nil {
            #expect(updates.compactMap(\.source) == selectors)
        } else {
            #expect(updates.compactMap(\.id) == [1, 2])
        }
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
        let snapshot = await service.store.snapshot()
        let route = try #require(ChatModelRoute(model, in: snapshot.app))
        var choice = TurnSelection(revision: try #require(snapshot.contextRevision))
        choice.modelID = route.modelID
        choice.preferenceRevision = snapshot.app.settings.preferenceRevision
        choice.lookup = true
        if scenario.approved { choice.subagents = true }
        let delivery = try scenario.reviewed()
        choice.delivery = delivery
        if scenario == .documents {
            try #require(ComparisonDraft.inline(scenario.question) == nil)
            choice.documents = documents
            choice.approved = documents
            choice.sharedSubagentInput = SharedSubagentInput(scenario.question)
        }
        func message(_ text: String, selection: TurnSelection?) -> NewMessage {
            NewMessage(text: text, modelID: model.id, approveCloud: false, cloudPreferenceRevision: nil,
                computerObservation: nil, attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil,
                selection: selection, expectedRoute: route, requestID: UUID())
        }
        if scenario == .inline {
            // Even a fresh whole-question approval cannot replace per-recipient
            // review for a recognized pair. Retry below with the same route.
            var invalid = choice
            invalid.delivery = nil
            invalid.sharedSubagentInput = SharedSubagentInput(scenario.question)
            try #require(invalid.sharedSubagentInput != nil)
            do {
                _ = try await service.message(in: chat.id, input: message(scenario.question, selection: invalid), deviceID: device)
                Issue.record("Shared two recognized originals with a local team.")
            } catch let refusal as Abort {
                try #require(refusal.status.code == 409 && refusal.reason == SharedSubagentGrant.pairNotice)
            }
            let rejected = await service.store.snapshot()
            try #require(rejected.context.calls.isEmpty && rejected.runs.isEmpty && rejected.context.requests.isEmpty)
            #expect(rejected.app.chats.first?.messages.isEmpty == true)
        }
        let text = delivery?.question(for: .answer) ?? scenario.question
        if scenario != .greeting { try #require(text.utf8.count > 240) }
        if scenario == .localDestination || scenario == .documents { #expect(CloudDeliveryRestriction.applies(to: text)) }
        let input = message(text, selection: scenario.approved || scenario == .lookupOnly ? choice : nil)
        if delivery != nil {
            #expect(!String(decoding: try AppJSON.encoder().encode(input), as: UTF8.self).contains("WithheldZ"))
        }
        _ = try await service.message(in: chat.id, input: input, deviceID: device)
        let claim = try #require(try await service.store.claimQueuedReply())
        let task = claim.run.id
        let pin = try #require(await service.store.snapshot().context.requests[task])
        try pin.validateFormat()
        try #require(pin.permitsSubagents == scenario.approved && pin.connectionID == nil)
        #expect(pin.selection?.analysisDocuments == nil)
        #expect(pin.selection?.delivery == delivery)
        if scenario == .documents {
            #expect(pin.basisVersion == 11 && pin.selection?.sharedSubagentInput != nil)
        } else if let delivery {
            #expect(pin.basisVersion == (delivery.separateChecks ? 9 : 8))
            #expect(pin.basis?.subagentVersion == 1 && pin.selection?.sharedSubagentInput == nil)
        } else {
            #expect(pin.basis?.subagentVersion == nil && pin.selection?.sharedSubagentInput == nil)
        }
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
            let text = try Self.respond(request.context, scenario: scenario, delivery: delivery)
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
        #expect(final.messages.filter { $0.role == .user }.map(\.text) == [text])
        #expect(final.messages.filter { $0.role == .assistant }.map(\.text) == [scenario.answer])
        #expect(state.runs.map(\.id) == [task])
        let instructions = requests.withLock { $0 }
        #expect(calls.count == instructions.count)
        let plans = instructions.filter { $0.contains("\"spawn\"") }
        #expect(plans.count == (scenario.plans ? 1 : 0))
        #expect(instructions.filter { $0.contains("Read-only subagent") }.count == (scenario.delegated ? 2 : 0))
        #expect(calls.allSatisfy { $0.taskID == task && $0.attemptID == claim.owner.attemptID &&
            $0.modelID == model.id && $0.receivedAt != nil && ($0.networkBytes ?? 0) == 0 })
        #expect(calls.filter { $0.purpose == .reply }.count == 1)
        #expect(calls.filter { $0.purpose == .lookup && $0.subagent == nil }.count == (scenario.plans ? 1 : 0))
        #expect(state.context.traces[task]?.calls == calls.count)
        guard scenario.delegated else {
            #expect(calls.count == (scenario.plans ? 2 : 1))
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
        if delivery != nil {
            #expect(children.compactMap(\.sourceOrdinal) == [1, 2])
            #expect(children.last?.failure == (scenario == .wrongQuote ? .unverified : nil))
            #expect((2...3).contains(team.count))
            #expect(calls.count == team.count + (scenario.plans ? 2 : 1))
        } else {
            #expect(team.contains { $0.id == nil } && team.count <= SubagentDispatch.callsPerRun)
        }
        #expect(state.subagentCalls(task) == team.count)
        try state.validateSubagentCalls()
    }
}
