import AidesCore
@testable import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct CanvasInputChatTests {
    /// Real user-message admission, connector reads, policy, provider encoding,
    /// task execution, paired artifact access and cleanup. HTTPS is intercepted.
    @Test(.timeLimit(.minutes(1)))
    func approvedCSVReachesCanvasButNeverTheCloudRequest() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try Host(environment: ["AIDES_DATA_DIR": root.appending(path: "store").path,
                                          "AIDES_MODEL_CACHE_DIR": root.appending(path: "weights").path])
        let service = try await AidesService(host: host, cloudCatalog: { _, _ in [.init(id: "gpt-test", name: "Fixture")] })
        let sender = try await service.pair(code: host.createInvite(), name: "Sender").deviceID
        let viewer = try await service.pair(code: host.createInvite(), name: "Viewer").deviceID
        let saved = try await service.saveCloudKey(.init(apiKey: "fixture-key", replace: false),
                                                   method: .openAIKey, deviceID: sender)
        let key = try #require(saved.cloudConnections?.first?.id)
        let enabled = try await service.enableCloudConnection(key, deviceID: sender)
        let model = try #require(enabled.chatModels.first { $0.kind == .openAI })
        let registry = ComponentRegistry(workspace: host.directory)
        let area = Area(name: "Synthetic", icon: .book, sortOrder: 0)
        let chat = Chat(title: "Test", role: .task, areaID: area.id)
        let bytes = Data("category,total\nSecretCategory,839.72\nOther,25".utf8)
        try await service.store.update { state in
            state.app.areas = [area]
            state.app.chats = [chat]
            try registry.install(LocalImport(at: ComponentTests.library), state: &state)
            var connector = ComponentBinding(area: area.id, component: try #require(state.installed?.keys.first),
                                             kind: .connector, entry: "documents")
            connector.eligible = true
            try state.bind(connector)
            let doc = LibraryDocument(binding: connector.id, name: "HiddenTotals.csv",
                                      digest: LocalImport.digest(bytes), version: 1)
            try LocalImport.makeDirectory(registry.file(doc.id).deletingLastPathComponent())
            try bytes.write(to: registry.file(doc.id))
            state.documents = [doc]
        }
        let state = await service.store.snapshot()
        let page = OperationGateway(registry: registry)
        let options = try page.options(OptionsRequest(chat), device: sender, in: state)
        let option = try #require(options.options().first { $0.kind == .reference })
        let preview = try page.preview(OptionsRequest(chat), target: option.id, revision: String(options.scope.revision),
                                       device: sender, in: state)
        #expect(preview.contains("SecretCategory") && option.eligible)
        var selection = TurnSelection(revision: options.scope.revision)
        selection.modelID = model.id
        selection.connectionID = key
        selection.credentialRevision = state.app.cloudConnection(for: model)?.credentialRevision
        selection.approved = [option.id]
        selection.documents = [option.id]
        selection.canvasSummary = .init(documentID: option.id, version: try #require(option.version),
                                         bindingID: try #require(option.canvasBindingID))
        let message = NewMessage(text: "Make an interactive dashboard using this approved summary.",
                                 modelID: model.id, approveCloud: true, cloudPreferenceRevision: nil,
                                 computerObservation: nil, attachments: nil, toolkitResourceID: nil,
                                 toolkitMailAccountID: nil, selection: selection)
        _ = try await service.message(in: chat.id, input: message, deviceID: sender)
        let claim = try #require(try await service.store.claimQueuedReply())
        let client = ModelClient(exchange: { request in
            let data = try #require(request.httpBody)
            let wire = String(decoding: data, as: UTF8.self)
            for forbidden in ["SecretCategory", "839.72", "HiddenTotals.csv", option.id.uuidString, sender.uuidString] {
                #expect(!wire.contains(forbidden))
            }
            #expect(wire.contains("Values withheld"))
            let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let instructions = try #require(body["instructions"] as? String)
            let lines = instructions.split(separator: "\n")
            let header = try #require(lines.first { $0.hasPrefix("AIDES-PRESENTATION/1 ") })
            let line = try #require(lines.first { $0.hasPrefix("Allowed source tokens: ") })
            let token = line.dropFirst("Allowed source tokens: ".count).dropLast()
            let text = String(header) + "\n" + #"""
            {"summary":"Change the filter.","blocks":[{"kind":"canvas","fallback":"Explore","source":"\#(token)",
              "payload":{"version":1,"title":"Filter","purpose":"Filter","summary":"Use the slider",
                "interaction":"Slide","controls":[{"id":"n","kind":"slider","label":"Threshold","min":0,"max":100}],
                "initialState":{"n":0,"rows":[]},"script":"if(event)state.n=event.value;state.rows=input.rows.filter(r=>r[1]>=state.n);return {state};"}}]}
            """#
            let response: [String: Any] = ["status": "completed", "output": [
                ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": text]]]
            ], "usage": ["input_tokens": 100, "output_tokens": 42]]
            return HTTPPayload(statusCode: 200, body: try JSONSerialization.data(withJSONObject: response))
        }, exchangeLines: { _, _ in throw ModelExecutionError.unavailable })
        let gateway = ModelGateway(host: host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: client)
        let status = await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(), registry: registry).run()
        let result = await service.store.snapshot()
        try #require(status == .completed, "\(result.runs.first?.error ?? "missing reply")")
        #expect(result.app.metrics.requests == 1)
        let ref = try #require(result.app.chats.first?.messages.last?.presentation?.blocks.first?.artifact)
        let access = ArtifactAccess(workspaceID: options.scope.workspaceID, areaID: area.id, chatID: chat.id,
                                    messageID: claim.run.id, reference: ref, purpose: .run)
        let download = try await service.authorizedArtifact(access, deviceID: viewer)
        let document = try CanvasDocument.decode(download.data, validators: .standard)
        #expect(document.snapshot.input["rows"]?.arrayValue?.first == .array([.string("SecretCategory"),.number(839.72)]))
        try await service.store.update { current in
            current.bindings?.removeAll { $0.id == option.canvasBindingID }
            current.pruneUnownedArtifacts()
        }
        await #expect(throws: (any Error).self) { try await service.authorizedArtifact(access, deviceID: viewer) }
    }
}
