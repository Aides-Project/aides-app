import AidesCore
@testable import AidesExecution
import Foundation
import Synchronization
import Testing
@testable import AidesServer

struct HomeSchedulerTests {
    @Test func timerRechecksWithoutAnyHomeRequestOrInterveningWrite() async throws {
        let f = try await ActionFixture(cloud: false, storageOnly: true)
        defer { f.base.cleanup() }
        try await f.proposeChange()
        let service = f.service
        let before = await f.latest()
        let version = try #require(before.homeAgent?.entries.keys.first)
        let due = Date.now.addingTimeInterval(0.35)
        try await service.store.update {
            $0.homeAgent?.entries[version]?.read = true
            $0.homeAgent?.entries[version]?.snoozedUntil = due
            $0.revise()
        }
        let observer = Task { await service.homeCoordinator.start(service) }
        defer { observer.cancel() }
        let clock = ContinuousClock()
        let limit = clock.now + .seconds(5)
        while await f.latest().homeAgent?.entries[version]?.snoozedUntil != nil && clock.now < limit {
            try await Task.sleep(for: .milliseconds(25))
        }
        let after = await f.latest()
        #expect(after.homeAgent?.entries[version]?.read == false)
        #expect(after.app.revision == before.app.revision + 2)
        try await Task.sleep(for: .milliseconds(400))
        #expect(await f.latest().app.revision == after.app.revision)
        observer.cancel()
        await observer.value
    }

    @Test func onlyRunnableForegroundWorkDefersAHomeAssessment() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let parent = try await chat.submit("Prepare the agenda.")
        let state = await f.service.store.snapshot()
        let queue = ChatFollowUpRequest(workspaceID: parent.owner.workspaceID, chatID: parent.chatID,
            taskID: parent.run.id, originMessageID: parent.origin, attemptID: parent.owner.attemptID,
            requestID: UUID(), mode: .queue, text: "Then save a copy.",
            expectedRoute: try #require(ChatModelRoute(f.model, in: state.app)), approveCloud: false)
        _ = try await f.service.followUp(in: parent.chatID, input: queue, deviceID: f.peer)
        #expect(await f.service.store.snapshot().homeForegroundBusy)
        try await f.service.store.update { try $0.stopReply(parent, status: .waiting, reason: "needsInput") }
        let waiting = await f.service.store.snapshot()
        #expect(waiting.runs.last?.status == .queued && waiting.claimableReply == nil)
        #expect(!waiting.homeForegroundBusy)
        _ = try await f.service.cancelTask(parent.run.id, deviceID: f.owner)
        let ready = await f.service.store.snapshot()
        #expect(ready.claimableReply != nil && ready.homeForegroundBusy)
    }

    @Test func temporaryBackoffDoesNotBlockAReplacementModelOrExpiredVersion() {
        var retries = HomeBackoff()
        let first = UUID(), next = UUID()
        let now = Date.now
        retries.deferAttempt("v1", model: first, now: now, interrupted: false)
        #expect(retries.blocked(model: first, now: now).contains("v1"))
        #expect(!retries.blocked(model: next, now: now).contains("v1"))
        #expect(retries.blocked(model: first, now: now.addingTimeInterval(901)).isEmpty)
        retries.deferAttempt("v2", model: first, now: now, interrupted: true)
        #expect(retries.blocked(model: first, now: now).contains("v2"))
        retries.retain(["v2"], model: first)
        #expect(retries.blocked(model: first, now: now) == ["v2"])
        retries.retain([], model: first)
        #expect(retries.next(after: now) == nil)
    }

    #if DEBUG
    private func connectionObservation(_ f: AccountFixture) async throws -> HomeObservation {
        let connection = try await f.connect()
        for area in [f.area, f.second] {
            let (binding, _) = try await f.bind(connection, in: area)
            _ = try await f.manage("automate", ["binding": .id(binding.id), "name": .string("Sync " + area.name),
                "operation": .string("refresh"), "network": .bool(true), "budget": .int(8),
                "trigger": .string("schedule"), "schedule": .string("14:00"),
                "input": .object([:]), "timeZone": .string("UTC")], as: f.remote.id)
        }
        let model = ModelProfile(name: "Local", kind: .mlx, endpoint: "", model: "fixture",
                                 downloadAvailable: true, contextLength: 512)
        let store = f.service.store
        try await store.update { state in
            _ = try state.requireReauthorization(connection.id, retired: false)
            state.app.models.append(model)
            state.revise()
        }
        try await store.update { state in
            state.homeAgent?.settings.modelID = model.id
            state.revise()
        }
        // Both devices see the same source before either opens Home.
        let state = await store.snapshot()
        let work = try #require(HomeObservation.next(in: state, model: model, now: .now, excluding: []))
        #expect(work.item.kind == .connection && work.item.connectionID == connection.id && work.item.count == 2)
        #expect(state.homeCandidates(for: f.owner.id, now: .now).contains(work.item))
        #expect(state.homeCandidates(for: f.remote.id, now: .now).contains(work.item))
        return work
    }

    @Test func oversizedObservationStopsBeforeDispatchAndSurvivesRestartUntilCapacityChanges() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await AccountFixture(root.appending(path: "host"))
        let store = f.service.store
        let first = try await connectionObservation(f)
        let revision = await store.snapshot().app.revision
        let loads = Mutex<[Int]>([])
        let dispatches = Mutex(0)
        // Count synthetic cold loads at the point where MLX would prepare the
        // template. A 480-token prompt leaves fewer than 48 tokens at 512.
        func run(_ work: HomeObservation) async throws {
            let capacity = try #require(work.model.contextLength)
            try await work.perform(in: store) {
                let windows = HomeInference.observationWindows(requiredEvidence: work.requiredEvidence,
                                                                allowExtendedWindow: false)
                let fit = try await HomeInference.fit(windows: windows, capacity: capacity, validate: {}) { window, dispatch in
                    loads.withLock { $0.append(window) }
                    _ = try MLXRuntime.generationLimit(promptTokens: 480, contextLength: window, requested: 48)
                    try await dispatch()
                    dispatches.withLock { $0 += 1 }
                    return ModelOutput(text: "QUIET", inputTokens: 480, outputTokens: 1)
                }
                return HomeAssessment(reason: .quiet, references: [], inputTokens: 480, outputTokens: 1, window: fit.window)
            }
        }
        try await run(first)
        let restored = try #require(try StateStore<ServerState>.readExisting(directory: f.service.host.directory))
        let entry = try #require(restored.homeAgent?.entries[first.item.version])
        #expect(entry.capacityFailure != nil && entry.assessedBy == nil && !entry.suggested)
        #expect(restored.app.revision == revision)
        for seconds in [0, 60, 900, 1_801, 86_400] {
            let time = Date.now.addingTimeInterval(Double(seconds))
            if let work = HomeObservation.next(in: restored, model: first.model, now: time, excluding: []) {
                try await run(work)
            }
        }
        #expect(loads.withLock { $0 } == [512])
        #expect(dispatches.withLock { $0 } == 0)

        try await store.update { state in
            let index = try #require(state.app.models.firstIndex { $0.id == first.model.id })
            state.app.models[index].contextLength = 1_024
            state.revise()
        }
        let larger = await store.snapshot()
        #expect(!first.valid(in: larger, now: .now))
        let model = try #require(larger.app.models.first { $0.id == first.model.id })
        let retry = try #require(HomeObservation.next(in: larger, model: model, now: .now, excluding: []))
        try await run(retry)
        #expect(loads.withLock { $0 } == [512, 1_024])
        #expect(dispatches.withLock { $0 } == 1)
        let after = await store.snapshot()
        #expect(after.homeAgent?.entries[first.item.version]?.capacityFailure == nil)
        #expect(after.homeAgent?.entries[first.item.version]?.assessedBy == model.id)
        #expect(HomeObservation.next(in: after, model: model, now: .now, excluding: []) == nil)
    }

    @Test func capacityFailureBelongsToOneVersionAndModelAndExcludesTemporaryErrors() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await AccountFixture(root.appending(path: "host"))
        let store = f.service.store
        let work = try await connectionObservation(f)
        await #expect(throws: HomeInferenceError.timeout) {
            try await work.perform(in: store) { throw HomeInferenceError.timeout }
        }
        await #expect(throws: MLXRuntimeError.self) {
            try await work.perform(in: store) { throw MLXRuntimeError.insufficientMemory }
        }
        let deferred = await store.snapshot()
        #expect(work.valid(in: deferred, now: .now))
        try await work.perform(in: store) { throw ModelExecutionError.inputLimit }
        let failed = await store.snapshot()
        #expect(!work.valid(in: failed, now: .now))
        var changed = failed
        let replacement = ModelProfile(id: work.model.id, name: "Replacement", kind: .mlx, endpoint: "",
                                       model: "other", downloadAvailable: true, contextLength: 512)
        let index = try #require(changed.app.models.firstIndex { $0.id == work.model.id })
        changed.app.models[index] = replacement
        #expect(HomeObservation.next(in: changed, model: replacement, now: .now, excluding: []) != nil)
        // A real rule change replaces the evidence version of the same connection.
        try await store.update { state in
            let id = try #require(state.components.rules.keys.first)
            var fields = try #require(state.components.rules[id]?.objectValue)
            fields["name"] = .string("Monthly report")
            state.components.rules[id] = .object(fields)
            state.revise()
        }
        let fresh = await store.snapshot()
        let current = try #require(HomeObservation.next(in: fresh, model: work.model, now: .now, excluding: []))
        #expect(current.item.id == work.item.id && current.item.version != work.item.version)
    }

    @Test func aTruncatedGreedyDecisionNeverReplaysOnTheNextTimer() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await AccountFixture(root.appending(path: "host"))
        let store = f.service.store
        let work = try await connectionObservation(f)
        let revision = await store.snapshot().app.revision
        try await work.perform(in: store) { throw ModelExecutionError.outputLimit }
        let restored = try #require(try StateStore<ServerState>.readExisting(directory: f.service.host.directory))
        let entry = try #require(restored.homeAgent?.entries[work.item.version])
        #expect(!entry.suggested && entry.capacityFailure != nil && entry.assessedBy == nil)
        #expect(restored.app.revision == revision)
        // A truncated local vote cannot suppress a verified cross-Area failure.
        // Both devices keep the source and can ask what needs fixing.
        for device in [f.owner.id, f.remote.id] {
            let snapshot = try restored.homeSnapshot(for: device, now: .now)
            let link = try #require(snapshot.items.first { $0.version == work.item.version })
            #expect(!link.suggested && !link.eligible && link.connectionID == work.item.connectionID)
            #expect(link.count == 2 && link.sourceNames.count == 2)
            var action = HomeAgentAction(workspaceID: snapshot.workspaceID, action: .ask, item: link)
            let id = UUID()
            action.conversationID = id
            action.question = "有哪些跨领域依赖？"
            action.language = "zh"
            let answer = try await f.service.homeAction(action, device: device)
            let turn = try #require(answer.conversations.first { $0.id == id }?.turns.last)
            #expect(turn.itemVersions == [link.version])
            #expect(turn.answer.contains("重新授权") && link.sourceNames.allSatisfy { turn.answer.contains($0) })
        }
        let after = await store.snapshot()
        #expect(after.runs.count == restored.runs.count)
        #expect(HomeObservation.next(in: after, model: work.model, now: .now, excluding: []) == nil)
        #expect(HomeObservation.next(in: restored, model: work.model, now: Date.now.addingTimeInterval(901),
                                     excluding: []) == nil)
    }

    @Test func secondTimeoutStopsTheSameConnectionAcrossRestartsWithoutInvalidatingClients() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await AccountFixture(root.appending(path: "host"))
        let store = f.service.store
        let work = try await connectionObservation(f)
        let start = try await f.service.bootstrap(deviceID: f.remote.id)
        await #expect(throws: HomeInferenceError.timeout) {
            try await work.perform(in: store) { throw HomeInferenceError.timeout }
        }
        let once = try #require(try StateStore<ServerState>.readExisting(directory: f.service.host.directory))
        let version = work.item.version
        #expect(once.homeAgent?.entries[version]?.firstTimeout?.matches(work.model) == true)
        #expect(once.homeAgent?.entries[version]?.capacityFailure == nil)
        let retry = try #require(HomeObservation.next(in: once, model: work.model, now: .now, excluding: []))
        try await retry.perform(in: store) { throw HomeInferenceError.timeout }
        let twice = try #require(try StateStore<ServerState>.readExisting(directory: f.service.host.directory))
        let entry = try #require(twice.homeAgent?.entries[version])
        #expect(entry.firstTimeout == nil && entry.capacityFailure?.matches(work.model) == true)
        #expect(entry.assessedBy == nil && !entry.suggested)
        let later = Date.now.addingTimeInterval(86_400)
        #expect(HomeObservation.next(in: twice, model: work.model, now: later, excluding: []) == nil)
        let page = try await f.service.changes(after: start.cursor, deviceID: f.remote.id, timeout: .zero)
        #expect(!page.reset && page.commits.isEmpty && page.cursor.position == start.cursor.position)
        #expect(twice.app.revision == start.state.revision)

        var changed = twice
        let index = try #require(changed.app.models.firstIndex { $0.id == work.model.id })
        changed.app.models[index].contextLength = 1_024
        let larger = changed.app.models[index]
        #expect(HomeObservation.next(in: changed, model: larger, now: .now, excluding: []) != nil)
        let clear = HomeAgentAction(workspaceID: start.cursor.workspaceID, action: .clear)
        _ = try await f.service.homeAction(clear, device: f.owner.id)
        let cleared = await store.snapshot()
        #expect(HomeObservation.next(in: cleared, model: work.model, now: .now, excluding: []) != nil)
    }

    @Test func transientFailuresNeverSpendTheTimeoutRetryAndSuccessClearsIt() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await AccountFixture(root.appending(path: "host"))
        let store = f.service.store
        let work = try await connectionObservation(f)
        let failures: [any Error] = [HomeInferenceError.unavailable, MLXRuntimeError.modelInUse,
                                     MLXRuntimeError.missingModel, MLXRuntimeError.insufficientMemory, CancellationError()]
        for failure in failures {
            await #expect(throws: (any Error).self) { try await work.perform(in: store) { throw failure } }
        }
        let before = await store.snapshot()
        #expect(before.homeAgent?.entries[work.item.version]?.firstTimeout == nil)
        await #expect(throws: HomeInferenceError.timeout) {
            try await work.perform(in: store) { throw HomeInferenceError.timeout }
        }
        let pending = await store.snapshot()
        let retry = try #require(HomeObservation.next(in: pending, model: work.model, now: .now, excluding: []))
        try await retry.perform(in: store) {
            HomeAssessment(reason: .blocked, references: ["E1", "E2"], inputTokens: 200, outputTokens: 4, window: 512)
        }
        let after = await store.snapshot()
        let entry = try #require(after.homeAgent?.entries[work.item.version])
        #expect(entry.firstTimeout == nil && entry.capacityFailure == nil)
        #expect(entry.suggested && entry.assessedBy == work.model.id)
        #expect(after.app.revision == before.app.revision + 1)
    }

    @Test func lateTimeoutCannotRecordFailureAfterSourceAccessIsRevoked() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await AccountFixture(root.appending(path: "host"))
        let store = f.service.store
        let work = try await connectionObservation(f)
        let connection = try #require(work.item.connectionID)
        await #expect(throws: HomeInferenceError.timeout) {
            try await work.perform(in: store) { throw HomeInferenceError.timeout }
        }
        await #expect(throws: CancellationError.self) {
            try await work.perform(in: store) {
                _ = try await f.manage("disconnect", ["connection": .id(connection)], as: f.remote.id)
                throw HomeInferenceError.timeout
            }
        }
        let revoked = await store.snapshot()
        #expect(!work.valid(in: revoked, now: .now))
        #expect(!revoked.homeCandidates(for: f.owner.id, now: .now).contains(work.item))
        #expect(!revoked.homeCandidates(for: f.remote.id, now: .now).contains(work.item))
        #expect(revoked.homeAgent?.entries[work.item.version]?.capacityFailure == nil)
    }

    #endif

    @Test func changingAnUnusedPartOfTheModelWindowDoesNotReloadIt() {
        var model = ModelProfile(name: "Local", kind: .mlx, endpoint: "", model: "fixture",
                                 downloadAvailable: true, contextLength: 2_048)
        let ordinary = HomeObservation.Capacity(model, comparison: false)
        let comparison = HomeObservation.Capacity(model, comparison: true)
        model.contextLength = 4_096
        #expect(ordinary.matches(model))
        #expect(!comparison.matches(model))
        model.contextLength = 8_192
        let largest = HomeObservation.Capacity(model, comparison: true)
        model.contextLength = nil
        #expect(largest.matches(model))
    }
}
