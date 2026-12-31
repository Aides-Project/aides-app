#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

/// The receiver is deterministic. The two approved literals use the real
/// host PTY, in a fresh private directory with no network or file operations.
struct PairedHostToolTests {
    enum Finish: CaseIterable, Sendable { case complete, simultaneousApproval, revokeHostBeforeWrite, restartBeforeStart }

    private actor Receiver: WebAccess, TerminalAccess {
        static let command = #"printf 'READY-%s\n' 43; IFS= read -r sample || exit 9; printf 'RESULT-%s\n' "$sample""#
        static let input = "cobalt81\n"
        static let answer = "The command printed RESULT-cobalt81."

        private let pty: HostTerminal
        private var session: UUID?
        private var output = ""
        private var proposedInput = false
        private(set) var calls = 0
        private(set) var writes = 0
        private(set) var starts = 0
        private(set) var closed = false

        init(directory: URL) { pty = HostTerminal(directory: directory, timeout: .seconds(20)) }

        func search(query: String) throws -> [WebHit] { throw WebAccessError.denied }
        func open(url: String, offset: Int) throws -> WebPage { throw WebAccessError.denied }

        func start(command: String) async throws -> TerminalFrame {
            starts += 1
            try #require(starts == 1 && command.utf8.elementsEqual(Self.command.utf8))
            let frame = try await pty.start(command: Self.command)
            session = frame.id
            return frame
        }

        func write(id: UUID, input: String) async throws -> TerminalFrame {
            writes += 1
            try #require(writes == 1 && session == id && input.utf8.elementsEqual(Self.input.utf8))
            return try await pty.write(id: id, input: Self.input)
        }

        func read(id: UUID) throws -> TerminalFrame { throw TerminalAccessError.invalid }
        func read(id: UUID, waitSeconds: Int) async throws -> TerminalFrame {
            try #require(session == id && waitSeconds == 1)
            return try await pty.read(id: id, waitSeconds: 1)
        }
        func stop(id: UUID) throws -> TerminalFrame { throw TerminalAccessError.invalid }
        func close() async { await pty.close(); closed = true }

        // The next step depends only on receipts actually delivered to the
        // selected model. An echoed line or a write acknowledgement is not a result.
        func respond(_ request: ModelRequest) throws -> ModelOutput {
            try #require(request.provider == .stub && request.model == "context-fixture" && request.apiKey == nil)
            calls += 1
            try #require(calls < 16)
            let body: String
            if calls == 1 {
                try #require(request.context.applicationInstructions.contains("terminal_start"))
                let action = ["action": "terminal_start", "command": Self.command]
                body = String(decoding: try JSONEncoder().encode(action), as: UTF8.self)
            } else {
                let citation = "tool\(calls - 1)"
                let block = try #require(request.context.blocks.last { $0.citation == citation })
                let receipt = try ComponentJSONDocument.decode(Data(block.text.utf8), path: "receipt")
                try #require(receipt["session"]?.stringValue == "T1" && receipt["error"] == nil)
                let fragment = try #require(receipt["text"]?.stringValue)
                output += fragment
                if receipt["running"]?.boolValue == true {
                    if output.contains("READY-43"), !proposedInput, receipt["starting"]?.boolValue != true {
                        try #require(request.context.applicationInstructions.contains("terminal_write"))
                        proposedInput = true
                        let action = ["action": "terminal_write", "session": "T1", "input": Self.input]
                        body = String(decoding: try JSONEncoder().encode(action), as: UTF8.self)
                    } else {
                        body = #"{"action":"terminal_read","session":"T1","waitSeconds":1}"#
                    }
                } else {
                    try #require(receipt["exitCode"]?.intValue == 0 && output.contains("RESULT-cobalt81"))
                    body = Self.answer
                }
            }
            return ModelOutput(text: body, inputTokens: 24, outputTokens: 12)
        }
    }

    @Test(arguments: [false, true], Finish.allCases)
    func ordinaryPTY(peerInitiates: Bool, finish: Finish) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appending(path: "empty")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let host = try AidesServer.Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path,
            "AIDES_MODEL_CACHE_DIR": root.appending(path: "cache").path], deviceDescription: .init(family: .mini))
        let offline = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
                                  exchangeLines: { _, _ in throw ModelExecutionError.unavailable })
        let service = try await SubscriptionBudgetTests.subscriptionHost(host, jobClient: offline) { "" }
        let workspace = try #require(await service.store.snapshot().workspaceID)
        let studio = PairedReviewClient(service, workspace: workspace,
            pairing: try await service.pair(code: host.createInvite(), name: "Studio"))
        let peer = PairedReviewClient(service, workspace: workspace,
            pairing: try await service.pair(code: host.createInvite(), name: "Laptop"))
        var registration = DeviceCall(.register, workspace: workspace)
        registration.profile = .init(studio.id, alias: "Studio", description: host.deviceDescription)
        registration.localProof = try host.createDesktopProof(workspace: workspace, device: studio.id)
        _ = try await service.deviceCall(registration, device: studio.id)
        let requester = peerInitiates ? peer : studio
        let other = peerInitiates ? studio : peer
        let model = ModelProfile(name: "Local", kind: .mock, endpoint: "", model: "context-fixture")
        try await service.store.update { $0.app.models.append(model); $0.revise() }
        let chat = UUID()
        let app = try await service.createChat(
            .init(title: "Private PTY test", role: .task, projectID: nil, areaID: nil, id: chat), deviceID: requester.id)
        let route = try #require(ChatModelRoute(model, in: app))
        let input = NewMessage(text: "Run the synthetic sample and report the result.", modelID: model.id,
            approveCloud: false, cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, expectedRoute: route, requestID: UUID())
        _ = try await WorkspaceSession.$current.withValue(requester.session) {
            try await service.message(in: chat, input: input, deviceID: requester.id)
        }
        let cursor = try await service.bootstrap(deviceID: other.id).cursor
        let claim = try #require(try await service.store.claimQueuedReply())
        let task = claim.run.id
        let receiver = Receiver(directory: directory)
        let gateway = ModelGateway(host: host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: offline)
        let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
            registry: ComponentRegistry(workspace: host.directory), useLoop: true, web: receiver, terminal: receiver)
        let job = Task {
            await ModelClient.$stubReceiver.withValue({ try await receiver.respond($0) }) { await runtime.run() }
        }
        var writeReviewer = requester.id
        do {
            let (start, proof) = try await other.pending(task)
            try #require(start.action == "terminal_start" && start.value == Receiver.command)
            try #require(start.requester == requester.id && start.offer.host == studio.id)
            try #require(start.attempt == claim.owner.attemptID && start.modelID == model.id)
            #expect(await receiver.starts == 0)
            // A client already connected when the claim started must be able
            // to discover the review from the incremental wire projection.
            let page = try await WorkspaceSession.$current.withValue(other.session) {
                try await service.changes(after: cursor, deviceID: other.id, timeout: .zero)
            }
            let wire = try AppJSON.encoder().encode(page)
            let decoded = try AppJSON.decoder().decode(SyncPage.self, from: wire)
            let updates = decoded.commits.flatMap(\.patches).compactMap(\.task)
            #expect(updates.contains { $0.id == task && $0.status == .running && $0.agentActionReview == true })
            #expect(wire.range(of: Data(proof.utf8)) == nil)
            #expect(wire.range(of: Data("READY-%s".utf8)) == nil)
            if finish == .restartBeforeStart {
                let copy = root.appending(path: "restart")
                try await service.store.copyPausedWorkspace(task: task, to: copy)
                job.cancel()
                _ = await job.value
                let restoredHost = try AidesServer.Host(environment: [
                    "AIDES_DATA_DIR": copy.path, "AIDES_MODEL_CACHE_DIR": root.appending(path: "restart-cache").path
                ], deviceDescription: host.deviceDescription)
                let persisted = try #require(try StateStore<ServerState>.readExisting(directory: copy))
                let prior = try #require(persisted.runs.first { $0.id == task }?.hostReview)
                #expect(prior.id == start.id && prior.status == .pending && prior.decision == nil)
                let restored = try await SubscriptionBudgetTests.subscriptionHost(restoredHost, jobClient: offline) { "" }
                let recovered = await restored.store.snapshot()
                let run = try #require(recovered.runs.first { $0.id == task })
                #expect(run.status == .waiting && run.hostReview?.status == .expired)
                #expect(run.hostReview?.id == start.id && run.hostReview?.resultDigest == nil)
                #expect(recovered.context.requests[task]?.hostActionAttempt == nil)
                try other.session.validate(in: recovered)
                await #expect(throws: (any Error).self) {
                    try await WorkspaceSession.$current.withValue(other.session) {
                        try await restored.reviewToolAction(task: task, device: other.id,
                            decision: .init(id: start.id, allow: true, proof: proof))
                    }
                }
                let unexpected = try await restored.store.claimQueuedReply()
                #expect(unexpected == nil)
                #expect(await receiver.starts == 0)
                #expect(await receiver.closed)
                return
            }
            await #expect(throws: (any Error).self) {
                try await service.reviewToolAction(task: task, device: other.id, decision: nil)
            }
            await #expect(throws: (any Error).self) {
                try await WorkspaceSession.$current.withValue(requester.session) {
                    try await service.reviewToolAction(task: task, device: other.id,
                        decision: .init(id: start.id, allow: true, proof: proof))
                }
            }
            try await other.decide(start, proof: proof, allow: true)
            let (write, ticket) = try await requester.pending(task)
            let (peerWrite, peerTicket) = try await other.pending(task)
            try #require(write == peerWrite && write.id != start.id && write.session == "T1")
            try #require(write.action == "terminal_write" && write.value == Receiver.input)
            try #require(write.offer == start.offer && write.requester == requester.id && write.attempt == start.attempt)
            await other.reject(task, prompt: write.id, proof: proof)
            #expect(await receiver.starts == 1)
            #expect(await receiver.writes == 0)
            if finish == .revokeHostBeforeWrite {
                _ = try await service.revoke(studio.id, deviceID: peer.id)
                await requester.reject(task, prompt: write.id, proof: ticket)
                await other.reject(task, prompt: write.id, proof: peerTicket)
            } else if finish == .simultaneousApproval {
                async let first = try? requester.review(task, decision: .init(id: write.id, allow: true, proof: ticket))
                async let second = try? other.review(task, decision: .init(id: write.id, allow: true, proof: peerTicket))
                let (a, b) = await (first, second)
                try #require((a == nil) != (b == nil))
                writeReviewer = a == nil ? other.id : requester.id
            } else {
                try await requester.decide(write, proof: ticket, allow: true)
                await other.reject(task, prompt: write.id, proof: peerTicket)
            }
        } catch {
            job.cancel()
            _ = await job.value
            throw error
        }
        let status = await job.value
        #expect(await receiver.closed)
        #expect(await receiver.starts == 1)
        #expect(await receiver.writes == (finish == .revokeHostBeforeWrite ? 0 : 1))
        let final = await service.store.snapshot()
        let calls = final.context.calls.values.filter { $0.taskID == task && $0.dispatchedAt != nil }
        #expect(await receiver.calls == calls.count)
        if finish == .revokeHostBeforeWrite {
            #expect(status != .completed)
            #expect(final.agentToolOffer(for: peer.id) == nil)
        } else {
            #expect(status == .completed)
            let run = try #require(final.runs.first { $0.id == task })
            let history = try #require(run.hostActionHistory)
            let last = try #require(run.hostReview)
            try #require(history.count == 1 && history[0].action == .start && last.action == .write)
            #expect(history[0].reviewer == other.id && last.reviewer == writeReviewer)
            #expect(history[0].running == true && last.status == .returned)
            let summary = try AppJSON.encoder().encode(history + [last])
            for marker in ["READY-%s", "cobalt81", requester.session.credential, other.session.credential] {
                let exposed = summary.range(of: Data(marker.utf8)) != nil
                #expect(!exposed)
            }
            for client in [studio, peer] {
                let view = final.chatState(for: client.id)
                let messages = try #require(view.chats.first { $0.id == chat }?.messages)
                let answer = try #require(messages.first { $0.id == task && $0.role == .assistant })
                #expect(answer.text.contains(Receiver.answer))
                #expect(answer.text.contains("Terminal T1 exit code 0") || answer.text.contains("终端 T1 退出码 0"))
            }
        }
    }
}

private extension StateStore where State == ServerState {
    // Serialize the copy with commits. StateStore opens SQLite only inside
    // transactions, so no source database handle or writer is active here.
    func copyPausedWorkspace(task: UUID, to copy: URL) throws {
        let state = snapshot()
        try #require(state.runs.first { $0.id == task }?.hostReview?.status == .pending)
        try FileManager.default.copyItem(at: storageDirectory, to: copy)
    }
}
#endif
