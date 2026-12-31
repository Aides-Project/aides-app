import AidesCore
@testable import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct ProjectToolCloudTests {
    @Test(arguments: ["approved", "withheld", "guess"])
    func cloudNeverReceivesProjectData(_ scenario: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await f.registerResourceHost()
        let file = f.folder.appending(path: "notes.md")
        let original = "PrivateMarker\ntitle: Monday\r\nDraft from the host"
        try Data(original.utf8).write(to: file)
        let service = try await AidesService(host: f.service.host, cloudCatalog: { _, _ in
            [.init(id: "gpt-test", name: "Synthetic")]
        })
        let saved = try await service.saveCloudKey(.init(apiKey: "fixture-key", replace: false),
                                                   method: .openAIKey, deviceID: f.owner)
        let id = try #require(saved.cloudConnections?.first?.id)
        let enabled = try await service.enableCloudConnection(id, deviceID: f.owner)
        let model = try #require(enabled.chatModels.first { $0.kind == .openAI })
        let revision = try await service.store.update { state in
            try state.setProjectEditAccess(project: f.project.id, device: f.peer, target: f.owner, previous: nil,
                root: .choose(f.folder, directory: true), access: .init(mode: .direct, recursive: false),
                workspace: service.host.directory)
            state.revise()
            return state.contextRevision ?? 0
        }
        var consent = TurnSelection(revision: revision)
        consent.modelID = model.id
        consent.connectionID = id
        consent.credentialRevision = enabled.cloudConnection(for: model)?.credentialRevision
        consent.lookup = true
        let prompt = "Edit notes.md to replace Monday with Tuesday."
        let message = NewMessage(text: prompt, modelID: model.id, approveCloud: true,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, selection: scenario == "withheld" ? nil : consent, requestID: UUID())
        _ = try await ChatProjection.$projectEditEnabled.withValue(true) {
            try await service.message(in: f.chat.id, input: message, deviceID: f.peer)
        }
        if scenario != "withheld" { try await service.store.update { try $0.restoreSealedEdit(.files(.modify, ["notes.md"])) } }
        let claim = try #require(try await service.store.claimQueuedReply())
        let client = ModelClient(exchange: { request in
            let data = try #require(request.httpBody)
            let wire = String(decoding: data, as: UTF8.self)
            for secret in ["PrivateMarker", "Draft from the host", f.folder.path, f.owner.uuidString,
                           f.peer.uuidString, claim.run.id.uuidString, "verified=1"] {
                #expect(!wire.contains(secret))
            }
            let body = try #require(try JSONSerialization.jsonObject(with: data) as? [String:Any])
            let instructions = try #require(body["instructions"] as? String)
            var reply = "See the local file review."
            if instructions.hasPrefix("AIDES-PROJECT-EDITS/1 ") {
                #expect(scenario != "withheld")
                let nonce = try #require(instructions.split(separator: "\n").first?.split(separator: " ").last)
                let old = scenario == "guess" ? "PrivateMarker" : "Monday"
                reply = #"{"offer":"\#(nonce)","edits":[{"op":"modify","ref":"F1","old":"\#(old)","new":"Tuesday"}]}"#
            }
            // Without an edit grant the ordinary Responses path still offers
            // tools. Both the envelope and the direct answer must be complete.
            let response: [String:Any] = ["status":"completed", "output":[
                ["type":"message", "role":"assistant", "status":"completed",
                 "content":[["type":"output_text","text":reply]]]
            ], "usage":["input_tokens":24, "output_tokens":12]]
            return HTTPPayload(statusCode: 200, body: try JSONSerialization.data(withJSONObject: response))
        }, exchangeLines: { _, _ in throw ModelExecutionError.unavailable })
        let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: client)
        let result = await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                       registry: .init(workspace: service.host.directory), useLoop: true).run()
        #expect(result == (scenario == "guess" ? .waiting : .completed))
        let expected = scenario == "approved" ? original.replacingOccurrences(of: "Monday", with: "Tuesday") : original
        #expect(try Data(contentsOf: file) == Data(expected.utf8))
        #expect(await service.store.snapshot().consumedLookups(for: claim.run.id) == (scenario == "withheld" ? 0 : 1))
    }
}
