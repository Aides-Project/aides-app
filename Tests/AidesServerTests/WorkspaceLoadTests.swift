@testable import AidesCore
@testable import AidesServer
import AidesExecution
import Foundation
import Testing

struct WorkspaceLoadTests {
    private struct Sample {
        let traffic: StoreWriteTraffic
        let events: Int
        let draft: Int
    }

    @Test func counterStillWritesSnapshotWhileDraftCostIsIndependentOfHistory() async throws {
        let small = try await measure(messages: 100)
        let large = try await measure(messages: 10_000)
        #expect(large.events > small.events * 80)
        #expect(large.traffic.snapshotBytes > small.traffic.snapshotBytes * 80)
        #expect(large.traffic.nextPrivateBytesEncoded == 0 && small.traffic.nextPrivateBytesEncoded == 0)
        #expect(large.draft == small.draft)
    }

    private func measure(messages count: Int) async throws -> Sample {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path])
        let service = try await AidesService(host: host)
        let device = try await service.pair(code: host.createInvite(), name: "Fixture").deviceID
        let store = service.store
        let text = String(repeating: "x", count: 64)
        let chatID = UUID()
        let origin = Message(text, role: .user)
        let work = Run(chatID: chatID, input: origin, modelID: nil)
        try await store.update { state in
            var chat = Chat(title: "Fixture", role: .task, id: chatID)
            for _ in 0..<(count / 2 - 1) {
                let user = Message(text, role: .user)
                let reply = Message(text, role: .assistant)
                chat.messages += [user, reply]
                state.context.summaries[reply.id] = TurnSummary(chatID: chatID, user: user.id,
                    reply: reply.id, excerpt: "private-summary", revision: 1)
            }
            chat.messages += [Message(text, role: .user), origin]
            state.app.chats = [chat]
            state.runs = [work]
            state.runs[0].status = .running
            state.revise()
        }

        let before = await store.snapshot()
        await store.beginMeasuringWrites()
        try await store.update { state in
            state.app.metrics.requests += 1
            state.revise()
        }
        let after = await store.snapshot()
        let writes = await store.measuredWrites
        let traffic = try #require(writes)
        #expect(traffic.commits == 1)
        let snapshotBytes = try AppJSON.encoder().encode(after).count
        #expect(traffic.snapshotBytes == snapshotBytes)
        #expect(traffic.previousPrivateBytesEncoded == 0 && traffic.nextPrivateBytesEncoded == 0)
        #expect(traffic.privateBytesWritten == 0 && traffic.privateRowsChanged == 0)

        let snapshot = try await service.state(after: before.app.revision, deviceID: device)
        let events = try AppJSON.encoder().encode(snapshot)
        #expect(snapshot.chats.first?.messages.count == count)
        #expect(events.range(of: Data("private-summary".utf8)) == nil)
        #expect(events.range(of: Data("\"threads\"".utf8)) != nil)

        let notifications = ReplyNotifications()
        let token = AttemptToken(workspaceID: try #require(after.workspaceID), taskID: work.id, attemptID: UUID())
        await notifications.begin(token, chatID: chatID, origin: origin.id)
        let stream = try await notifications.openStream(token)
        await notifications.append("草稿", owner: token, stream: stream)
        let preview = try await notifications.preview(after: nil, byteCount: 0)
        let draft = try AppJSON.encoder().encode(preview)
        #expect(preview.preview?.text == "草稿")
        #expect(draft.range(of: Data("\"threadID\"".utf8)) != nil)
        #expect(draft.range(of: Data(text.utf8)) == nil)
        #expect(await store.measuredWrites == traffic)
        #expect(await store.snapshot().app.revision == snapshot.revision)
        print("workspace-load messages=\(count) events=\(events.count) snapshotWritten=\(traffic.snapshotBytes) " +
              "oldRowsEncoded=\(traffic.previousPrivateBytesEncoded) newRowsEncoded=\(traffic.nextPrivateBytesEncoded) " +
              "privateWritten=\(traffic.privateBytesWritten) draft=\(draft.count)")
        return Sample(traffic: traffic, events: events.count, draft: draft.count)
    }
}

extension WorkspaceLoadTests {
    private struct Fixture {
        let state: ServerState
        let device: UUID
        let model: ModelProfile
        let claim: ClaimedReply
        let search = UUID()
        let verify = UUID()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
    }

    private struct Cost {
        let page: SyncPage
        let bytes: Int
        let writes: StoreWriteTraffic
    }

    private struct Profile {
        let bootstrap: Int
        let empty: Cost
        let search: Cost
        let verify: Cost
        let reserve: Cost
        let account: Cost
        let complete: Cost
    }

    @Test func durableProgressCostDoesNotScaleWithChatOrSummaryHistory() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = try await AidesService(host: Host(environment: ["AIDES_DATA_DIR": root.path]))
        let device = try await service.pair(code: service.host.createInvite(), name: "Fixture").deviceID
        let model = ModelProfile(name: "Local", kind: .mock, endpoint: "", model: "fixture")
        let chat = Chat(title: "Fixture", role: .task)
        try await service.store.update { state in
            state.app.models = [model]
            state.app.chats = [chat]
        }
        let input = NewMessage(text: String(repeating: "x", count: 64), modelID: model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, selection: nil)
        _ = try await service.message(in: chat.id, input: input, deviceID: device)
        let claimed = try await service.store.claimQueuedReply()
        let fixture = Fixture(state: await service.store.snapshot(), device: device, model: model, claim: try #require(claimed))

        // Reuse every public identity and timestamp. Only the history and the log generation differ.
        let small = try await profile(fixture, messages: 100)
        let large = try await profile(fixture, messages: 10_000)
        #expect(large.bootstrap > small.bootstrap * 50)
        for (a, b) in [(small.empty, large.empty), (small.search, large.search), (small.verify, large.verify)] {
            #expect(a.bytes == b.bytes)
            #expect(a.writes == b.writes)
            #expect(a.page.commits.flatMap(\.events) == b.page.commits.flatMap(\.events))
        }
        for (a, b) in [(small.reserve, large.reserve), (small.account, large.account), (small.complete, large.complete)] {
            #expect(a.writes.snapshotBytes > 0)
            #expect(b.writes.snapshotBytes > a.writes.snapshotBytes * 50)
            // One changed request/receipt must cost the same independently
            // of the number of unrelated summaries in the workspace.
            #expect(b.writes.previousPrivateBytesEncoded == a.writes.previousPrivateBytesEncoded)
            #expect(b.writes.nextPrivateBytesEncoded == a.writes.nextPrivateBytesEncoded)
            #expect(b.writes.privateRowsChanged == a.writes.privateRowsChanged)
            #expect(a.writes.nextPrivateBytesEncoded > 0 && b.writes.privateRowsChanged > 0)
        }
    }

    private func profile(_ fixture: Fixture, messages count: Int) async throws -> Profile {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = try await AidesService(host: Host(environment: ["AIDES_DATA_DIR": root.path]))
        let store = service.store
        let claim = fixture.claim
        let device = fixture.device
        try await store.update { state in
            state = fixture.state
            var history: [Message] = []
            let text = String(repeating: "x", count: 64)
            for _ in 0..<(count / 2 - 1) {
                let user = Message(text, role: .user)
                let reply = Message(text, role: .assistant)
                history += [user, reply]
                state.context.summaries[reply.id] = TurnSummary(chatID: claim.chatID, user: user.id,
                    reply: reply.id, excerpt: "private-summary", revision: 1)
            }
            history.append(Message(text, role: .user))
            state.app.chats[0].messages.insert(contentsOf: history, at: 0)
            state.revise()
        }
        await store.beginMeasuringWrites()
        let baseline = try await service.bootstrap(deviceID: device)
        let snapshot = try AppJSON.encoder().encode(baseline)
        #expect(snapshot.range(of: Data("private-summary".utf8)) == nil)
        #expect(baseline.state.chats.first?.messages.count == count)
        #expect(baseline.progress.map(\.attemptID) == [claim.owner.attemptID])
        #expect(await store.measuredWrites == StoreWriteTraffic())
        print("workspace-load messages=\(count) bootstrap=\(snapshot.count)")

        // Capture the full encoded page and all writes up through its authorized re-read.
        func sample(_ label: String, after cursor: SyncCursor, action: () async throws -> Void) async throws -> Cost {
            await store.beginMeasuringWrites()
            try await action()
            let page = try await service.changes(after: cursor, deviceID: device, timeout: .zero)
            let body = try AppJSON.encoder().encode(page)
            let measured = await store.measuredWrites
            let writes = try #require(measured)
            #expect(!page.reset && !page.hasMore)
            #expect(page.commits.allSatisfy { !$0.invalidate })
            #expect(body.range(of: Data("private-summary".utf8)) == nil)
            #expect(body.range(of: Data("\"threads\"".utf8)) == nil)
            #expect(body.count < 4_096)
            print("workspace-load messages=\(count) stage=\(label) response=\(body.count) auxiliary=\(writes.auxiliaryBytes) " +
                  "main=\(writes.snapshotBytes) old=\(writes.previousPrivateBytesEncoded) " +
                  "new=\(writes.nextPrivateBytesEncoded) privateWritten=\(writes.privateBytesWritten)")
            return Cost(page: page, bytes: body.count, writes: writes)
        }

        let empty = try await sample("empty", after: baseline.cursor) {}
        #expect(empty.writes == StoreWriteTraffic())
        #expect(empty.page.commits.isEmpty && empty.page.cursor == baseline.cursor)
        let search = try await sample("progress", after: empty.page.cursor) {
            _ = try await store.recordProgress(claim, stepID: fixture.search, expectedStep: 0,
                                               phase: .searching, now: fixture.now)
        }
        let verify = try await sample("checkpoint", after: search.page.cursor) {
            let pin = try #require(fixture.state.context.requests[claim.run.id])
            let location = SourceLocation(fixture.search, version: 1, position: "L1–1 · 1")
            let point = VerifiedEvidence.Point(location, "synthetic evidence")
            let read = VerifiedEvidence.Read(operation: .search_resources, target: location,
                fingerprint: try TaskBasis.fingerprint("synthetic query"), outcome: .hit, points: [point])
            var checkpoint = TaskCheckpoint(claim: claim, step: 2)
            checkpoint.evidence = try VerifiedEvidence(pin, consulted: [.document(fixture.search, 1, .excerpt)],
                                                        operations: [read])
            checkpoint.decision = AgentLoop()
            checkpoint.device = device
            checkpoint.accounted = 0
            _ = try await store.recordProgress(claim, stepID: fixture.verify, expectedStep: 1, phase: .verified,
                verified: 1, missing: 1, checkpoint: checkpoint, now: fixture.now)
        }
        for cost in [search, verify] {
            #expect(cost.page.revision == baseline.state.revision)
            #expect(cost.page.commits.count == 1)
            let commit = try #require(cost.page.commits.first)
            #expect(commit.events.count == 1 && commit.patches.isEmpty && commit.metrics == nil)
            #expect(cost.writes.auxiliaryBytes > 0)
            #expect(cost.writes.snapshotBytes == 0 && cost.writes.privateBytesWritten == 0)
            #expect(cost.writes.previousPrivateBytesEncoded == 0 && cost.writes.nextPrivateBytesEncoded == 0)
        }
        #expect(verify.writes.auxiliaryBytes > search.writes.auxiliaryBytes)
        #expect(await store.snapshot().app.revision == baseline.state.revision)

        let lookup = CallResult(id: UUID(), output: .init(text: "private-result", inputTokens: 10, outputTokens: 2))
        let reserve = try await sample("reserve", after: verify.page.cursor) {
            try await store.update { state in
                try state.reserveCall(lookup.id, for: claim, purpose: .lookup, modelID: fixture.model.id)
                state.context.calls[lookup.id]?.dispatchedAt = .now
            }
        }
        #expect(reserve.page.commits.isEmpty)
        let account = try await sample("account", after: reserve.page.cursor) {
            try await store.update { state in
                if state.receive(lookup, for: claim.owner) { state.revise() }
            }
        }
        #expect(account.page.commits.first?.metrics?.requests == 1)
        let answer = CallResult(id: UUID(), output: .init(text: String(repeating: "y", count: 64),
                                                         inputTokens: 20, outputTokens: 16))
        try await store.update { state in
            try state.reserveCall(answer.id, for: claim, purpose: .reply, modelID: fixture.model.id)
            state.context.calls[answer.id]?.dispatchedAt = .now
        }
        let complete = try await sample("complete", after: account.page.cursor) {
            try await store.update { state in
                try state.completeReply(claim, model: fixture.model, result: answer, trace: .init())
            }
        }
        #expect(complete.page.commits.count == 1)
        let terminal = try #require(complete.page.commits.first)
        #expect(terminal.events.map(\.status) == [.completed])
        #expect(terminal.metrics?.requests == 2)
        #expect(terminal.patches.compactMap { $0.message?.id } == [claim.run.id])
        #expect(terminal.patches.first?.originMessageID == claim.origin)
        #expect(await store.snapshot().app.chats[0].messages.count == count + 1)
        return Profile(bootstrap: snapshot.count, empty: empty, search: search, verify: verify,
                       reserve: reserve, account: account, complete: complete)
    }
}

extension WorkspaceLoadTests {
    @Test(.timeLimit(.minutes(1)))
    func cancelledAndImmediatePollsReleaseObservers() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let service = try await AidesService(host: Host(environment: ["AIDES_DATA_DIR": directory.path]))
        let device = try await service.pair(code: service.host.createInvite(), name: "Observer").deviceID
        let base = try await service.bootstrap(deviceID: device)
        let poll = Task { try await service.changes(after: base.cursor, deviceID: device) }
        while await service.store.observerCount == 0 {
            try Task.checkCancellation()
            await Task.yield()
        }
        poll.cancel()
        await #expect(throws: CancellationError.self) { try await poll.value }
        #expect(await service.store.observerCount == 0)
        try await service.store.update { state in state.revise() }
        let immediate = try await service.changes(after: base.cursor, deviceID: device)
        #expect(immediate.commits.count == 1 && immediate.commits[0].invalidate)
        #expect(await service.store.observerCount == 0)
    }
}

extension WorkspaceLoadTests {
    private struct PairCost {
        let main: Int
        let privateRows: Int
        let bootstrap: Int
        let checkpoint: Int
        let final: Int
    }

    @Test func pairedHistoryCostAndBodyCopies() async throws {
        let small = try await measurePairs(100)
        let large = try await measurePairs(10_000)
        #expect(large.main > small.main * 50)
        #expect(large.privateRows > small.privateRows * 50)
        #expect(large.bootstrap > small.bootstrap * 50)
        #expect(large.checkpoint == small.checkpoint)
        #expect(large.final == small.final)
    }

    private func measurePairs(_ size: Int) async throws -> PairCost {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = try await AidesService(host: Host(environment: ["AIDES_DATA_DIR": root.path]))
        let device = try await service.pair(code: service.host.createInvite(), name: "Fixture").deviceID
        let model = ModelProfile(name: "Fixture", kind: .mock, endpoint: "", model: "fixture")
        let store = service.store
        let chatID = UUID()
        let firstInput = String(repeating: "I", count: 64)
        let firstOutput = String(repeating: "O", count: 64)
        let started = ContinuousClock.now
        try await store.update { state in
            state.app.models = [model]
            var chat = Chat(title: "Pairs", role: .task, id: chatID)
            for pair in 0..<(size / 2) {
                let user = Message(pair == 0 ? firstInput : String(repeating: "x", count: 64), role: .user)
                let answer = Message(pair == 0 ? firstOutput : String(repeating: "y", count: 64), role: .assistant)
                chat.messages += [user, answer]
                var run = Run(chatID: chatID, input: user, modelID: model.id, id: answer.id)
                run.status = .completed
                state.runs.append(run)
                state.context.summaries[answer.id] = TurnSummary(chatID: chatID, user: user.id,
                    reply: answer.id, excerpt: "private-summary", revision: 1)
            }
            state.app.chats = [chat]
            state.revise()
        }
        let seed = started.duration(to: .now)
        let input = NewMessage(text: "Active", modelID: model.id, approveCloud: false, cloudPreferenceRevision: nil,
            computerObservation: nil, attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil, selection: nil)
        _ = try await service.message(in: chatID, input: input, deviceID: device)
        let claim = try #require(try await store.claimQueuedReply())
        let claimed = await store.snapshot()
        #expect(claimed.context.transitions?.indices == [size / 2])
        #expect(claimed.context.transitions?.revision == claimed.app.revision)
        // Check the actual SQLite payloads independently of the encoder and API projection.
        let (main, privateSize, leaked) = try await store.inspect { _, tx in
            let main = try tx.rows("SELECT payload FROM state WHERE id=1").first
            let privateSize = try tx.number("SELECT SUM(length(payload)) FROM context_v1")
            let leaked = try tx.number("""
                SELECT count(*) FROM (
                    SELECT payload FROM context_v1 UNION ALL SELECT payload FROM sync_v1_log
                    UNION ALL SELECT payload FROM sync_v1_events UNION ALL SELECT payload FROM sync_v1_summary
                    UNION ALL SELECT payload FROM sync_v1_checkpoint
                ) WHERE instr(payload, ?) > 0 OR instr(payload, ?) > 0
                """, [.blob(Data(firstInput.utf8)), .blob(Data(firstOutput.utf8))])
            return (main, privateSize, leaked)
        }
        #expect(leaked == 0)
        let payload = try #require(main)
        let privateBytes = Int(try #require(privateSize))
        let disk = String(decoding: payload, as: UTF8.self)
        let userCopies = disk.components(separatedBy: firstInput).count - 1
        let answerCopies = disk.components(separatedBy: firstOutput).count - 1
        #expect(userCopies == 1 && answerCopies == 1)
        let bootstrapStart = ContinuousClock.now
        let base = try await service.bootstrap(deviceID: device)
        let bytes = try AppJSON.encoder().encode(base).count
        let bootstrap = bootstrapStart.duration(to: .now)
        #expect(base.state.tasks.count == size / 2 + 1)
        await store.beginMeasuringWrites()
        let begin = ContinuousClock.now
        _ = try await store.recordProgress(claim, stepID: UUID(), expectedStep: 0, phase: .verified,
            verified: 1, checkpoint: .init(claim: claim, step: 1))
        let stepPage = try await service.changes(after: base.cursor, deviceID: device, timeout: .zero)
        let pageBytes = try AppJSON.encoder().encode(stepPage).count
        let stepTime = begin.duration(to: .now)
        let step = try #require(await store.measuredWrites)
        #expect(step.snapshotBytes == 0 && step.previousPrivateBytesEncoded == 0 && step.nextPrivateBytesEncoded == 0)
        #expect(stepPage.commits.count == 1 && !stepPage.commits[0].invalidate)
        #expect(step.privateBytesWritten == 0 && step.auxiliaryBytes > 0 && pageBytes < 4096)
        await store.beginMeasuringWrites()
        let callID = UUID()
        let reserveStart = ContinuousClock.now
        try await store.update { current in
            try current.reserveCall(callID, for: claim, purpose: .reply, modelID: model.id)
            current.context.calls[callID]?.dispatchedAt = .now
        }
        let reserveTime = reserveStart.duration(to: .now)
        let reserve = try #require(await store.measuredWrites)
        #expect(reserve.snapshotBytes > 0 && reserve.previousPrivateBytesEncoded == 0)
        #expect(reserve.privateRowsChanged == 1 && reserve.privateBytesWritten == reserve.nextPrivateBytesEncoded)
        await store.beginMeasuringWrites()
        let finalStart = ContinuousClock.now
        try await store.update { current in
            let result = CallResult(id: callID, output: .init(text: "Final", inputTokens: 3, outputTokens: 1))
            try current.completeReply(claim, model: model, result: result, trace: .init())
        }
        let tail = try await service.changes(after: stepPage.cursor, deviceID: device, timeout: .zero)
        let finalBytes = try AppJSON.encoder().encode(tail).count
        let finishTime = finalStart.duration(to: .now)
        let finish = try #require(await store.measuredWrites)
        #expect(tail.commits.count == 1 && tail.commits.first?.patches.first?.message?.text == "Final")
        #expect(finish.snapshotBytes > 0 && finish.previousPrivateBytesEncoded == reserve.nextPrivateBytesEncoded)
        #expect(finalBytes < 4096)
        print("paired-load messages=\(size) copies=\(userCopies)/\(answerCopies) main=\(payload.count) private=\(privateBytes) " +
              "seed=\(seed) bootstrap=\(bytes) time=\(bootstrap) " +
              "checkpoint=\(pageBytes)/\(step.auxiliaryBytes) time=\(stepTime) " +
              "reserve=\(reserve.snapshotBytes)/\(reserve.previousPrivateBytesEncoded)/\(reserve.nextPrivateBytesEncoded) time=\(reserveTime) " +
              "finish=\(finish.snapshotBytes)/\(finish.previousPrivateBytesEncoded)/\(finish.nextPrivateBytesEncoded) " +
              "page=\(finalBytes) time=\(finishTime)")
        return PairCost(main: payload.count, privateRows: privateBytes, bootstrap: bytes,
                        checkpoint: pageBytes, final: finalBytes)
    }
}
