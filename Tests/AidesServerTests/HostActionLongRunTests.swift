#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

/// Only the model is scripted. A single shell checks an ordered batch with
/// the real test builtin. Bad lines must fail without advancing its counter.
struct HostActionLongRunTests {
    private struct Step: Sendable {
        let value: String
        let marker: String
        let invalid: Bool

        static let command = #"""
        n=1
        printf 'BEGIN(%s)\n' 26
        while test "$n" -le 26; do
            IFS= read -r item || exit 9
            test "$item" = "batch-$n"
            rc=$?
            printf 'CHECK(%s,%s)\n' "$n" "$rc"
            if test "$rc" = 0; then n=$((n + 1)); fi
        done
        /bin/sleep 1
        printf 'END(%s)\n' "$n"
        """#

        static let all: [Step] = {
            var result = [Step(value: command, marker: "BEGIN(26)", invalid: false)]
            for n in 1...26 {
                if n == 1 || n == 25 {
                    result.append(Step(value: "wrong-\(n)\n", marker: "CHECK(\(n),1)", invalid: true))
                }
                result.append(Step(value: "batch-\(n)\n", marker: "CHECK(\(n),0)", invalid: false))
            }
            return result
        }()
    }

    private actor Batch: TerminalAccess, WebAccess {
        static let answer = "The shell accepted 26 lines after two corrections."
        let pty: HostTerminal
        private var handle: UUID?
        private var frame: TerminalFrame?
        private var previousAction = ""
        private var fragment = ""
        private(set) var calls = 0
        private(set) var submitted = 0
        private(set) var reads = 0
        private(set) var verified = 0
        private(set) var failures = [Int]()
        private(set) var closed = false

        init(_ directory: URL) { pty = HostTerminal(directory: directory, timeout: .seconds(100)) }

        func search(query: String) throws -> [WebHit] { throw WebAccessError.denied }
        func open(url: String, offset: Int) throws -> WebPage { throw WebAccessError.denied }
        func stop(id: UUID) throws -> TerminalFrame { throw TerminalAccessError.invalid }
        func read(id: UUID) throws -> TerminalFrame { throw TerminalAccessError.invalid }
        func close() async { await pty.close(); closed = true }

        // Never forward model arguments into the shell. Only fixture constants
        // are executable, and each line requires the preceding PTY receipt.
        func start(command: String) async throws -> TerminalFrame {
            try #require(submitted == 0 && command.utf8.elementsEqual(Step.command.utf8))
            submitted += 1
            let result = try await pty.start(command: Step.command)
            handle = result.id
            return accept(result, action: "terminal_start")
        }

        func write(id: UUID, input: String) async throws -> TerminalFrame {
            try #require(id == handle && submitted == verified && Step.all.indices.contains(submitted))
            let line = Step.all[submitted].value
            try #require(input.utf8.elementsEqual(line.utf8))
            submitted += 1
            return try await accept(pty.write(id: id, input: line), action: "terminal_write")
        }

        func read(id: UUID, waitSeconds: Int) async throws -> TerminalFrame {
            try #require(id == handle && waitSeconds == 1)
            reads += 1
            return try await accept(pty.read(id: id, waitSeconds: 1), action: "terminal_read")
        }

        private func accept(_ result: TerminalFrame, action: String) -> TerminalFrame {
            previousAction = action
            frame = result
            return result
        }

        func reply(_ request: ModelRequest) throws -> ModelOutput {
            try #require(request.provider == .stub && request.model == "context-fixture" && request.apiKey == nil)
            let received = calls
            calls += 1
            func answer(_ text: String) -> ModelOutput {
                ModelOutput(text: text, inputTokens: 31, outputTokens: 12)
            }
            if received > 0 {
                let expected = try #require(frame)
                frame = nil
                let block = try #require(request.context.blocks.last { $0.citation == "tool\(received)" })
                let receipt = try ComponentJSONDocument.decode(Data(block.text.utf8), path: "tool")
                try #require(receipt["resultNumber"]?.intValue == received && receipt["session"]?.stringValue == "T1")
                try #require(receipt["action"]?.stringValue == previousAction && receipt["error"] == nil)
                try #require(receipt["running"]?.boolValue == expected.running && receipt["remainingSteps"] == nil)
                let text = try #require(receipt["text"]?.stringValue)
                try #require(text.utf8.elementsEqual(expected.text.utf8))
                fragment += text
                let step = Step.all[verified]
                let last = verified == Step.all.count - 1
                if expected.running && (last || expected.starting || !fragment.contains(step.marker)) {
                    return answer(#"{"action":"terminal_read","session":"T1","waitSeconds":1}"#)
                }
                try #require(fragment.contains(step.marker) && expected.running == !last)
                if step.invalid { failures.append(verified + 1) }
                verified += 1
                if last {
                    try #require(receipt["exitCode"]?.intValue == 0 && fragment.contains("END(27)"))
                    return answer(Self.answer)
                }
                fragment = ""
            }
            let next = Step.all[verified]
            let action = verified == 0 ? "terminal_start" : "terminal_write"
            try #require(request.context.applicationInstructions.contains(action))
            let fields = verified == 0 ? ["action": action, "command": next.value] :
                ["action": action, "input": next.value, "session": "T1"]
            return answer(String(decoding: try JSONEncoder().encode(fields), as: UTF8.self))
        }
    }

    @Test(arguments: [false, true])
    func ordinaryBatch(cancelOnFirstCorrection: Bool) async throws {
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
        let model = ModelProfile(name: "Batch", kind: .mock, endpoint: "", model: "context-fixture", contextLength: 32768)
        try await service.store.update { $0.app.models.append(model); $0.revise() }
        let chat = UUID()
        let app = try await service.createChat(
            .init(title: "Batch", role: .task, projectID: nil, areaID: nil, id: chat), deviceID: peer.id)
        let route = try #require(ChatModelRoute(model, in: app))
        let input = NewMessage(text: "Check the synthetic batch in order and correct any rejected lines.",
            modelID: model.id, approveCloud: false, cloudPreferenceRevision: nil, computerObservation: nil,
            attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil, expectedRoute: route, requestID: UUID())
        _ = try await WorkspaceSession.$current.withValue(peer.session) {
            try await service.message(in: chat, input: input, deviceID: peer.id)
        }
        let claim = try #require(try await service.store.claimQueuedReply())
        let task = claim.run.id
        let batch = Batch(directory)
        let gateway = ModelGateway(host: host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: offline)
        let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
            registry: ComponentRegistry(workspace: host.directory), useLoop: true, web: batch, terminal: batch)
        let slow = ProcessInfo.processInfo.environment["AIDES_TEST_HOST_LONG_WAIT"] == "1"
        let began = ContinuousClock.now
        let job = Task {
            await ModelClient.$stubReceiver.withValue({ try await batch.reply($0) }) { await runtime.run() }
        }
        var prompts = [UUID]()
        var pause = Duration.zero
        do {
            for (index, step) in Step.all.enumerated() {
                let client = index.isMultiple(of: 2) ? studio : peer
                let (prompt, proof) = try await client.pending(task)
                try #require(prompt.requester == peer.id && prompt.offer.host == studio.id && prompt.modelID == model.id)
                try #require(prompt.task == task && prompt.attempt == claim.owner.attemptID)
                try #require(prompt.action == (index == 0 ? "terminal_start" : "terminal_write"))
                try #require(prompt.value.utf8.elementsEqual(step.value.utf8) && !prompts.contains(prompt.id))
                prompts.append(prompt.id)
                try #require(await batch.verified == index)
                try #require(await batch.submitted == index)
                if cancelOnFirstCorrection && index == 2 {
                    _ = try await WorkspaceSession.$current.withValue(peer.session) {
                        try await service.cancelTask(task, deviceID: peer.id)
                    }
                    await client.reject(task, prompt: prompt.id, proof: proof)
                    break
                }
                if slow && index == 24 {
                    let start = ContinuousClock.now
                    try await Task.sleep(for: .seconds(36))
                    pause = start.duration(to: .now)
                    try #require(pause > .seconds(35))
                    try #require(await batch.submitted == index)
                    let live = try await client.pending(task)
                    try #require(live.prompt == prompt)
                }
                try await client.decide(prompt, proof: proof, allow: true)
            }
        } catch {
            job.cancel()
            _ = await job.value
            throw error
        }
        let status = await job.value
        let duration = began.duration(to: .now)
        let final = await service.store.snapshot()
        let run = try #require(final.runs.first { $0.id == task })
        let records = (run.hostActionHistory ?? []) + [run.hostReview].compactMap { $0 }
        let calls = final.context.calls.values.filter { $0.taskID == task }
        let received = await batch.calls
        let submitted = await batch.submitted
        let reads = await batch.reads
        let failures = await batch.failures
        #expect(await batch.closed)
        #expect(await batch.verified == submitted)
        #expect(received == submitted + reads + 1)
        #expect(calls.count == received && calls.allSatisfy {
            $0.modelID == model.id && $0.attemptID == claim.owner.attemptID && $0.purpose == .reply &&
                $0.dispatchedAt != nil && $0.receivedAt != nil
        })
        #expect(final.app.metrics.inputTokens == received * 31 && final.app.metrics.outputTokens == received * 12)
        #expect(records.map(\.id) == prompts && Set(records.map(\.call)).count == prompts.count)
        for (index, record) in records.prefix(submitted).enumerated() {
            #expect(record.decision == true && record.status == .returned && record.resultDigest != nil)
            #expect(record.reviewer == (index.isMultiple(of: 2) ? studio.id : peer.id))
            #expect(record.executor == studio.id && record.requester == peer.id && record.session == "T1")
            #expect(final.context.calls[record.call]?.taskID == task)
        }
        let output = final.app.chats.first { $0.id == chat }?.messages.first { $0.id == task }
        if cancelOnFirstCorrection {
            #expect(status != .completed && run.status == .cancelled && output == nil)
            #expect(submitted == 2 && failures == [2] && records.last?.status == .expired)
            #expect(records.last?.decision == nil && records.last?.resultDigest == nil)
        } else {
            #expect(status == .completed && run.status == .completed && output?.text.contains(Batch.answer) == true)
            #expect(submitted == 29 && failures == [2, 27])
            #expect(records.last?.exitCode == 0 && records.last?.running == false)
            if slow { #expect(pause > .seconds(35)) }
        }
        print("hostBatch status=\(run.status) approved=\(submitted) read=\(reads) calls=\(received) failedChecks=\(failures) approvalWait=\(pause) elapsed=\(duration)")
    }
}
#endif
