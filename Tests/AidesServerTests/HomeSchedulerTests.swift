import AidesCore
import Foundation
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

    #if DEBUG
    @Test func oldClassifierMetadataIsInertAcrossSchedulerStartupAndReopen() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await AccountFixture(root.appending(path: "host"))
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
            state.homeAgent?.settings.suggestions = true
            state.homeAgent?.settings.modelID = model.id
            state.revise()
        }
        // Both devices see the same source before either opens Home.
        let state = await store.snapshot()
        let item = try #require(state.homeCandidates(for: f.owner.id, now: .now).first { $0.kind == .connection })
        #expect(item.connectionID == connection.id && item.count == 2)
        #expect(state.homeCandidates(for: f.remote.id, now: .now).contains(item))
        let legacy = HomeAgentLedger.Entry.LegacyCapacity(profile: model.id, variant: model.model,
                                                         revision: nil, comparison: false, tokens: 512)
        try await store.update { snapshot in
            snapshot.homeAgent?.entries[item.version]?.firstTimeout = legacy
            snapshot.revise()
        }
        let before = await store.snapshot()
        let old = try #require(before.homeAgent?.entries[item.version])
        #expect(old.firstTimeout == legacy && !old.suggested && old.assessedBy == nil)
        let service = f.service
        let observer = Task { await service.homeCoordinator.start(service) }
        defer { observer.cancel() }
        try await Task.sleep(for: .milliseconds(650))
        observer.cancel()
        await observer.value
        let reopened = try #require(try StateStore<ServerState>.readExisting(directory: service.host.directory))
        #expect(reopened.homeAgent?.settings.suggestions == true)
        #expect(reopened.homeAgent?.entries[item.version] == old)
        #expect(reopened.app.revision == before.app.revision)
        #expect(reopened.context.calls.isEmpty)
        #expect(reopened.homeCandidates(for: f.owner.id, now: .now).contains(item))
        _ = try await f.manage("disconnect", ["connection": .id(connection.id)], as: f.remote.id)
        let revoked = await store.snapshot()
        #expect(!revoked.homeCandidates(for: f.owner.id, now: .now).contains(item))
        #expect(!revoked.homeCandidates(for: f.remote.id, now: .now).contains(item))
    }
    #endif
}
