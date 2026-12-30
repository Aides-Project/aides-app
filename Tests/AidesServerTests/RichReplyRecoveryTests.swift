import AidesCore
@testable import AidesExecution
import Foundation
import Synchronization
import Testing
@testable import AidesServer

struct RichReplyRecoveryTests {
    enum Interruption: Sendable {
        case providerCancelled, templateExceeded
    }

    @Test(arguments: [Interruption.providerCancelled, .templateExceeded])
    func interruptionMidProposalCommitsOneAnswer(_ interruption: Interruption) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path])
        let service = try await AidesService(host: host)
        let device = try await service.pair(code: host.createInvite(), name: "Fixture").deviceID
        let models = try await ReviewTestLibrary(root: root, store: service.store)
        let initial = await service.store.snapshot()
        let model = try #require(initial.app.models.first { $0.kind == .mlx && $0.downloadAvailable == true })
        let chat = Chat(title: "Recovery", role: .task)
        try await service.store.update { state in
            state.app.chats = [chat]
            state.revise()
        }
        let question = "展示一个 LaTeX 公式，求解 x + 1 = 3"
        let input = NewMessage(text: question, modelID: model.id, approveCloud: false, cloudPreferenceRevision: nil,
            computerObservation: nil, attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil, selection: nil)
        _ = try await service.message(in: chat.id, input: input, deviceID: device)
        let original = try #require(try await service.store.claimQueuedReply())
        let notifications = ReplyNotifications()
        let headers = Mutex<[String]>([])
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
            exchangeLines: { _, _ in throw ModelExecutionError.unavailable },
            localGenerate: { request, _, emit in
                let lines = request.context.applicationInstructions.split(separator: "\n")
                let header = lines.first { $0.hasPrefix("AIDES-PRESENTATION/") }.map(String.init) ?? ""
                let attempt = headers.withLock { $0.append(header); return $0.count }
                if attempt == 2, interruption == .templateExceeded {
                    // No stale offer or withheld suffix should survive re-fitting.
                    #expect(header.isEmpty)
                    await emit("x = 2")
                    let poll = try await notifications.preview(after: UUID(), byteCount: 0)
                    #expect(poll.preview?.text == "x = 2")
                    #expect(poll.preview?.streamGeneration == 2)
                    return ModelOutput(text: "x = 2", inputTokens: 12, outputTokens: 21)
                }
                try #require(!header.isEmpty)
                // A provider can emit malformed fragments and tear down its
                // stream without cancelling the worker that owns the claim.
                if attempt == 1 {
                    await emit(#"{"summary":"Never save this"#)
                    let poll = try await notifications.preview(after: UUID(), byteCount: 0)
                    #expect(poll.preview == nil)
                    if interruption == .templateExceeded { throw MLXRuntimeError.contextExceeded }
                    throw CancellationError()
                }
                await emit(String(header.prefix(4)))
                await emit(String(header.dropFirst(4)) + "\n")
                let body = #"{"summary":"x = 2","blocks":[{"kind":"math","text":"x=2"}]}"#
                await emit(body)
                let poll = try await notifications.preview(after: UUID(), byteCount: 0)
                #expect(poll.preview == nil)
                return ModelOutput(text: header + "\n" + body, inputTokens: 12, outputTokens: 21)
            })
        let gateway = ModelGateway(host: host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: models.library, client: client)
        func run(_ claim: ClaimedReply) async -> WorkStatus {
            await AgentRuntime(claim, gateway: gateway, notifications: notifications,
                               registry: ComponentRegistry(workspace: host.directory)).run()
        }

        if interruption == .providerCancelled {
            #expect(await run(original) == .waiting)
            let interrupted = await service.store.snapshot()
            #expect(interrupted.app.chats[0].messages.map(\.text) == [question])
            #expect(interrupted.app.metrics.requests == 0)
            let progress = try await service.taskProgress(original.run.id, after: 0, deviceID: device)
            let sequence = try #require(progress.summary?.sequence)
            _ = try await service.resumeTask(original.run.id, after: sequence, deviceID: device)
            let next = try #require(try await service.store.claimQueuedReply())
            #expect(next.owner.attemptID != original.owner.attemptID)
            #expect(await run(next) == .completed)
        } else {
            #expect(await run(original) == .completed)
        }
        let attempts = headers.withLock { $0 }
        #expect(attempts.count == 2 && Set(attempts).count == 2)

        let loaded = try #require(try StateStore<ServerState>.readExisting(directory: host.directory))
        #expect(loaded.runs.first?.status == .completed)
        #expect(loaded.app.metrics.requests == 1)
        #expect(loaded.app.metrics.outputTokens == 21)
        let messages = loaded.app.chats[0].messages
        #expect(messages.map(\.id) == [original.origin, original.run.id])
        #expect(messages.map(\.text) == [question, "x = 2"])
        if interruption == .providerCancelled {
            #expect(messages.last?.presentation?.blocks.map(\.kind) == ["math"])
            #expect(messages.last?.presentation?.blocks.first?.text == "x=2")
        } else {
            #expect(messages.last?.presentation == nil)
        }
    }
}
