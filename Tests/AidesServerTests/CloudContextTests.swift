import AidesCore
@testable import AidesExecution
import Foundation
import Testing
@testable import AidesServer

@Suite struct CloudContextTests {
    private actor Responses {
        var bodies = [String]()
        func receive(_ request: URLRequest) throws -> HTTPPayload {
            let data = try #require(request.httpBody)
            let body = String(decoding: data, as: UTF8.self)
            bodies.append(body)
            #expect(!body.contains("LOCAL-ONLY"))
            #expect(!body.contains("fixture-key"))
            #expect(!body.contains("tools"))
            #expect(body.components(separatedBy: "Review the fixture").count == 2)
            let replies = [
                #"{"requests":[{"op":"search_resources","handle":"r1","query":"Offline"}]}"#,
                #"{"action":"answer"}"#,
                "Final [R1]"
            ]
            let reply = replies[min(2, bodies.count - 1)]
            let json: [String: Any] = ["status": "completed", "output": [
                ["type":"message", "role":"assistant", "content":[["type":"output_text", "text":reply]]]
            ], "usage": ["input_tokens": 101, "output_tokens": 3]]
            return HTTPPayload(statusCode: 200, body: try JSONSerialization.data(withJSONObject: json))
        }
    }

    @Test(arguments: ["approved", "revoked", "cancelled", "changedKey", "lateCancellation", "unrelated", "unusedMissing", "requiredMissing", "replaced"])
    func checksActualPayloadOnEachDispatch(_ mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try Host(environment: ["AIDES_DATA_DIR": root.path])
        let service = try await AidesService(host: host, cloudCatalog: { _, _ in [.init(id: "gpt-test", name: "Fixture")] })
        let device = try await service.pair(code: host.createInvite(), name: "Owner").deviceID
        let saved = try await service.saveCloudKey(.init(apiKey: "fixture-key", replace: false), method: .openAIKey, deviceID: device)
        let id = try #require(saved.cloudConnections?.first?.id)
        let enabled = try await service.enableCloudConnection(id, deviceID: device)
        let model = try #require(enabled.chatModels.first)
        let learning = Area(name: "Learning", icon: .book, sortOrder: 1)
        let area = Area(name: "Coding", icon: .book, sortOrder: 0)
        let chat = Chat(title: "Test", role: .task, areaID: area.id)
        let registry = ComponentRegistry(workspace: host.directory)
        let bytes = Data("Offline evidence".utf8)
        let doc = try await service.store.update { state -> LibraryDocument in
            state.app.areas = [area, learning]
            state.app.chats = [chat]
            try registry.install(LocalImport(at: ComponentTests.library), state: &state)
            var binding = ComponentBinding(area: area.id, component: "library", kind: .connector, entry: "documents")
            binding.eligible = true
            try state.bind(binding)
            let doc = LibraryDocument(binding: binding.id, name: "Standard.md", digest: LocalImport.digest(bytes), version: 1)
            try LocalImport.makeDirectory(registry.file(doc.id).deletingLastPathComponent())
            try bytes.write(to: registry.file(doc.id))
            state.documents = [doc]
            try state.editMemory(.init(0, .save(.init(scope: .area(area.id), type: .instruction, value: "LOCAL-ONLY"))), device: device)
            return doc
        }
        var consent = TurnSelection(revision: 1)
        consent.approved = [doc.id]
        if mode == "unusedMissing" {
            // Eligible and approved for discovery. Neither required nor read.
            let unused = Data("unused".utf8)
            let extra = LibraryDocument(binding: doc.binding, name: "Unrelated.md",
                                        digest: LocalImport.digest(unused), version: 1)
            try unused.write(to: registry.file(extra.id))
            try await service.store.update { state in
                state.documents?.append(extra)
            }
            consent.approved.append(extra.id)
        }
        if mode == "requiredMissing" { consent.documents = [doc.id] }
        consent.modelID = model.id
        consent.connectionID = id
        consent.credentialRevision = enabled.cloudConnection(for: model)?.credentialRevision
        consent.lookup = true
        let input = NewMessage(text: "Review the fixture", modelID: model.id, approveCloud: true, cloudPreferenceRevision: nil,
            computerObservation: nil, attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil, selection: consent)
        let queued = try await service.message(in: chat.id, input: input, deviceID: device)
        let work = try #require(queued.tasks.first)
        if mode == "unusedMissing" {
            let extraID = try #require(consent.approved.last)
            try FileManager.default.moveItem(at: registry.file(extraID), to: root.appending(path: "offline-copy"))
        }
        if mode == "requiredMissing" {
            try FileManager.default.moveItem(at: registry.file(doc.id), to: root.appending(path: "missing"))
        }
        let recorder = Responses()
        let client = ModelClient(exchange: { request in
            let payload = try await recorder.receive(request)
            switch mode {
            case "replaced":
                if await recorder.bodies.count == 2 {
                    try Data("Replacement".utf8).write(to: registry.file(doc.id))
                }
            case "unrelated":
                if await recorder.bodies.count == 1 {
                    try await service.store.update { state in
                        let note = ContextNote(scope: .area(learning.id), value: "Lecture notes")
                        try state.editMemory(.init(1, .save(note)), device: device)
                    }
                }
            case "revoked":
                try await service.store.update { state in
                    try state.editContext(1, device: device)
                    state.bindings?.removeAll()
                }
            case "lateCancellation":
                // The transport can complete after a second client has cancelled an in-flight final call.
                if await recorder.bodies.count == 3 {
                    _ = try await service.cancelTask(work.id)
                }
            case "cancelled": _ = try await service.cancelTask(work.id)
            case "changedKey":
                _ = try await service.saveCloudKey(.init(apiKey: "rotated-key", replace: true), method: .openAIKey, deviceID: device)
            default: break
            }
            return payload
        }, exchangeLines: { _, _ in throw ModelExecutionError.unavailable })
        let runner = JobRunner(host: host, store: service.store, chatGPT: service.chatGPT, localModels: service.localModels, client: client)
        let queue = Task { await runner.start() }
        for _ in 0..<200 {
            if let status = await service.store.snapshot().app.tasks.first?.status, status != .running && status != .queued { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        queue.cancel()
        await queue.value
        let final = await service.store.snapshot()
        let bodies = await recorder.bodies
        if ["approved", "unrelated", "unusedMissing"].contains(mode) {
            #expect(final.app.tasks.first?.status == .completed)
            #expect(!bodies.contains { $0.contains("Lecture notes") })
            #expect(bodies.count == 3)
            #expect(bodies.first?.contains("Standard.md") == true)
            #expect(bodies.last?.contains("Offline evidence") == true)
            #expect(bodies.last?.contains("search_resources") == false)
            #expect(final.app.chats.first?.messages.map(\.text) == ["Review the fixture", "Final [R1]"])
            #expect(final.context.traces[work.id]?.inputTokens == 303)
            #expect(final.app.metrics.requests == 3)
            #expect(final.context.requests[work.id]?.lookupCount == 2)
            #expect(final.app.metrics.inputTokens == 303)
            #expect(final.app.metrics.outputTokens == 9)
        } else {
            let expected = ["lateCancellation": 3, "requiredMissing": 0, "replaced": 2][mode] ?? 1
            #expect(bodies.count == expected)
            #expect((final.context.requests[work.id]?.lookupCount ?? 0) == min(2, expected))
            #expect(final.app.tasks.first?.status == (["lateCancellation", "cancelled"].contains(mode) ? .cancelled : .waiting))
            if mode == "lateCancellation" {
                #expect(final.app.tasks.first?.status == .cancelled)
                #expect(final.context.requests[work.id]?.lookupCount == 2)
                #expect(final.context.traces[work.id] == nil)
            }
            #expect(final.app.chats.first?.messages.count == 1)
            #expect(final.context.summaries[work.id] == nil)
        }
    }
}
