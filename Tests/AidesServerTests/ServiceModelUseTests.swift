import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

@Suite struct ServiceModelUseTests {
    private func grant(_ purposes: Set<DataPurpose>, source: String = "fixture-epoch",
                       until: Date = .distantFuture) -> DataPurposeGrant {
        let all = Set(DataPurpose.allCases)
        return DataPurposeGrant(source: source, expiresAt: until, platform: purposes,
                                user: all, resource: all, selection: all, sensitivity: all)
    }

    @Test func noModelFallbackOrGrantRenewal() throws {
        let both = grant([.display, .localModel, .cloudModel])
        let cloud = grant([.display, .cloudModel])
        try CloudBoundary.validateModelUse(cloud, current: cloud, local: false)
        try CloudBoundary.validateModelUse(both, current: both, local: false, reviewing: true)
        #expect(throws: StorageError.self) {
            try CloudBoundary.validateModelUse(cloud, current: both, local: false, reviewing: true)
        }
        for invalid in [
            grant([.display]), grant([.localModel]), grant([.display, .cloudModel]),
            grant([.display, .localModel], source: "new-epoch"),
            grant([.display, .localModel], until: .distantPast),
            DataPurposeGrant.combining([both, grant([.display])])
        ] {
            #expect(throws: StorageError.self) {
                try CloudBoundary.validateModelUse(both, current: invalid, local: true)
            }
            #expect(throws: StorageError.self) {
                try CloudBoundary.validateModelUse(invalid, current: both, local: true)
            }
        }
    }

    @Test(arguments: [true, false])
    func inspectsEncodedInputAtActualDispatch(local: Bool) async throws {
        let permitted = grant([.display, local ? .localModel : .cloudModel])
        let revoked = grant([.display])
        let sample = "bounded-reader-fragment"
        let value: CJ = .array([.object(["title": .string(sample), "token": .string("secret-fixture")]),
                                .object(["private": .bool(true), "detail": .string("local-fixture")])])
        let projected = try local ? AgentProjection.localResult(value) : AgentProjection.publicResult(value)
        let text = String(decoding: try JSONEncoder.sortedComponent(projected), as: UTF8.self)
        let context = ModelContext(applicationInstructions: "Summarize this excerpt.",
            currentMessage: ModelMessage(role: .user, text: "Read"))
            .including([ContextBlock(.reference, citation: "R1", label: "Reader", text: text)],
                       localOnly: local, removalOrder: [])
        try CloudBoundary.validate(context, local: local)
        let wire = Mutex<[String]>([])
        enum Stop: Error { case captured }
        let client = ModelClient(exchange: { request in
            wire.withLock { $0.append(String(decoding: request.httpBody ?? Data(), as: UTF8.self)) }
            throw Stop.captured
        }, exchangeLines: { _, _ in throw ModelExecutionError.unexpectedResponse }, localGenerate: { request, _, _ in
            wire.withLock { $0.append(request.context.blocks.first?.text ?? "") }
            throw Stop.captured
        })
        let model = MLXModelLocation(modelID: "fixture", directory: URL(fileURLWithPath: "/"),
                                     supportsImages: false, weightBytes: 0, contextLength: 4096, keepLoaded: false)
        let route = CloudConnectionMethod.openAIKey
        let cloudURL = try #require(URL(string: route.endpoint))
        let request = ModelRequest(provider: local ? .mlx : .openAI,
            endpoint: local ? model.directory : cloudURL, model: local ? model.modelID : "gpt-test",
            apiKey: local ? nil : "fixture-key", context: context, cloudMethod: local ? nil : route,
            localModel: local ? model : nil)
        for denied in [false, true] {
            let guarded = client.checkingDispatch {
                try CloudBoundary.validateModelUse(permitted, current: denied ? revoked : permitted, local: local)
            }
            do {
                _ = try await guarded.generate(request)
                Issue.record("Unexpected inference")
            } catch Stop.captured { #expect(!denied) }
            catch is StorageError { #expect(denied) }
        }
        let bodies = wire.withLock { $0 }
        #expect(bodies.count == 1)
        let body = try #require(bodies.first)
        #expect(body.contains(sample))
        #expect(!body.contains("secret-fixture"))
        #expect(body.contains("local-fixture") == local)
    }
}

extension ServiceModelUseTests {
    @Test func interruptedViewCannotUseAnOrdinaryReceipt() throws {
        let marker = CJ.object(["serviceView": .bool(true), "status": .string("ok")])
        #expect(AppleReview.isPrivate(marker))
        let data: CJ = .object(["excerpt": .string("private-fixture")])
        let digest = CJ.string(LocalImport.digest(try JSONEncoder.sortedComponent(data)))
        let stale = PageDecisionResult(data: data, device: UUID(), expires: .distantFuture, privateDigest: digest)
        #expect(try !stale.matches(marker))
        let privateFields: [String:CJ] = [
            "payload": data, "summary": data, "review": data, "evidence": data, "resultDigest": digest,
            "status": .string("ok"), "mail": .bool(true)
        ]
        let row = MailTurn.durableReceipt(privateFields)
        #expect(row == .object(["status": .string("ok"), "mail": .bool(true)]))
    }

    @Test func managedReadsAlwaysPauseForReview() {
        let execution: CJ = .object(["adapter": .string("host"), "capability": .string("service"),
                                     "profile": .object(["id": .string("oauth.v2.fixture")])])
        let operation: CJ = .object(["execution": execution, "effects": .array([.string("read")])])
        #expect(ContentUse.privateTurn(execution))
        #expect(ComponentInvocation.needsApproval(operation, payload: .object(["requestDigest": .string("pin")])))
        #expect(!ComponentInvocation.needsApproval(operation, payload: .object(["readOnly": .bool(true)])))
    }
}
