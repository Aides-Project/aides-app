#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

/// Exercise the component's own approval stamp and receipt. Never reuse
/// a chat attempt or make the translation a retryable planning operation.
struct ComponentFailureUsageTests {
    @Test(arguments: [true, false])
    func onlyAnApprovedTranslationCanSettleAReportedTruncation(_ reported: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let method = CloudConnectionMethod.openAIKey
        let connection = CloudConnection(method: method, isEnabled: true, modelCount: 1, credentialRevision: 1)
        let model = ModelProfile(name: "Fixture", kind: method.kind, endpoint: method.endpoint,
            model: "fixture", hasCredential: true, connectionID: connection.id)
        try await service.store.update { state in
            state.app.models.append(model)
            state.app.cloudConnections = [connection]
            state.revise()
        }
        let key = try await service.store.snapshot().keyFiles(for: connection).id(for: model)
        try service.host.saveAPIKey("test-key", for: key)
        let calls = Mutex(0)
        let client = ModelClient(exchange: { wire in
            calls.withLock { $0 += 1 }
            let frame = try ComponentJSONDocument.decode(#require(wire.httpBody), path: "fixture")
            #expect(frame["max_output_tokens"] == .int(128))
            let usage = reported ? #"{"input_tokens":71,"output_tokens":128}"# : "null"
            let body = #"{"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"PartialLiteral"}]}],"usage":\#(usage)}"#
            return HTTPPayload(statusCode: 200, body: Data(body.utf8))
        })
        let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
            localModels: service.localModels, client: client)
        let input = CJ.object([
            "source": .string("en"), "target": .string("zh-Hans"), "model": .id(model.id),
            "destination": .string("cloud"), "selection": .array([.string("t0")]),
            "tone": .string("neutral"), "maxOutputTokens": .int(128), "text": .string("Welcome")
        ])
        let binding = ComponentBinding(area: try #require(f.chat.areaID), component: "fixture", kind: .connector,
                                       entry: "translation")
        let id = UUID()
        let request = HostRequest(input: input, operation: .null, execution: .null, settings: .object([:]),
            action: "generate", capability: "model", caller: "view", profile: "translation",
            binding: binding, device: f.owner, id: id, target: nil, directory: nil, host: service.host,
            store: service.store, selector: nil, localModel: nil, conditional: nil, check: {},
            credential: { nil }, modelGateway: gateway)
        let review = try await ModelHost.review(request)
        let stamp = try TaskBasis.fingerprint(review)
        await #expect(throws: ComponentAdapterError.conflict) { try await ModelHost.execute(request) }
        #expect(calls.withLock { $0 } == 0)
        try await service.store.update { state in
            state.components.receipts[id] = .object([
                "status": .string("dispatching"), "device": .id(f.owner), "modelTask": .string(stamp)
            ])
        }
        await #expect(throws: ComponentAdapterError.limit) { try await ModelHost.execute(request) }
        await #expect(throws: ComponentAdapterError.denied) { try await ModelHost.execute(request) }
        #expect(calls.withLock { $0 } == 1)
        let state = await service.store.snapshot()
        let receipt = try #require(state.components.receipts[id])
        #expect(receipt["modelCall"]?.uuid != nil)
        #expect(!String(decoding: try AppJSON.encoder().encode(receipt), as: UTF8.self).contains("PartialLiteral"))
        #expect(state.context.calls.isEmpty)
        let end = ModelHost.completion(.object(["status": .string("unknown")]), prior: receipt)
        if reported {
            #expect(end["status"] == .string("failed"))
            #expect(end["modelCallUsage"] == .object(["input": .int(71), "output": .int(128)]))
            #expect(state.app.metrics.requests == 1 && state.app.metrics.inputTokens == 71)
            #expect(state.app.metrics.outputTokens == 128 && state.app.metrics.networkBytes > 0)
        } else {
            #expect(end["status"] == .string("unknown") && end["modelCallUsage"] == nil)
            #expect(state.app.metrics.requests == 0)
        }
    }
}
#endif
