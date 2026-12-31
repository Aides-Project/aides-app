import AidesCore
@testable import AidesExecution
import Foundation
import Synchronization
import Testing
@testable import AidesServer

struct OperationReviewGatewayTests {
    private static let allow = #"{"decision":"allow","environment":"native","reason":"consistent"}"#

    private final class Counts: Sendable {
        let calls = Mutex<[String]>([])
        let checks = Mutex<Int>(0)
    }

    private struct Fixture: Sendable {
        let gateway: ModelGateway
        let claim: ClaimedReply
        let counters = Counts()

        init(root: URL, output: String = OperationReviewGatewayTests.allow, switchDuringCall: Bool = false,
             tokenLimit: Int? = nil) async throws {
            let host = try Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path])
            let service = try await AidesService(host: host)
            let device = try await service.pair(code: host.createInvite(), name: "Testing").deviceID
            let library = try await ReviewTestLibrary(root: root, store: service.store)
            let choice = OperationReviewerSelection(model: .qwen4B)
            let main = ModelProfile(name: "Main", kind: .mock, endpoint: "", model: "fixture")
            let chat = Chat(title: "Chat", role: .task)
            try await service.store.update { state in
                state.operationReviewer = choice
                state.app.models.append(main)
                state.app.chats = [chat]
                state.app.settings.preference = "PREFERENCE-SENTINEL"
                state.revise()
            }
            let warmed = try await library.apply(choice, revision: 1)
            try #require(warmed == .ready)
            var selection: TurnSelection?
            if let tokenLimit {
                let state = await service.store.snapshot()
                selection = TurnSelection(revision: state.contextRevision ?? 0)
                selection?.modelID = main.id
                selection?.executionTokenLimit = tokenLimit
            }
            let message = NewMessage(text: "Create Reports/a.md. Never overwrite it.", modelID: main.id, approveCloud: false,
                cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                toolkitResourceID: nil, toolkitMailAccountID: nil, selection: selection)
            _ = try await service.message(in: chat.id, input: message, deviceID: device)
            claim = try #require(try await service.store.claimQueuedReply())
            let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
                exchangeLines: { _, _ in throw ModelExecutionError.unavailable },
                localGenerate: { [counters] request, location, _ in
                    #expect(request.provider == .mlx && request.apiKey == nil && request.cloudMethod == nil)
                    #expect(request.context.localOnly && request.context.attachments.isEmpty)
                    #expect(request.context.history.isEmpty && request.context.preference == nil)
                    #expect(request.maxOutputTokens == 256 && request.requiresCompleteOutput && request.greedyLocalDecoding)
                    #expect(location.contextLength == 2304 && location.modelID == choice.model.rawValue && location.keepLoaded)
                    let body = request.context.currentMessage.text
                    #expect(body.contains("Never overwrite it") && !body.contains("PREFERENCE-SENTINEL"))
                    counters.calls.withLock { $0.append(body) }
                    if switchDuringCall {
                        try await service.store.update { state in
                            state.operationReviewer = OperationReviewerSelection(model: .qwen9B)
                            state.revise()
                        }
                    }
                    return ModelOutput(text: output, inputTokens: 122, outputTokens: 17)
                })
            gateway = ModelGateway(host: host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: library.library, client: client)
        }

        func run(_ id: UUID = UUID()) async throws -> OperationReviewResult {
            let operation = OperationReviewInput(operationID: id, fingerprint: String(repeating: "a", count: 64),
                action: .createReport, target: "Reports/a.md", impact: "new file", permissionGap: "one write",
                source: .model, environment: .native)
            return try await gateway.reviewOperation(operation, claim: claim) { [counters] in counters.checks.withLock { $0 += 1 } }
        }
    }

    @Test func localOnlyHandoffCountsOnceAndRejectsReplayOrDamagedReceipt() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let test = try await Fixture(root: root)
        let id = UUID()
        let first = try await test.run(id)
        #expect(first.decision == .allow && first.modelVersion.hasPrefix("qwen3.5-4b-4bit@"))
        #expect(test.counters.checks.withLock { $0 } == 3)
        #expect(try await test.run(id).reason == .quota)
        #expect(test.counters.calls.withLock { $0.count } == 1)
        var observed = await test.gateway.store.snapshot()
        #expect(observed.app.metrics.inputTokens == 122 && observed.app.metrics.outputTokens == 17)
        #expect(observed.context.calls.count == 1)
        let call = try #require(observed.context.calls.first)
        #expect(call.value.operationReview?.operationID == id && call.value.purpose == .review)
        try observed.validateReviewCalls()
        let bytes = try AppJSON.encoder().encode(call.value)
        let text = String(decoding: bytes, as: UTF8.self)
        #expect(!text.contains("Reports/a.md") && !text.contains("consistent"))
        let damaged = text.replacingOccurrences(of: String(repeating: "a", count: 64), with: String(repeating: "b", count: 64))
        observed.context.calls[call.key] = try AppJSON.decoder().decode(ModelCallRecord.self, from: Data(damaged.utf8))
        #expect(throws: StorageError.self) { try observed.validateReviewCalls() }
    }

    @Test func malformedRepliesStillConsumeTheRunBudget() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        // The sixth handoff just fits after five 122+17 token receipts.
        let window = OperationReviewRules.inputTokens + OperationReviewRules.outputTokens
        let test = try await Fixture(root: root, output: "allow", tokenLimit: window + 5 * (122 + 17))
        for _ in 0..<6 { #expect(try await test.run().reason == .malformed) }
        await #expect(throws: ExecutionBudgetExceeded.self) { try await test.run() }
        #expect(test.counters.calls.withLock { $0.count } == 6)
        let state = await test.gateway.store.snapshot()
        #expect(state.app.metrics.requests == 6 && state.context.calls.count == 6)
        #expect(state.context.calls.values.allSatisfy { $0.executionTokenReservation == window && $0.receivedAt != nil })
    }

    @Test func repeatedMalformedReviewsNeverBecomePermissionWithoutALimit() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let test = try await Fixture(root: root, output: "allow")
        let count = OperationReviewRules.callsPerRun + 2
        for _ in 0..<count {
            let result = try await test.run()
            #expect(result.decision == .ask && result.reason == .malformed)
        }
        #expect(test.counters.calls.withLock { $0.count } == count)
        #expect(await test.gateway.store.snapshot().app.metrics.requests == count)
    }

    @Test func selectionChangedDuringInferenceCannotCommitAnAllow() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let test = try await Fixture(root: root, switchDuringCall: true)
        await #expect(throws: ObsoleteAttempt.self) { try await test.run() }
        #expect(await test.gateway.store.snapshot().app.metrics.requests == 1)
    }

    @Test func timeoutDiscardsLateRecommendations() async throws {
        await #expect(throws: OperationReviewError.self) {
            try await ModelGateway.beforeReviewDeadline(.now + .milliseconds(10)) {
                try? await Task.sleep(for: .seconds(2))
                return ModelOutput(text: Self.allow, inputTokens: 120, outputTokens: 18)
            }
        }
    }
}

extension OperationReviewGatewayTests {
    @Test func invalidatedReviewReleasesTheSerialSlotWithoutDispatchingTheProcess() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let library = try await ReviewTestLibrary(root: f.root, store: service.store)
        let choice = OperationReviewerSelection(model: .qwen4B)
        try await service.store.update { state in state.operationReviewer = choice; state.revise() }
        let ready = try await library.apply(choice, revision: 1)
        try #require(ready == .ready)
        let app = try await service.setApproval(f.chat.id, change: .init(mode: .delegate, previous: nil, confirmed: false),
                                                device: f.owner)
        let binding = try #require(app.projects.first?.checkBinding)
        let intent = ProjectIntent(binding: binding.id, policy: app.chats.first?.approval?.version,
                                   runCheck: true, report: "audit.md")
        let request = NewMessage(text: "Run check.sh and create audit.md", modelID: f.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, operation: intent)
        _ = try await service.message(in: f.chat.id, input: request, deviceID: f.owner)
        let claim = try #require(try await service.store.claimQueuedReply())
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
            exchangeLines: { _, _ in throw ModelExecutionError.unavailable },
            localGenerate: { _, _, _ in throw ObsoleteAttempt() })
        let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: library.library, client: client)
        let attempt = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                   registry: ComponentRegistry(workspace: service.host.directory))
        #expect(await attempt.run() == .waiting)
        let latest = await service.store.snapshot()
        #expect(latest.runs.first?.status == .waiting && latest.context.requests[claim.run.id]?.needsNewApproval == true)
        #expect(latest.context.calls.values.map(\.purpose) == [.review])
        #expect(try await service.operationDetails(claim.run.id, device: f.owner).entries.map(\.action) == [.inspect])
        #expect(!FileManager.default.fileExists(atPath: f.folder.appending(path: "audit.md").path))
    }
}
