import AidesCore
@testable import AidesExecution
import Foundation
import Testing
@testable import AidesServer

/// Only the model transport is simulated. The submitted turn, workspace
/// gateway, outbound context, receipts and accounting are production paths.
struct WorkspaceLookupCloudTests {
    private enum Choice: Sendable {
        case directory, first, answer, seventh, continued, previousReply, recentOnly

        var pagedFixture: Bool { self == .answer || self == .seventh || self == .continued }
        var searches: Int {
            switch self {
            case .answer, .recentOnly: 0
            case .directory, .first, .previousReply: 1
            case .seventh, .continued: 2
            }
        }
        var opens: Int {
            switch self {
            case .directory, .answer, .recentOnly: 0
            case .first, .seventh, .previousReply: 1
            case .continued: 2
            }
        }
    }

    // A four-byte scalar straddles the nominal 4096-byte boundary. The
    // planner must use the advertised offset, not a character or page count.
    private static let prefix = "airfare ChosenParagraph " + String(repeating: "山", count: 1357)
    private static let tail = "🧭 EndOfNote"

    private actor Wire {
        var bodies = [String]()
        var references = [[String]]()
        private var firstPage = Set<String>()
        private var opened: String?

        func respond(_ request: URLRequest, choice: Choice, model: ModelProfile) throws -> HTTPPayload {
            let data = try #require(request.httpBody)
            let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(json["model"] as? String == model.model)
            #expect((json["stream"] as? Bool ?? false) == (model.kind == .chatGPT))
            let instructions = try #require(json["instructions"] as? String)
            let messages = try #require(json["input"] as? [[String: Any]])
            let prefix = "Context data (use only for its stated purpose):\n"
            let blocks = try messages.flatMap { $0["content"] as? [[String: String]] ?? [] }
                .compactMap { part -> ContextBlock? in
                    guard let text = part["text"], text.hasPrefix(prefix) else { return nil }
                    return try JSONDecoder().decode(ContextBlock.self, from: Data(text.dropFirst(prefix.count).utf8))
                }
            let hits = blocks.flatMap { $0.offers ?? [] }.filter { $0.op == "read_workspace" }
            let menu = blocks.map(\.text).joined(separator: "\n")
            bodies.append(String(decoding: data, as: UTF8.self))
            references.append(blocks.filter { $0.kind == .reference }.map(\.text))
            try #require(bodies.count <= choice.searches + choice.opens + 2)
            let reply: String
            if !instructions.contains(#"{"action":"answer"}"#) {
                reply = "Done."
            } else if choice == .recentOnly {
                Issue.record("No workspace directory or other planning target was authorized.")
                reply = #"{"action":"answer"}"#
            } else if choice == .answer {
                #expect(menu.contains("search_workspace(query)"))
                reply = #"{"action":"answer"}"#
            } else if bodies.count == 1 {
                #expect(menu.contains("search_workspace(query)"))
                #expect(hits.isEmpty)
                reply = choice == .previousReply ?
                    #"{"requests":[{"op":"search_workspace","query":"Waymark","pairs":true}]}"# :
                    #"{"requests":[{"op":"search_workspace","query":"airfare"}]}"#
            } else if choice == .previousReply && bodies.count == 2 {
                try #require(hits.count == 2)
                #expect(menu.contains("Workspace results [0,2) of 2 visible hits."))
                let user = try #require(hits.first { menu.contains("\($0.handle) C1 P1 user") })
                let answer = try #require(hits.first { menu.contains("\($0.handle) C1 P1 assistant") })
                #expect(answer.handle != user.handle)
                reply = #"{"requests":[{"op":"read_workspace","handle":"\#(answer.handle)"}]}"#
            } else if choice.pagedFixture && bodies.count == 2 {
                firstPage = Set(hits.map(\.handle))
                try #require(firstPage.count == 6 && hits.count == 6)
                #expect(hits.allSatisfy { $0.name.contains("Nearby") && $0.name.contains("OutboundFlight") })
                #expect(menu.contains("Workspace results [0,6) of 7 visible hits."))
                try #require(menu.contains("Next offset 6."))
                reply = #"{"requests":[{"op":"search_workspace","query":"airfare","offset":6}]}"#
            } else if choice.opens > 0 && bodies.count == choice.searches + 1 {
                if choice.pagedFixture {
                    try #require(hits.count == 1)
                    #expect(menu.contains("Workspace results [6,7) of 7 visible hits."))
                    #expect(menu.contains("Previous offset 0.") && menu.contains("End of these results."))
                }
                let hit = try #require(hits.first { $0.name.contains("OutboundFlight") })
                try #require(hit.name.contains("Finance") && !firstPage.contains(hit.handle))
                let handle = hit.handle
                opened = handle
                reply = #"{"requests":[{"op":"read_workspace","handle":"\#(handle)"}]}"#
            } else if choice == .continued && bodies.count == 4 {
                let handle = try #require(opened)
                let offset = WorkspaceLookupCloudTests.prefix.utf8.count
                try #require(menu.contains("\(handle) opened UTF-8 [0,\(offset))"))
                try #require(menu.contains("Next offset \(offset)."))
                reply = #"{"requests":[{"op":"read_workspace","handle":"\#(handle)","offset":\#(offset)}]}"#
            } else {
                reply = #"{"action":"answer"}"#
            }
            let result: [String: Any] = ["status": "completed", "output": [
                ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": reply]]]
            ], "usage": ["input_tokens": 18, "output_tokens": 3]]
            return HTTPPayload(statusCode: 200, body: try JSONSerialization.data(withJSONObject: result))
        }
    }

    @Test func recordDisplayFallbacksStayOnDevice() {
        for field in ["description", "question", "term"] {
            let row: CJ = .object([field: .string("UnopenedParagraph")])
            #expect(RecordDatasetSearch.directoryTitle(row, fallback: "Ledger", local: true) == "UnopenedParagraph")
            #expect(RecordDatasetSearch.directoryTitle(row, fallback: "Ledger", local: false) == "Ledger")
        }
        let titled: CJ = .object(["name": .string("Trip"), "description": .string("Paragraph")])
        #expect(RecordDatasetSearch.directoryTitle(titled, fallback: "Ledger", local: false) == "Trip")
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func unselectedMatchingBodiesNeverLeaveTheHost(_ open: Bool) async throws {
        try await check(open ? .first : .directory, subscription: false, window: nil)
    }

    @Test(arguments: [32768,65536,131072], [false,true])
    func subscriptionDirectoryAndReadHaveSeparateReceipts(_ window: Int, _ open: Bool) async throws {
        try await check(open ? .first : .directory, subscription: true, window: window)
    }

    @Test(arguments: [16_384, 32_768], [false, true])
    func ordinaryTurnMayDeclineOrPageAndOpenOnlyTheSeventh(_ window: Int, _ subscription: Bool) async throws {
        for choice in [Choice.answer, .seventh, .continued] {
            try await check(choice, subscription: subscription, window: window)
        }
    }

    private enum History: CaseIterable {
        case six, seven, previousRoute, sensitive, mixed, paused
    }

    @Test(arguments: [16_384, 32_768], [false, true])
    func onlyEligibleOlderPairsEnableSingleChatDiscovery(_ window: Int, _ subscription: Bool) async throws {
        for history in History.allCases {
            try await singleChat(history, subscription: subscription, window: window)
        }
    }

    private func singleChat(_ history: History, subscription: Bool, window: Int) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path,
                                          "AIDES_MODEL_CACHE_DIR": root.appending(path: "cache").path])
        let service = try await SubscriptionBudgetTests.subscriptionHost(host) { #","context_window":\#(window)"# }
        let device = try await service.pair(code: host.createInvite(), name: "Synthetic").deviceID
        let created = try await service.createChat(
            .init(title: "Only chat", role: .task, projectID: nil, areaID: nil, id: nil), deviceID: device)
        let chat = try #require(created.chats.first?.id)
        let original = "Waymark ApprovedArchiveReply"
        let restricted = history == .sensitive || history == .mixed
        if history == .previousRoute {
            // Prior model choice does not hide ordinary saved text in this chat.
            let previous = try await connect(service, device: device, subscription: !subscription, window: window)
            let state = await service.store.snapshot()
            let oldRoute = try #require(ChatModelRoute(previous, in: state.app))
            try await SubscriptionHistoryReplayTests.seed([["UnopenedSibling", original]],
                in: service, chat: chat, owner: device, route: oldRoute, model: previous)
        } else if restricted {
            // A locally saved sensitive exchange cannot be submitted to a
            // cloud model. It must neither count toward seven nor match a search.
            try await service.store.update { state in
                let index = try #require(state.app.chats.firstIndex { $0.id == chat })
                state.app.chats[index].messages += [
                    Message("SensitiveSibling 身份证号 ABCD", role: .user),
                    Message("Waymark RestrictedReply", role: .assistant)
                ]
                state.revise()
            }
        }
        let model = try await connect(service, device: device, subscription: subscription, window: window)
        try #require(model.contextLength == window)
        let app = try await service.selectChatModel(model.id, in: chat, deviceID: device)
        let route = try #require(ChatModelRoute(model, in: app))
        let canSearch = history == .seven || history == .mixed || history == .previousRoute
        var turns = (1...6).map { ["RecentUser\($0)", "RecentReply\($0)"] }
        if history == .seven || history == .mixed || history == .paused {
            turns.insert(["UnopenedSibling", original], at: 0)
        }
        try await SubscriptionHistoryReplayTests.seed(turns, in: service, chat: chat, owner: device, route: route, model: model)
        if history == .paused {
            try await service.store.update { state in
                try state.editMemory(.init(state.contextRevision ?? 0, .automatic(.chat(chat), false)), device: device)
            }
        }
        let state = await service.store.snapshot()
        try #require(state.app.chats.count == 1 && state.context.notes.isEmpty)
        let messages = try #require(state.app.chats.first?.messages)
        try #require(messages.count == 2 * (turns.count + (restricted || history == .previousRoute ? 1 : 0)))
        let input = NewMessage(text: "What did you suggest about Waymark?", modelID: model.id, approveCloud: true,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, expectedRoute: route, requestID: UUID())
        let observed = try await run(canSearch ? .previousReply : .recentOnly, input: input,
                                     service: service, chat: chat, device: device, model: model)
        for marker in ["SensitiveSibling", "RestrictedReply", "UnopenedSibling"] {
            #expect(observed.bodies.allSatisfy { !$0.contains(marker) }, "\(history)")
        }
        #expect(observed.bodies.first?.contains("search_workspace(query)") == canSearch)
        #expect(observed.bodies.prefix(2).allSatisfy { !$0.contains("ApprovedArchiveReply") })
        #expect(observed.bodies.last?.contains("RecentReply6") == true)
        if canSearch {
            let source = try #require(observed.source)
            let answer = try #require(messages.first { $0.text == original })
            #expect(source.chat == chat && source.id == answer.id && source.messageAuthor == .assistant)
            #expect(observed.references == [original])
        } else {
            #expect(observed.references.isEmpty && observed.source == nil)
        }
    }

    private func connect(_ service: AidesService, device: UUID, subscription: Bool,
                         window: Int?) async throws -> ModelProfile {
        let connection: UUID
        if subscription {
            let model = try await SubscriptionBudgetTests.authorize(service,device:device)
            connection = try #require(model.connectionID)
        } else {
            let saved = try await service.saveCloudKey(.init(apiKey:"fixture-key",replace:false),
                                                        method:.openAIKey,deviceID:device)
            connection = try #require(saved.cloudConnections?.first { $0.method == .openAIKey }?.id)
        }
        let enabled = try await service.enableCloudConnection(connection, deviceID: device)
        let active = try #require(enabled.chatModels.first { $0.connectionID == connection })
        if !subscription, let window {
            // The synthetic API catalog has no window field. Configure
            // the profile before admission so the host freezes it too.
            try await service.store.update { state in
                let index = try #require(state.app.models.firstIndex { $0.id == active.id })
                state.app.models[index].contextLength = window
                state.revise()
            }
        }
        let app = await service.store.snapshot().app
        return try #require(app.chatModels.first { $0.id == active.id })
    }

    private func check(_ choice: Choice, subscription: Bool, window: Int?) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path,
                                          "AIDES_MODEL_CACHE_DIR": root.appending(path: "cache").path])
        let service: AidesService
        if subscription, let window {
            service = try await SubscriptionBudgetTests.subscriptionHost(host) { #","context_window":\#(window)"# }
        } else {
            service = try await AidesService(host:host, cloudCatalog:{ _,_ in [.init(id:"gpt-test",name:"Fixture")] })
        }
        let device = try await service.pair(code: host.createInvite(), name: "Synthetic").deviceID
        let model = try await connect(service, device: device, subscription: subscription, window: window)
        let finance = Area(name: "Finance", icon: .book, sortOrder: 0)
        let nearby = Area(name: "Nearby", icon: .book, sortOrder: 1)
        let chat = Chat(title: "Home", role: .task, areaID: choice.pagedFixture ? nearby.id : nil)
        // Equal topics in the same scope supersede each other. Six separate
        // projects in the current area rank before the other area's hit.
        let projects = (1...6).map { Project(name: "Trip \($0)", areaID: nearby.id) }
        let chosen = ContextNote(scope: .area(finance.id), topic: "OutboundFlight",
                                 value: choice.pagedFixture ? Self.prefix + Self.tail : "airfare ChosenParagraph")
        let revision = try await service.store.update { state in
            state.app.areas = choice.pagedFixture ? [nearby, finance] : [finance]
            state.app.projects = choice.pagedFixture ? projects : []
            state.app.chats = [chat]
            var notes = [chosen]
            if choice.pagedFixture {
                notes += projects.enumerated().map { n, project in
                    ContextNote(scope: .project(project.id), topic: chosen.topic, value: "airfare UnopenedParagraph\(n)")
                }
            } else {
                notes.append(ContextNote(scope: .area(finance.id), topic: "InboundFlight", value: "airfare UnopenedParagraph"))
            }
            for var note in notes {
                note.eligible = true
                try state.editMemory(.init(state.contextRevision ?? 0, .save(note)), device: device)
            }
            return state.contextRevision ?? 0
        }
        let snapshot = await service.store.snapshot()
        if choice.pagedFixture { try #require(model.contextLength == window) }
        var consent = TurnSelection(revision: revision)
        consent.modelID = model.id
        consent.preferenceRevision = snapshot.app.settings.preferenceRevision
        consent.connectionID = model.connectionID
        consent.credentialRevision = snapshot.app.cloudConnection(for: model)?.credentialRevision
        consent.lookup = true
        let input = NewMessage(text: "Find my airfare in Finance", modelID: model.id, approveCloud: true,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, selection: choice.pagedFixture ? nil : consent,
            expectedRoute: try #require(ChatModelRoute(model, in: snapshot.app)), requestID: UUID())
        let observed = try await run(choice, input: input, service: service, chat: chat.id, device: device, model: model)
        let bodies = observed.bodies
        if !choice.pagedFixture {
            let directory = bodies[1]
            #expect(directory.contains("InboundFlight") && directory.contains("OutboundFlight"))
            #expect(directory.contains("read-only"))
        }
        #expect(bodies.allSatisfy { !$0.contains("UnopenedParagraph") })
        #expect(bodies.prefix(choice.searches + 1).allSatisfy { !$0.contains("ChosenParagraph") })
        #expect(bodies.last?.contains("ChosenParagraph") == (choice.opens > 0))
        if choice.opens == 0 { #expect(bodies.allSatisfy { !$0.contains("ChosenParagraph") }) }
        let beforeTail = choice == .continued ? 4 : bodies.count
        #expect(bodies.prefix(beforeTail).allSatisfy { !$0.contains("EndOfNote") })
        let delivered = choice == .seventh ? Self.prefix : chosen.value
        #expect(observed.references == (choice.opens == 0 ? [] : [delivered]))
        if let source = observed.source {
            #expect(source.id == chosen.id && source.area == finance.id && source.kind == .memory)
        }
        if subscription, let window {
            #expect(model.kind == .chatGPT)
            let planning = ContextBudget(model:model,purpose:.lookup)
            print("subscriptionLookup catalog=\(window) budget=\(planning.limit) choice=\(choice) sent=\(bodies.count) sources=\(observed.references.count)")
        }
    }

    private struct Observed {
        let bodies: [String]
        let references: [String]
        let source: WorkspaceSource?
    }

    private func run(_ choice: Choice, input: NewMessage, service: AidesService, chat: UUID, device: UUID,
                     model: ModelProfile) async throws -> Observed {
        let host = service.host
        let subscription = model.kind == .chatGPT
        _ = try await service.message(in: chat, input: input, deviceID: device)
        let claim = try #require(try await service.store.claimQueuedReply())
        let admitted = await service.store.snapshot()
        let pin = try #require(admitted.context.requests[claim.run.id])
        #expect(pin.connectionID == model.connectionID && pin.modelID == model.id && pin.contextLength == model.contextLength)
        if input.selection == nil { try #require(pin.permitsContinuedPlanning && pin.basis?.defaultTools == true) }
        #expect(pin.basis?.workspaceRead?.hasSearchTargets == (choice != .recentOnly))
        let wire = Wire()
        let client = ModelClient(exchange: { request in
            guard !subscription else { throw ModelExecutionError.unavailable }
            return try await wire.respond(request, choice: choice, model: model)
        }, exchangeLines: { request,receive in
            guard subscription else { throw ModelExecutionError.unavailable }
            let payload = try await wire.respond(request, choice: choice, model: model)
            let line = Data(#"data: {"type":"response.completed","response":"#.utf8) + payload.body + Data("}".utf8)
            try await receive(line)
            return line.count
        })
        let gateway = ModelGateway(host: host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: client)
        let audit = ReadAudit(ComponentRegistry(workspace: host.directory))
        let outcome = await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
            registry: audit.registry, useLoop: true).run()
        let bodies = await wire.bodies
        let final = await service.store.snapshot()
        try #require(outcome == .completed, "\(choice): \(final.runs.first?.error ?? "No reply")")
        // Each gateway call is followed by one new planning opportunity.
        // The explicit answer decision is followed only by the final reply.
        let planned = choice == .recentOnly ? 0 : choice.searches + choice.opens + 1
        try #require(bodies.count == planned + 1, "\(choice)")
        let references = await wire.references
        let delivered = try #require(references.last)

        let operations = audit.recorded.filter { ["search_workspace", "read_workspace"].contains($0.action) }
        #expect(operations.map(\.action) == Array(repeating: "search_workspace", count: choice.searches) +
            Array(repeating: "read_workspace", count: choice.opens))
        #expect(operations.allSatisfy { $0.scope.run == claim.run.id && $0.scope.attempt == claim.owner.attemptID &&
            $0.scope.device == device && $0.outcome == .completed })
        let trace = try #require(final.context.traces[claim.run.id])
        let used = trace.sources.filter { $0.location.workspaceSource != nil }
        try #require(used.count == (choice.opens > 0 ? 1 : 0))
        if let citation = used.first {
            let source = try #require(citation.location.workspaceSource)
            #expect(operations.compactMap(\.target) == Array(repeating: source.id, count: choice.opens))
            try final.validateWorkspaceSource(source, for: pin)
            let original = try #require(final.context.notes[source.id]?.value ??
                final.app.chats.first(where: { $0.id == chat })?.messages.first(where: { $0.id == source.id })?.text)
            let received = try final.receivedWorkspaceText(task: claim.run.id, key: citation.id, original: original)
            let projected = try #require(delivered.first)
            #expect(received.utf8.elementsEqual(projected.utf8))
        }
        let calls = final.context.calls.values.filter { $0.taskID == claim.run.id }
        #expect(calls.count == bodies.count)
        #expect(calls.filter { $0.purpose == .reply }.count == 1)
        #expect(calls.filter { $0.purpose == .lookup }.count == planned)
        #expect(calls.allSatisfy { $0.inputTokens == 18 && $0.outputTokens == 3 && $0.modelID == model.id &&
            $0.attemptID == claim.owner.attemptID && $0.dispatchedAt != nil && $0.receivedAt != nil })
        #expect(trace.calls == bodies.count && trace.inputTokens == 18 * bodies.count)
        #expect(final.app.metrics.inputTokens - admitted.app.metrics.inputTokens == 18 * bodies.count)
        #expect(final.app.metrics.outputTokens - admitted.app.metrics.outputTokens == 3 * bodies.count)
        return Observed(bodies: bodies, references: delivered, source: used.first?.location.workspaceSource)
    }
}
