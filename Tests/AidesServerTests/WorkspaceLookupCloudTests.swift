import AidesCore
@testable import AidesExecution
import Foundation
import Testing
@testable import AidesServer

/// Exercise the production request encoder. Both sources are ordinary,
/// approved for cloud use, and match the query. Only one may be opened.
struct WorkspaceLookupCloudTests {
    private actor Wire {
        var bodies = [String]()

        func respond(_ request: URLRequest, open: Bool) throws -> HTTPPayload {
            let body = String(decoding: try #require(request.httpBody), as: UTF8.self)
            bodies.append(body)
            let reply: String
            if !body.contains("search_workspace(query)") {
                reply = "Done."
            } else if bodies.count == 1 {
                reply = #"{"requests":[{"op":"search_workspace","query":"airfare"}]}"#
            } else if open && bodies.count == 2 {
                let title = try #require(body.range(of: "OutboundFlight"))
                let handle = try #require(body[..<title.lowerBound].matches(of: /w[0-9a-f]{12}/).last).output
                reply = #"{"requests":[{"op":"read_workspace","handle":"\#(handle)"}]}"#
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
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path,
                                          "AIDES_MODEL_CACHE_DIR": root.appending(path: "cache").path])
        let service = try await AidesService(host: host, cloudCatalog: { _, _ in [.init(id: "gpt-test", name: "Fixture")] })
        let device = try await service.pair(code: host.createInvite(), name: "Synthetic").deviceID
        let saved = try await service.saveCloudKey(.init(apiKey: "fixture-key", replace: false),
                                                   method: .openAIKey, deviceID: device)
        let connection = try #require(saved.cloudConnections?.first?.id)
        let enabled = try await service.enableCloudConnection(connection, deviceID: device)
        let model = try #require(enabled.chatModels.first)
        let finance = Area(name: "Finance", icon: .book, sortOrder: 0)
        let chat = Chat(title: "Home", role: .task)
        let revision = try await service.store.update { state in
            state.app.areas = [finance]
            state.app.chats = [chat]
            for (title, marker) in [("OutboundFlight", "ChosenParagraph"), ("InboundFlight", "UnopenedParagraph")] {
                var note = ContextNote(scope: .area(finance.id), topic: title, value: "airfare \(marker)")
                note.eligible = true
                try state.editMemory(.init(state.contextRevision ?? 0, .save(note)), device: device)
            }
            return state.contextRevision ?? 0
        }
        var consent = TurnSelection(revision: revision)
        consent.modelID = model.id
        consent.connectionID = connection
        consent.credentialRevision = enabled.cloudConnection(for: model)?.credentialRevision
        consent.lookup = true
        let input = NewMessage(text: "Find my airfare in Finance", modelID: model.id, approveCloud: true,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, selection: consent)
        _ = try await service.message(in: chat.id, input: input, deviceID: device)
        let claim = try #require(try await service.store.claimQueuedReply())
        let wire = Wire()
        let client = ModelClient(exchange: { try await wire.respond($0, open: open) },
                                 exchangeLines: { _, _ in throw ModelExecutionError.unavailable })
        let gateway = ModelGateway(host: host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: client)
        let outcome = await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
            registry: ComponentRegistry(workspace: host.directory), useLoop: true).run()
        let bodies = await wire.bodies
        try #require(outcome == .completed && bodies.count >= 3)
        let directory = bodies[1]
        #expect(directory.contains("InboundFlight") && directory.contains("OutboundFlight"))
        #expect(directory.contains("read-only"))
        #expect(bodies.allSatisfy { !$0.contains("UnopenedParagraph") })
        #expect(bodies.prefix(2).allSatisfy { !$0.contains("ChosenParagraph") })
        #expect(bodies.last?.contains("ChosenParagraph") == open)
        if !open { #expect(bodies.allSatisfy { !$0.contains("ChosenParagraph") }) }
        let final = await service.store.snapshot()
        let used = final.context.traces[claim.run.id]?.sources.compactMap(\.location.workspaceSource)
        #expect(used?.count == (open ? 1 : 0))
    }
}
