#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

/// The provider is scripted. Queue admission, approval proofs, PTY I/O,
/// dispatch accounting and restart all use the server implementations.
@Suite(.serialized)
struct HostReviewQueueTests {
    private actor Receiver {
        static let amendment = "Do not run anything. Just say blue."
        let directory: URL
        nonisolated let elapsed = Mutex(0)
        private(set) var events = [String]()
        private var hold = true
        private var limitAtExit = false

        init(directory: URL) { self.directory = directory }
        func release() { hold = false }
        func limitReplyAfterExit() { limitAtExit = true }

        func answer(_ request: ModelRequest) async throws -> ModelOutput {
            try #require(request.provider == .stub && request.apiKey == nil)
            func reply(_ text: String) -> ModelOutput {
                ModelOutput(text: text, inputTokens: 11, outputTokens: 2)
            }
            func start(_ command: String) throws -> ModelOutput {
                let fields: [String: Any] = ["action": "terminal_start_in", "directory": directory.path,
                                             "columns": 90, "rows": 24, "command": command]
                return reply(String(decoding: try JSONSerialization.data(withJSONObject: fields), as: UTF8.self))
            }
            if request.requiresCompleteOutput { return reply(#"{"action":"answer"}"#) }
            if request.context.userUpdates == [Self.amendment] {
                events.append("amended")
                return reply("Blue.")
            }
            let question = request.context.currentMessage.text
            let results = request.context.blocks.filter { $0.kind == .progress }.map(\.text).joined()
            if question == "Start the sample." {
                if events.contains("limited") {
                    #expect(!results.contains("BLUE-07") && !results.contains("READY-42"))
                    events.append("resumed")
                    return reply("Fresh answer after the interruption.")
                }
                if !events.contains("start") {
                    events.append("start")
                    // Literal fixture only. A shell in the private scratch
                    // directory acknowledges a line independently of TTY echo.
                    let command = #"printf 'READY-%s\n' 42; IFS= read -r item && printf '%s' "$item" >> accepted.txt && printf 'RECEIVED:%s\n' "$item""#
                    return try start(command)
                }
                if !events.contains("input"), results.contains("READY-42") {
                    events.append("input")
                    return reply(#"{"action":"terminal_write","session":"T1","input":"BLUE-07\n"}"#)
                }
                if results.contains("RECEIVED:BLUE-07"), results.contains(#""exitCode":0"#) {
                    if limitAtExit {
                        events.append("limited")
                        throw ModelExecutionError.rateLimited
                    }
                    events.append("verified")
                    return reply("The sample received the line.")
                }
                try #require(events.filter { $0 == "read" }.count < 4)
                events.append("read")
                return reply(#"{"action":"terminal_read","session":"T1","waitSeconds":1}"#)
            }
            if question == "Independent question." {
                #expect(!results.contains("READY-42") && !results.contains("BLUE-07"))
                events.append("busy")
                let deadline = ContinuousClock.now + .seconds(15)
                while hold && .now < deadline { try await Task.sleep(for: .milliseconds(15)) }
                try #require(!hold)
                events.append("released")
                return reply("Independent answer.")
            }
            if question == "Later in the same chat." {
                events.append("later")
                return reply("Follow-up answer.")
            }
            if question == "Ask before running." {
                if results.contains("Not authorized") {
                    events.append("declined")
                    return reply("No command was run.")
                }
                if results.contains(#""exitCode":0"#) {
                    events.append("verified")
                    return reply("The marker was appended.")
                }
                if results.contains(#""running":true"#) {
                    try #require(events.filter { $0 == "read" }.count < 4)
                    events.append("read")
                    return reply(#"{"action":"terminal_read","session":"T1","waitSeconds":1}"#)
                }
                events.append("proposed")
                // Append, never replace. A replay would leave a second line.
                return try start(#"printf 'one\n' >> accepted.txt"#)
            }
            throw ModelExecutionError.unexpectedResponse
        }
    }

    private struct Fixture {
        let service: AidesService
        let workspace: UUID
        let hostPair, peerPair: PairingResult
        let route: ChatModelRoute
        let receiver: Receiver
        let marker: URL

        var studio: PairedReviewClient { PairedReviewClient(service, workspace: workspace, pairing: hostPair) }
        var laptop: PairedReviewClient { PairedReviewClient(service, workspace: workspace, pairing: peerPair) }

        func reopened() async throws -> Self {
            Self(service: try await AidesService(host: service.host), workspace: workspace,
                 hostPair: hostPair, peerPair: peerPair, route: route, receiver: receiver, marker: marker)
        }

        static func make(_ root: URL) async throws -> Self {
            let host = try AidesServer.Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path,
                "AIDES_MODEL_CACHE_DIR": root.appending(path: "models").path], deviceDescription: .init(family: .mini))
            let service = try await AidesService(host: host)
            let workspace = try #require(await service.store.snapshot().workspaceID)
            let hostPair = try await service.pair(code: host.createInvite(), name: "Studio")
            let peerPair = try await service.pair(code: host.createInvite(), name: "Laptop")
            var register = DeviceCall(.register, workspace: workspace)
            register.profile = .init(hostPair.deviceID, alias: "Studio", description: host.deviceDescription)
            register.localProof = try host.createDesktopProof(workspace: workspace, device: hostPair.deviceID)
            _ = try await service.deviceCall(register, device: hostPair.deviceID)
            let model = ModelProfile(name: "Queue fixture", kind: .mock, endpoint: "", model: "context-fixture")
            try await service.store.update { $0.app.models.append(model); $0.revise() }
            let app = await service.store.snapshot().app
            let route = try #require(ChatModelRoute(model, in: app))
            let directory = root.appending(path: "pty")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            return Self(service: service, workspace: workspace, hostPair: hostPair, peerPair: peerPair, route: route,
                        receiver: Receiver(directory: directory), marker: directory.appending(path: "accepted.txt"))
        }

        func withRunner(_ body: () async throws -> Void) async throws {
            try await AgentActionReviews.$elapsed.withValue({ receiver.elapsed.withLock { $0 } }) {
                let job = Task {
                    await ModelClient.$stubReceiver.withValue({ try await receiver.answer($0) }) {
                        await service.jobs.start()
                    }
                }
                do { try await body() }
                catch { job.cancel(); await job.value; throw error }
                job.cancel()
                await job.value
            }
        }

        func submit(_ question: String, from client: PairedReviewClient) async throws -> Run {
            let chat = UUID()
            let request = NewMessage(text: question, modelID: route.modelID, approveCloud: false,
                cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
                toolkitMailAccountID: nil, expectedRoute: route, requestID: UUID())
            _ = try await WorkspaceSession.$current.withValue(client.session) {
                _ = try await service.createChat(.init(title: "Test", role: .task, projectID: nil, areaID: nil, id: chat),
                                                 deviceID: client.id)
                return try await service.message(in: chat, input: request, deviceID: client.id)
            }
            return try #require(await service.store.snapshot().runs.first { $0.chatID == chat })
        }

        func wait(_ task: UUID, until condition: (Run) -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(12)
            repeat {
                let run = try #require(await service.store.snapshot().runs.first { $0.id == task })
                if condition(run) { return }
                try #require(run.status == .queued || run.status == .running)
                try await Task.sleep(for: .milliseconds(15))
            } while .now < deadline
            throw StorageError("Timed out waiting for the synthetic approval queue.")
        }

        func holdForeground() async throws -> Run {
            let task = try await submit("Independent question.", from: studio)
            let deadline = ContinuousClock.now + .seconds(8)
            while !(await receiver.events.contains("busy")) && .now < deadline {
                try await Task.sleep(for: .milliseconds(15))
            }
            try #require(await receiver.events.contains("busy"))
            return task
        }

        func waitingForSlot(_ prompt: AgentActionPrompt) async throws {
            let owner = AttemptToken(workspaceID: workspace, taskID: prompt.task, attemptID: try #require(prompt.attempt))
            let deadline = ContinuousClock.now + .seconds(5)
            repeat {
                if await service.jobs.awaitingForeground(owner) { return }
                try await Task.sleep(for: .milliseconds(15))
            } while .now < deadline
            throw StorageError("The reviewed task did not rejoin the foreground queue.")
        }

        func acceptReplacement(of original: AgentActionPrompt, staleProof: String, record: HostActionRecord) async throws {
            let task = original.task
            let (replacement, proof) = try await studio.pending(task)
            try #require(replacement.id != original.id && proof != staleProof)
            #expect(replacement.task == task && replacement.attempt == original.attempt)
            #expect(replacement.requester == original.requester && replacement.offer == original.offer)
            #expect(replacement.modelID == original.modelID && replacement.action == original.action)
            #expect(replacement.value.utf8.elementsEqual(original.value.utf8))
            let state = await service.store.snapshot()
            let pending = try #require(state.runs.first { $0.id == task }?.hostReview)
            #expect(pending.id == record.id && pending.call == record.call && pending.arguments == record.arguments)
            #expect(pending.status == .pending && pending.reviewer == nil && pending.decision == nil)
            #expect(pending.credentialSeal == nil && pending.expires > record.expires)
            #expect(pending.expires > AgentActionReviews.wallNow)
            #expect(state.context.requests[task]?.hostActionAttempt == nil)
            let calls = state.context.calls.values.filter { $0.taskID == task && $0.purpose == .reply }
            #expect(calls.count == 1 && calls.first?.receivedAt != nil)
            // Neither an old decision nor a new ID with the old proof should
            // authorize the operation or spend the new ticket.
            await studio.reject(task, prompt: original.id, proof: staleProof)
            await studio.reject(task, prompt: replacement.id, proof: staleProof)
            await studio.reject(task, prompt: original.id, proof: proof)
            #expect(!FileManager.default.fileExists(atPath: marker.path))
            try await studio.decide(replacement, proof: proof, allow: true)
        }
    }

    @Test(arguments: [true, false])
    func onlyAnApprovalNeedsRenewalAfterExpiringInTheQueue(_ approved: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await Fixture.make(root)
        try await f.withRunner {
            let task = try await f.submit("Ask before running.", from: f.laptop)
            try await f.wait(task.id) { $0.hostReview?.status == .pending }
            let (original, proof) = try await f.studio.pending(task.id)
            let other = try await f.holdForeground()
            try await f.studio.decide(original, proof: proof, allow: approved)
            try await f.waitingForSlot(original)
            let old = try #require(await f.service.store.snapshot().runs.first { $0.id == task.id }?.hostReview)
            try #require(old.status == .pending && old.decision == approved && old.credentialSeal != nil)
            #expect(old.reviewer == f.studio.id && old.expires > AgentActionReviews.wallNow)

            // Advance only the review clocks, and only after the decision
            // has been consumed by the waiting worker. Real work stays held.
            f.receiver.elapsed.withLock { $0 += 121 }
            #expect(old.expires < AgentActionReviews.wallNow)
            #expect(!FileManager.default.fileExists(atPath: f.marker.path))
            #expect(await f.receiver.events == ["proposed", "busy"])
            await f.receiver.release()
            try await f.wait(other.id) { $0.status == .completed }
            if approved { try await f.acceptReplacement(of: original, staleProof: proof, record: old) }
            try await f.wait(task.id) { $0.status == .completed || $0.hostReview?.decision == nil }
            let final = await f.service.store.snapshot()
            let run = try #require(final.runs.first { $0.id == task.id })
            try #require(run.status == .completed)
            let review = try #require(run.hostReview)
            #expect(review.id == old.id && review.call == old.call && review.attempt == old.attempt)
            #expect(review.arguments == old.arguments && review.reviewer == old.reviewer && review.decision == approved)
            if approved {
                #expect(review.status == .returned && review.resultDigest != nil && review.exitCode == 0)
                #expect(try String(contentsOf: f.marker, encoding: .utf8) == "one\n")
                #expect(await f.receiver.events.filter { $0 != "read" } == ["proposed", "busy", "released", "verified"])
            } else {
                #expect(review.status == .declined && review.resultDigest == nil)
                #expect(final.context.requests[task.id]?.hostActionAttempt == nil)
                #expect(!FileManager.default.fileExists(atPath: f.marker.path))
                #expect(await f.receiver.events == ["proposed", "busy", "released", "declined"])
            }
        }
    }

    enum Decision: Sendable { case allow, cancel, revoke }

    @Test(arguments: [Decision.allow, .cancel, .revoke])
    func pairedApprovalParksTheSamePTYUntilTheForegroundIsFree(_ decision: Decision) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await Fixture.make(root)
        try await f.withRunner {
            let task = try await f.submit("Start the sample.", from: f.laptop)
            try await f.wait(task.id) { $0.hostReview?.status == .pending }
            let (start, proof) = try await f.studio.pending(task.id)
            try #require(start.action == "terminal_start_in" && start.requester == f.laptop.id && start.offer.host == f.studio.id)
            try await f.studio.decide(start, proof: proof, allow: true)
            let (input, ticket) = try await f.laptop.pending(task.id)
            try #require(input.action == "terminal_write" && input.session == "T1" && input.value == "BLUE-07\n")
            try #require(input.attempt == start.attempt)

            // An earlier queue entry in this chat cannot overtake the review.
            var later: UUID?
            if decision == .allow {
                let queue = ChatFollowUpRequest(workspaceID: start.offer.workspace, chatID: task.chatID,
                    taskID: task.id, originMessageID: task.inputMessageID, attemptID: start.attempt, requestID: UUID(),
                    mode: .queue, text: "Later in the same chat.", expectedRoute: f.route, approveCloud: false)
                _ = try await f.service.followUp(in: task.chatID, input: queue, deviceID: f.studio.id)
                later = try #require(await f.service.store.snapshot().context.requests.values.first {
                    $0.queuedAfter == task.id
                }?.taskID)
            }
            let other = try await f.holdForeground()
            let state = await f.service.store.snapshot()
            #expect(state.runs.first { $0.id == task.id }?.hostReview?.status == .pending)
            #expect(state.runs.first { $0.id == other.id }?.status == .running)
            if let later { #expect(state.runs.first { $0.id == later }?.status == .queued) }
            try await f.laptop.decide(input, proof: ticket, allow: true)
            try await f.waitingForSlot(input)
            let held = try #require(await f.service.store.snapshot().runs.first { $0.id == task.id }?.hostReview)
            #expect(held.status == .pending && held.decision == true && held.reviewer == f.laptop.id)
            #expect(!FileManager.default.fileExists(atPath: f.marker.path))
            #expect(await f.receiver.events.last == "busy")
            if decision != .allow { f.receiver.elapsed.withLock { $0 += 121 } }
            switch decision {
            case .allow: break
            case .cancel: _ = try await f.service.cancelTask(task.id, deviceID: f.studio.id)
            case .revoke: _ = try await f.service.revoke(f.laptop.id, deviceID: f.studio.id)
            }
            await f.receiver.release()
            try await f.wait(other.id) { $0.status == .completed }
            if let later {
                try await f.wait(task.id) { $0.status == .completed }
                try await f.wait(later) { $0.status == .completed }
                #expect(try String(contentsOf: f.marker, encoding: .utf8) == "BLUE-07")
                #expect(await f.receiver.events.filter { $0 != "read" } == ["start", "input", "busy", "released", "verified", "later"])
            } else {
                try await f.wait(task.id) { $0.status == .cancelled }
            }
            let final = await f.service.store.snapshot()
            let calls = final.context.calls.values.filter { $0.taskID == task.id && $0.purpose == .reply }
            #expect(!calls.isEmpty && calls.allSatisfy { $0.attemptID == start.attempt && $0.receivedAt != nil })
        }
        if decision != .allow {
            #expect(!FileManager.default.fileExists(atPath: f.marker.path))
            #expect(await f.receiver.events.last == "released")
        }
    }

    @Test func steeringWhileParkedMustReacquireTheSlotBeforeAnswering() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await Fixture.make(root)
        try await f.withRunner {
            let task = try await f.submit("Ask before running.", from: f.laptop)
            try await f.wait(task.id) { $0.hostReview?.status == .pending }
            let (prompt, proof) = try await f.studio.pending(task.id)
            let other = try await f.holdForeground()
            try await f.studio.decide(prompt, proof: proof, allow: true)
            // The decision arrived, but the foreground is still occupied.
            // A later amendment must win at the actual handoff boundary.
            try await f.waitingForSlot(prompt)
            f.receiver.elapsed.withLock { $0 += 121 }
            let update = ChatFollowUpRequest(workspaceID: f.workspace, chatID: task.chatID, taskID: task.id,
                originMessageID: task.inputMessageID, attemptID: prompt.attempt, requestID: UUID(),
                mode: .steer, text: Receiver.amendment, expectedRoute: f.route, approveCloud: false)
            _ = try await f.service.followUp(in: task.chatID, input: update, deviceID: f.laptop.id)
            let paused = await f.service.store.snapshot()
            #expect(paused.runs.first { $0.id == task.id }?.hostReview?.status == .expired)
            #expect(await f.receiver.events == ["proposed", "busy"])
            await f.receiver.release()
            try await f.wait(other.id) { $0.status == .completed }
            try await f.wait(task.id) { $0.status == .completed }
            let final = await f.service.store.snapshot()
            let pin = try #require(final.context.requests[task.id])
            #expect(pin.attemptID == prompt.attempt && pin.hostActionAttempt == nil)
            #expect(pin.followUps?.last?.display.status == .applied)
            #expect(!FileManager.default.fileExists(atPath: f.marker.path))
            #expect(await f.receiver.events == ["proposed", "busy", "released", "amended"])
            #expect(final.app.chats.first { $0.id == task.chatID }?.messages.last?.text == "Blue.")
        }
    }

    private func checkReceipt(_ fixture: Fixture, task: UUID, after cursor: SyncCursor, canResume: Bool) async throws {
        for device in [fixture.studio.id, fixture.laptop.id] {
            let full = try await fixture.service.bootstrap(deviceID: device)
            let delta = try await fixture.service.changes(after: cursor, deviceID: device, timeout: .zero)
            let summary = try #require(full.state.tasks.first { $0.id == task })
            let change = try #require(delta.commits.flatMap(\.patches).compactMap(\.task).last { $0.id == task })
            for value in [summary, change] {
                #expect(value.status == .waiting && value.hostRecovery == .receiptSaved && value.hostExitCode == 0)
                #expect((value.reselectForNewMessage == false) == canResume)
                #expect(value.agentActionReview != true)
            }
        }
    }

    @Test(arguments: [false, true])
    func closedPTYCanResumeAfterRateLimitOnlyWithCurrentCredentials(_ replaceReviewer: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await Fixture.make(root)
        await f.receiver.limitReplyAfterExit()
        let task = try await f.submit("Start the sample.", from: f.laptop)
        let cursor = try await f.service.bootstrap(deviceID: f.studio.id).cursor
        try await f.withRunner {
            try await f.wait(task.id) { $0.hostReview?.status == .pending }
            let (start, proof) = try await f.studio.pending(task.id)
            try #require(start.action == "terminal_start_in")
            try await f.studio.decide(start, proof: proof, allow: true)
            let (input, ticket) = try await f.laptop.pending(task.id)
            try #require(input.action == "terminal_write" && input.session == "T1" && input.value == "BLUE-07\n")
            try await f.laptop.decide(input, proof: ticket, allow: true)
            try await f.wait(task.id) { $0.status == .waiting }
        }
        try await checkReceipt(f, task: task.id, after: cursor, canResume: true)
        let reboot = try await f.reopened()
        try await checkReceipt(reboot, task: task.id, after: cursor, canResume: true)
        let service = reboot.service
        let saved = try #require(await service.store.snapshot().runs.first { $0.id == task.id })
        let write = try #require(saved.hostReview)
        #expect(write.action == .write && write.status == .returned && write.running == false && write.exitCode == 0)
        #expect(saved.hostActionHistory?.first?.action == .startIn && saved.hostActionHistory?.count == 1)
        #expect(try await service.store.claimQueuedReply() == nil)
        #expect(try String(contentsOf: f.marker, encoding: .utf8) == "BLUE-07")
        let event = try #require(try await service.taskProgress(task.id, after: 0, deviceID: f.laptop.id).summary)
        if replaceReviewer {
            // The first approval came from Studio. Keeping its device ID
            // paired does not preserve an old credential or a stale sync hint.
            try await service.store.update { state in
                state.tokenOwners[f.studio.session.credential] = nil
                state.tokenOwners[AidesServer.Host.digest(AidesServer.Host.token())] = f.studio.id
                state.revise()
            }
            try await checkReceipt(reboot, task: task.id, after: cursor, canResume: false)
            await #expect(throws: (any Error).self) {
                try await service.resumeTask(task.id, after: event.sequence, deviceID: f.laptop.id)
            }
            #expect(await f.receiver.events.last == "limited")
            return
        }
        _ = try await service.resumeTask(task.id, after: event.sequence, deviceID: f.laptop.id)
        try await reboot.withRunner { try await reboot.wait(task.id) { $0.status == .completed } }
        let end = await service.store.snapshot()
        let run = try #require(end.runs.first { $0.id == task.id })
        #expect(run.hostReview?.id == write.id && run.hostActionHistory?.count == 1)
        let replies = end.context.calls.values.filter { $0.taskID == task.id && $0.purpose == .reply && $0.attemptID != write.attempt }
        #expect(replies.count == 1 && replies.first?.receivedAt != nil)
        #expect(end.app.chats.first { $0.id == task.chatID }?.messages.last?.text == "Fresh answer after the interruption.")
        #expect(await f.receiver.events.filter { $0 != "read" } == ["start", "input", "limited", "resumed"])
        #expect(try String(contentsOf: f.marker, encoding: .utf8) == "BLUE-07")
    }

    @Test func shutdownJoinsAllParkedWorkersAndRejectsTheirOldTicketsAfterRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await Fixture.make(root)
        var tickets: [(AgentActionPrompt, String)] = []
        try await f.withRunner {
            for client in [f.laptop, f.studio] {
                let task = try await f.submit("Ask before running.", from: client)
                try await f.wait(task.id) { $0.hostReview?.status == .pending }
                tickets.append(try await f.laptop.pending(task.id))
            }
            #expect(await f.receiver.events == ["proposed", "proposed"])
        }
        let reboot = try await f.reopened()
        let restored = await reboot.service.store.snapshot()
        for (prompt, ticket) in tickets {
            let run = try #require(restored.runs.first { $0.id == prompt.task })
            #expect(run.status == .waiting && run.hostReview?.status == .expired)
            #expect(restored.context.calls.values.filter { $0.taskID == run.id && $0.receivedAt != nil }.count == 1)
            await reboot.laptop.reject(run.id, prompt: prompt.id, proof: ticket)
        }
        #expect(try await reboot.service.store.claimQueuedReply() == nil)

        // The unexecuted proposal can be reconsidered only after explicitly
        // resuming. Even an identical command needs a fresh ticket.
        let (old, stale) = try #require(tickets.first)
        _ = try await reboot.service.resumeTask(old.task, deviceID: reboot.studio.id)
        try await reboot.withRunner {
            try await reboot.wait(old.task) { $0.hostReview?.status == .pending }
            let (fresh, ticket) = try await reboot.laptop.pending(old.task)
            #expect(fresh.id != old.id && fresh.attempt != old.attempt && fresh.value == old.value)
            await reboot.laptop.reject(old.task, prompt: fresh.id, proof: stale)
            try await reboot.laptop.decide(fresh, proof: ticket, allow: false)
            try await reboot.wait(old.task) { $0.status == .completed }
        }
        let finished = await reboot.service.store.snapshot()
        let resumed = try #require(finished.runs.first { $0.id == old.task })
        #expect(resumed.hostReview?.status == .declined && resumed.hostActionHistory?.first?.status == .expired)
        #expect(!FileManager.default.fileExists(atPath: f.marker.path))
        #expect(await f.receiver.events == ["proposed", "proposed", "proposed", "declined"])
    }
}
#endif
