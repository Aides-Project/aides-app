import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

/// Synthetic provider answers. No application code maps a question to a work.
struct ChatCanvasScenario: Decodable, Sendable {
    let question: String
    let followup: String
    let payload: CanvasWork
    let events: [CanvasEvent]
    let input: ComponentJSON?

    static let names = ["mortgage", "fourier", "orbit", "website", "dashboard", "kiln"]

    static func load(_ name: String) throws -> Self {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/ChatCanvasScenarios")
        let bytes = try Data(contentsOf: folder.appending(path: name + ".json"))
        return try JSONDecoder().decode(Self.self, from: bytes)
    }

    func revised() throws -> CanvasWork {
        let defaults = String(decoding: try JSONEncoder().encode(payload.initialState), as: UTF8.self)
        let script = """
        if(event?.id === "resetAll"){state=\(defaults);event=null;}
        """ + "\n" + payload.script
        return CanvasWork(title: payload.title, purpose: payload.purpose, summary: payload.summary,
                          interaction: payload.interaction + " · 恢复默认参数",
                          controls: payload.controls + [.init(id: "resetAll", kind: .button, label: "恢复默认参数")],
                          initialState: payload.initialState, script: script, html: payload.html, css: payload.css,
                          svg: payload.svg, drawing: payload.drawing, scene: payload.scene)
    }

    /// Use a real library binding for the dashboard. The schema-only turn
    /// must never send category names or raw values to the model.
    func seed(_ service: AidesService, title: String) async throws -> Chat {
        let area = Area(name: "Studio", icon: .book, sortOrder: 0)
        let chat = Chat(title: title, role: .task, areaID: input == nil ? nil : area.id)
        let registry = ComponentRegistry(workspace: service.host.directory)
        try await service.store.update { state in
            state.app.chats.append(chat)
            if input != nil {
                state.app.areas.append(area)
                try registry.install(LocalImport(at: ComponentTests.library), state: &state)
                var binding = ComponentBinding(area: area.id, component: try #require(state.installed?.keys.first),
                                               kind: .connector, entry: "documents")
                binding.eligible = true
                try state.bind(binding)
                let bytes = Data("category,total\nGreenware,22\nBiscuit,55\nGlaze,9\nGlaze,81".utf8)
                let doc = LibraryDocument(binding: binding.id, name: "Studio.csv",
                                          digest: LocalImport.digest(bytes), version: 1)
                try LocalImport.makeDirectory(registry.file(doc.id).deletingLastPathComponent())
                try bytes.write(to: registry.file(doc.id))
                state.documents = [doc]
            }
            state.revise()
        }
        return chat
    }

    func turn(service: AidesService, chat: Chat, sender: UUID, model: ModelProfile,
              parent: ArtifactAccess? = nil, submit: (NewMessage) async throws -> Void) async throws -> ArtifactAccess {
        let state = await service.store.snapshot()
        let registry = ComponentRegistry(workspace: service.host.directory)
        let route = try #require(ChatModelRoute(model, in: state.app))
        var selection = TurnSelection(revision: state.contextRevision ?? 0)
        selection.modelID = route.modelID
        selection.connectionID = route.connectionID
        selection.credentialRevision = route.credentialRevision
        if input != nil {
            let page = OperationGateway(registry: registry)
            let options = try page.options(OptionsRequest(chat), device: sender, in: state)
            let source = try #require(options.options().first { $0.kind == .reference })
            let preview = try page.preview(OptionsRequest(chat), target: source.id,
                revision: String(options.scope.revision), device: sender, in: state)
            try #require(preview.contains("Greenware") && source.eligible)
            selection.approved = [source.id]
            selection.documents = [source.id]
            selection.canvasSummary = .init(documentID: source.id, version: try #require(source.version),
                                            bindingID: try #require(source.canvasBindingID), allowExport: true)
        } else if let parent {
            selection.canvasRevision = .init(source: parent)
        }
        let text = parent == nil ? question : followup
        let answer = try parent == nil ? payload : revised()
        let message = NewMessage(text: text, modelID: model.id, approveCloud: true, cloudPreferenceRevision: nil,
                                 computerObservation: nil, attachments: nil, toolkitResourceID: nil,
                                 toolkitMailAccountID: nil, selection: selection, expectedRoute: route)
        try await submit(message)
        let claim = try #require(try await service.store.claimQueuedReply())
        let client = ModelClient(exchange: { request in
            let data = try #require(request.httpBody)
            let wire = String(decoding: data, as: UTF8.self)
            let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let instructions = try #require(body["instructions"] as? String)
            let lines = instructions.split(separator: "\n")
            let header = try #require(lines.first { $0.hasPrefix("AIDES-PRESENTATION/1 ") })
            try #require(wire.contains(text))
            var block: [String: Any] = ["kind": "canvas", "fallback": answer.summary,
                                        "payload": try JSONSerialization.jsonObject(with: JSONEncoder().encode(answer))]
            if input != nil {
                try #require(wire.contains("Values withheld"))
                for value in ["Greenware", "Biscuit", "Glaze", "Studio.csv"] { #expect(!wire.contains(value)) }
                let prefix = "Allowed source tokens: "
                let token = try #require(lines.first { $0.hasPrefix(prefix) })
                block["source"] = String(token.dropFirst(prefix.count).dropLast())
            } else if let parent {
                #expect(wire.contains(payload.title) && wire.contains("parameters"))
                #expect(!wire.contains(parent.reference.id.uuidString))
            }
            let proposal = try JSONSerialization.data(withJSONObject: ["summary": answer.summary, "blocks": [block]])
            let result = String(header) + "\n" + String(decoding: proposal, as: UTF8.self)
            let response: [String: Any] = ["status": "completed", "output": [
                ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": result]]]
            ], "usage": ["input_tokens": 100, "output_tokens": 42]]
            return HTTPPayload(statusCode: 200, body: try JSONSerialization.data(withJSONObject: response))
        }, exchangeLines: { _, _ in throw ModelExecutionError.unavailable })
        let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: client)
        let result = await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(), registry: registry).run()
        let current = await service.store.snapshot()
        try #require(result == .completed, "\(current.runs.first?.error ?? "No reply")")
        let record = try #require(current.artifacts.values.first { $0.messageID == claim.run.id && $0.format == .canvas })
        let access = ArtifactAccess(workspaceID: record.workspaceID, areaID: record.areaID, chatID: chat.id,
                                    messageID: claim.run.id, reference: record.ref, purpose: input == nil ? .edit : .display)
        let download = try await service.authorizedArtifact(access, deviceID: sender)
        let document = try CanvasDocument.decode(download.data, validators: .standard)
        #expect(document.work == answer)
        #expect(document.snapshot.input == (input ?? .object([:])))
        return access
    }
}

struct ChatCanvasScenarioTests {
    @Test(arguments: ChatCanvasScenario.names)
    func questionThenFollowupPreservesOriginal(_ name: String) async throws {
        let sample = try ChatCanvasScenario.load(name)
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try Host(environment: ["AIDES_DATA_DIR": root.appending(path: "store").path,
                                          "AIDES_MODEL_CACHE_DIR": root.appending(path: "weights").path])
        let service = try await AidesService(host: host, cloudCatalog: { _, _ in [.init(id: "gpt-test", name: "Fixture")] })
        let a = try await service.pair(code: host.createInvite(), name: "Sender")
        let b = try await service.pair(code: host.createInvite(), name: "Viewer")
        let saved = try await service.saveCloudKey(.init(apiKey: "fixture-key", replace: false),
                                                   method: .openAIKey, deviceID: a.deviceID)
        let key = try #require(saved.cloudConnections?.first?.id)
        let enabled = try await service.enableCloudConnection(key, deviceID: a.deviceID)
        let model = try #require(enabled.chatModels.first { $0.kind == .openAI })
        let chat = try await sample.seed(service, title: name)
        for event in sample.events { try sample.payload.validate(event: event, after: event.sequence - 1) }
        func ask(_ sender: UUID, parent: ArtifactAccess?) async throws -> ArtifactAccess {
            try await sample.turn(service: service, chat: chat, sender: sender, model: model, parent: parent) { message in
                _ = try await ChatProjection.$enabled.withValue(true) {
                    try await service.message(in: chat.id, input: message, deviceID: sender)
                }
            }
        }
        let original = try await ask(a.deviceID, parent: nil)
        let draft = try await ask(b.deviceID, parent: original)
        #expect(original.reference.id != draft.reference.id)
        let download = try await service.authorizedArtifact(original, deviceID: b.deviceID)
        #expect(try CanvasDocument.decode(download.data, validators: .standard).work == sample.payload)
        let state = await service.store.snapshot()
        #expect(state.app.metrics.requests == 2)
        let peer = CanvasPeer(device: a.deviceID, credentialHash: Host.digest(a.token))
        #expect(state.canvasParent(draft, peer: peer) == (sample.input == nil ? original : nil))
    }
}
