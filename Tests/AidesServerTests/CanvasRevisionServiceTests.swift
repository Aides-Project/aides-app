import AidesCore
@testable import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct CanvasRevisionServiceTests {
    private struct Fixture: Sendable {
        let service: AidesService
        let a: CanvasPeer
        let b: CanvasPeer
        let original: ArtifactAccess

        func request(_ action: CanvasRevisionRequest.Action, _ source: ArtifactAccess,
                     _ base: ArtifactAccess? = nil, parameters: [String: ComponentJSON] = [:]) -> CanvasRevisionRequest {
            .init(action: action, workspaceID: original.workspaceID, chatID: original.chatID, areaID: nil, projectID: nil,
                  source: source, base: base, parameters: parameters, chinese: false)
        }

        func document(_ access: ArtifactAccess, peer: CanvasPeer) async throws -> CanvasDocument {
            let data = try await service.authorizedArtifact(access, deviceID: peer.device).data
            return try CanvasDocument.decode(data, validators: .standard)
        }
    }

    private func fixture(_ root: URL) async throws -> Fixture {
        let host = try Host(environment: ["AIDES_DATA_DIR": root.appending(path: "data").path,
                                          "AIDES_MODEL_CACHE_DIR": root.appending(path: "weights").path])
        let service = try await AidesService(host: host, cloudCatalog: { _, _ in [.init(id: "gpt-test", name: "Test")] })
        func pair(_ label: String) async throws -> CanvasPeer {
            let account = try await service.pair(code: host.createInvite(), name: label)
            return .init(device: account.deviceID, credentialHash: Host.digest(account.token))
        }
        let a = try await pair("PRIVATE-PEER")
        let b = try await pair("SECOND-PEER")
        let chat = Chat(title: "Scratch", role: .task)
        let workspace = try #require(await service.store.snapshot().workspaceID)
        try await service.store.update { state in
            state.app.chats = [chat]
            state.app.settings.preference = "HIDDEN-PREFERENCE"
            state.revise()
        }
        let work = CanvasWork(title: "SourceExample", purpose: "Example", summary: "Compute", interaction: "Choose",
                              controls: [.init(id: "n", kind: .number, label: "n", min: 0, max: 10)],
                              initialState: .object(["n": .number(1)]), script: "return {state};")
        let document = CanvasDocument(work: work, snapshot: .init(basis: .example, scope: "Do not transfer",
                                      capturedAt: .now, input: .object([:])),
                                      savedState: .object(["n": .number(2), "result": .string("HIDDEN-RESULT")]))
        let request = CanvasRevisionRequest(action: .importCopy, workspaceID: workspace, chatID: chat.id,
                                            areaID: nil, projectID: nil, imported: try document.encoded(), chinese: true)
        let decoded = try canvasRevisionRequest(JSONEncoder().encode(request))
        let original = try await service.reviseCanvas(decoded, peer: a) { _ in
            throw CanvasRunnerError.failed // opening an import must not run it
        }
        return .init(service: service, a: a, b: b, original: original)
    }

    @Test func immutableVersionsConflictsAndPairedSync() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await fixture(root)
        let service = f.service
        let origin = f.original
        let cursor = try await service.bootstrap(deviceID: f.b.device).cursor
        let save = f.request(.save, origin, origin, parameters: ["n": .number(4)])
        let runner: CanvasSessions.Runner = { CanvasFrame(state: $0.state) }
        let latest = try await service.reviseCanvas(save, peer: f.a, runner: runner)
        #expect(latest.reference.revision == 2 && latest.reference.id == origin.reference.id)
        #expect(latest.messageID != origin.messageID)
        let page = try await service.changes(after: cursor, deviceID: f.b.device, timeout: .zero)
        #expect(page.reset || page.commits.last?.invalidate == true)
        let projection = try await ChatProjection.$enabled.withValue(true) {
            try await service.bootstrap(deviceID: f.b.device).state
        }
        #expect(projection.chats.first?.messages.compactMap { $0.presentation?.blocks.first?.artifact }
                == [origin.reference, latest.reference])
        #expect(try await f.document(origin, peer: f.b).savedState?["n"] == .number(2))
        #expect(try await f.document(latest, peer: f.b).savedState?["n"] == .number(4))
        await #expect(throws: ArtifactFileError.conflict) {
            try await service.reviseCanvas(save, peer: f.b, runner: runner)
        }
        let restore = f.request(.restore, origin, latest)
        let restored = try await service.reviseCanvas(restore, peer: f.b, runner: runner)
        #expect(restored.reference.revision == 3 && restored.reference.id == origin.reference.id)
        let old = try await f.document(origin, peer: f.a)
        #expect(try await f.document(restored, peer: f.a) == old)
        let branch = f.request(.branch, latest)
        let copy = try await service.reviseCanvas(branch, peer: f.a, runner: runner)
        #expect(copy.reference.revision == 1 && copy.reference.id != origin.reference.id)
        let reopened = try await AidesService(host: service.host)
        #expect(try await reopened.authorizedArtifact(latest, deviceID: f.a.device).format == .canvas)
        #expect(await reopened.store.snapshot().artifacts.count == 4)
    }

    @Test func failedTrialAndLateRevocationCannotPublish() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await fixture(root)
        let request = f.request(.save, f.original, f.original)
        await #expect(throws: (any Error).self) {
            try await f.service.reviseCanvas(request, peer: f.a) { _ in CanvasFrame(state: .object([:])) }
        }
        await #expect(throws: (any Error).self) {
            try await f.service.reviseCanvas(f.request(.adopt, f.original, f.original), peer: f.a)
        }
        await #expect(throws: (any Error).self) {
            try await f.service.reviseCanvas(request, peer: f.a) { invocation in
                _ = try await f.service.revoke(f.a.device, deviceID: f.b.device)
                return .init(state: invocation.state)
            }
        }
        let current = await f.service.store.snapshot()
        #expect(current.artifacts.count == 1 && current.app.chats.first?.messages.count == 1)
    }

    @Test(arguments: [false, true])
    func followUpIsolatedToChosenSourceAndConfirmedModel(cloud: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await fixture(root)
        let service = f.service
        let model: ModelProfile
        let library: LocalModelLibrary
        if cloud {
            let saved = try await service.saveCloudKey(.init(apiKey: "fixture-key", replace: false),
                                                       method: .openAIKey, deviceID: f.a.device)
            let id = try #require(saved.cloudConnections?.first?.id)
            let enabled = try await service.enableCloudConnection(id, deviceID: f.a.device)
            model = try #require(enabled.chatModels.first { $0.kind == .openAI })
            library = service.localModels
        } else {
            library = try await ReviewTestLibrary(root: root, store: service.store).library
            model = try #require(await service.store.snapshot().app.models.first { $0.kind == .mlx && $0.canRun })
        }
        let state = await service.store.snapshot()
        let route = try #require(ChatModelRoute(model, in: state.app))
        var selection = TurnSelection(revision: state.contextRevision ?? 0)
        selection.modelID = route.modelID
        selection.connectionID = route.connectionID
        selection.credentialRevision = route.credentialRevision
        selection.canvasRevision = .init(source: f.original, parameters: ["n": .number(7)])
        let input = NewMessage(text: "Change the title", modelID: model.id, approveCloud: cloud,
                               cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                               toolkitResourceID: nil, toolkitMailAccountID: nil, selection: selection, expectedRoute: route)
        _ = try await ChatProjection.$enabled.withValue(true) {
            try await service.message(in: f.original.chatID, input: input, deviceID: f.a.device)
        }
        let claim = try #require(try await service.store.claimQueuedReply())
        @Sendable func answer(_ instructions: String, _ wire: String) throws -> String {
            #expect(!instructions.contains("SourceExample"))
            #expect(wire.contains("SourceExample") && wire.contains("parameters"))
            for forbidden in ["HIDDEN-RESULT", "HIDDEN-PREFERENCE", "PRIVATE-PEER", f.original.reference.id.uuidString] {
                #expect(!wire.contains(forbidden))
            }
            let header = try #require(instructions.split(separator: "\n").first { $0.hasPrefix("AIDES-PRESENTATION/1 ") })
            return String(header) + "\n" + #"""
            {"summary":"Updated draft","blocks":[{"kind":"canvas","fallback":"Try the draft","payload":{
              "version":1,"title":"New title","purpose":"Example","summary":"Updated","interaction":"Choose",
              "controls":[{"id":"n","kind":"number","label":"Number","min":0,"max":10}],
              "initialState":{"n":7},"script":"return {state};"}}]}
            """#
        }
        let client = ModelClient(exchange: { request in
            #expect(cloud)
            let bytes = try #require(request.httpBody)
            let body = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            let result = try answer(try #require(body["instructions"] as? String), String(decoding: bytes, as: UTF8.self))
            let response: [String: Any] = ["status": "completed", "output": [
                ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": result]]]
            ], "usage": ["input_tokens": 13, "output_tokens": 42]]
            return HTTPPayload(statusCode: 200, body: try JSONSerialization.data(withJSONObject: response))
        }, exchangeLines: { _, _ in throw ModelExecutionError.unavailable }, localGenerate: { request, _, _ in
            #expect(!cloud && request.context.localOnly)
            let result = try answer(request.context.applicationInstructions, request.context.reviewableText())
            return ModelOutput(text: result, inputTokens: 13, outputTokens: 42)
        })
        let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: library, client: client)
        let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                   registry: ComponentRegistry(workspace: service.host.directory))
        let status = await runtime.run()
        let result = await service.store.snapshot()
        try #require(status == .completed, "\(result.runs.first?.error ?? "No reply")")
        #expect(result.context.traces[claim.run.id]?.restricted == true)
        let draft = try #require(result.artifacts.values.first { $0.messageID == claim.run.id })
        let access = ArtifactAccess(workspaceID: draft.workspaceID, areaID: nil, chatID: draft.chatID,
                                    messageID: draft.messageID, reference: draft.ref, purpose: .edit)
        #expect(draft.ref.id != f.original.reference.id && draft.ref.revision == 1)
        #expect(result.canvasParent(access, peer: f.b) == f.original)
        let next = try await service.reviseCanvas(f.request(.adopt, access, f.original), peer: f.b) { .init(state: $0.state) }
        #expect(next.reference.id == f.original.reference.id && next.reference.revision == 2)
        #expect(try await f.document(next, peer: f.a).work.title == "New title")
        #expect(try await f.document(f.original, peer: f.a).work.title == "SourceExample")
    }
}

extension CanvasRevisionServiceTests {
    @Test func competingWriterDuringTrialCannotDisplaceTheWinner() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await fixture(root)
        let first = f.request(.save, f.original, f.original, parameters: ["n": .number(8)])
        let second = f.request(.save, f.original, f.original, parameters: ["n": .number(5)])
        // The second writer commits between first writer's initial check and
        // compare-and-swap. No timing assumption or shared mutable test state.
        await #expect(throws: ArtifactFileError.conflict) {
            try await f.service.reviseCanvas(first, peer: f.a) { candidate in
                _ = try await f.service.reviseCanvas(second, peer: f.b) { .init(state: $0.state) }
                return .init(state: candidate.state)
            }
        }
        let state = await f.service.store.snapshot()
        #expect(state.artifacts.count == 2)
        let winner = try #require(state.artifacts.values.first { $0.ref.revision == 2 })
        let bytes = try ArtifactFiles(directory: f.service.host.directory).read(winner)
        #expect(try CanvasDocument.decode(bytes).savedState?["n"] == .number(5))
        #expect(state.app.chats.first?.messages.last?.id == winner.messageID)
    }

    @Test func rejectUnscopedWritesAndHiddenFields() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await fixture(root)
        let wrong = CanvasRevisionRequest(action: .branch, workspaceID: UUID(), chatID: f.original.chatID,
                                          areaID: nil, projectID: nil, source: f.original, chinese: false)
        await #expect(throws: ArtifactFileError.unavailable) {
            try await f.service.reviseCanvas(wrong, peer: f.a) { .init(state: $0.state) }
        }
        let forged = CanvasPeer(device: f.b.device, credentialHash: f.a.credentialHash)
        await #expect(throws: ArtifactFileError.unavailable) {
            try await f.service.reviseCanvas(f.request(.branch, f.original), peer: forged) { .init(state: $0.state) }
        }
        let request = f.request(.save, f.original, f.original)
        let encoded = String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
        for field in [#""script":"return {state};","#, #""action":"save","#, #""client":"other","#] {
            let illegal = "{" + field + encoded.dropFirst()
            #expect(throws: (any Error).self) { try canvasRevisionRequest(Data(illegal.utf8)) }
        }
        #expect(await f.service.store.snapshot().artifacts.count == 1)
    }
}
