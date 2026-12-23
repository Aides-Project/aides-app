#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct AccountPauseTests {
    private static func change(_ fixture: AccountFixture, id: UUID, connection: UUID? = nil,
                               paused: Bool, device: UUID? = nil, server: AidesService? = nil) async throws {
        let service = server ?? fixture.service
        let state = await service.store.snapshot()
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: service.host.directory))
        var body: [String:CJ] = ["action":.string("pauseAccount"),"account":.id(id), "paused":.bool(paused),
                                 "workspaceID":.id(try #require(state.workspaceID)), "revision":.int(state.contextRevision ?? 0)]
        body["connection"] = connection.map(CJ.id)
        let reply = try await gateway.manage(.object(body), device: device ?? fixture.owner.id, service: service)
        #expect(reply["revision"] == .int((state.contextRevision ?? 0) + 1))
    }

    @Test func independentIntentTwoAreasAndReopen() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await AccountFixture(root)
        let school = try await f.connect(), drive = try await f.connect()
        let personal = try await f.connect(["subject":.string("tenant-two")])
        let (grant, page) = try await f.bind(school, in: f.area)
        let (_, otherArea) = try await f.bind(school, in: f.second)
        let (_, otherService) = try await f.bind(drive, in: f.area)
        let (_, untouched) = try await f.bind(personal, in: f.area)
        let start = await f.service.store.snapshot()
        let account = try #require(start.accounts.links[school.id]?.account)
        // Synthetic grouping, independent of the identity proof test suite.
        try await f.service.store.update { $0.accounts.links[drive.id]?.account = account }
        let stamp = try start.agentGrant(grant, #require(start.components.settings[grant.id]))
        try await Self.change(f, id: account, connection: drive.id, paused: true, device: f.remote.id)
        #expect(try await f.call(page)["status"] == .string("ok"))
        try await Self.change(f, id: account, paused: true)
        let reopened = try await AidesService(host: f.service.host)
        let paused = await reopened.store.snapshot()
        #expect(paused.accountState(school.id) == .paused && paused.accountState(drive.id) == .paused)
        #expect(paused.accounts.links[school.id]?.paused == false && paused.accounts.links[drive.id]?.paused == true)
        #expect(paused.components.settings[grant.id] == start.components.settings[grant.id])
        var mixed = paused
        var mixedGrant = try #require(mixed.components.settings[grant.id]?.objectValue)
        mixedGrant["connector"] = .id(untouched.id)
        mixed.components.settings[grant.id] = .object(mixedGrant)
        #expect(!mixed.connectionEnabled(for: grant.id))
        #expect(!mixed.connectionEnabled(for: page.id))
        #expect(try f.vault.read(school).access == "synthetic-access")
        for old in [page, otherArea, otherService] {
            await #expect(throws: (any Error).self) { try await f.call(old, on: reopened) }
        }
        #expect(try await f.call(untouched, on: reopened)["status"] == .string("ok"))
        try await Self.change(f, id: account, paused: false, device: f.remote.id, server: reopened)
        let active = await reopened.store.snapshot()
        #expect(active.accountState(school.id) == .active && active.accountState(drive.id) == .paused)
        #expect(try active.activeBinding(grant.id).generation == grant.generation)
        #expect(try active.activeBinding(grant.id).version == grant.version)
        #expect(try active.agentGrant(grant, #require(active.components.settings[grant.id])) != stamp)
        #expect(try active.connectionLease(personal.id) == start.connectionLease(personal.id))
        await #expect(throws: (any Error).self) { try await f.call(page, on: reopened) }
        for old in [page, otherArea] {
            let fresh = try active.activeBinding(old.id)
            #expect(try await f.call(fresh, on: reopened)["status"] == .string("ok"))
        }
        #expect(throws: (any Error).self) { try active.activeBinding(otherService.id) }
    }

    @Test func concurrentPauseRequiresExactWorkspaceDeviceAndRevision() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await AccountFixture(root)
        let a = try await f.connect(), b = try await f.connect()
        let start = await f.service.store.snapshot()
        let id = try #require(start.accounts.links[a.id]?.account)
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: f.service.host.directory))
        let fields: [String:CJ] = ["workspaceID":.id(a.workspace),"account":.id(id),"paused":.bool(true)]
        for invalid: [String:CJ] in [["connection":.id(b.id)], ["connection":.null], ["workspaceID":.id(UUID())],
                                    ["account":.id(UUID())], ["paused":.string("true")], ["device":.id(f.owner.id)]] {
            await #expect(throws: (any Error).self) {
                try await f.manage("pauseAccount", fields.merging(invalid) { _, new in new })
            }
        }
        await #expect(throws: (any Error).self) { try await f.manage("pauseAccount", fields, as: UUID()) }
        let intent = CJ.object(fields.merging(["action":.string("pauseAccount"), "revision":.int(start.contextRevision ?? 0)]) { _, new in new })
        async let one = try? gateway.manage(intent, device: f.owner.id, service: f.service)
        async let two = try? gateway.manage(intent, device: f.remote.id, service: f.service)
        let answers = await [one,two]
        #expect(answers.compactMap { $0 }.count == 1)
        #expect(await f.service.store.snapshot().accountState(a.id) == .paused)
        let legacy: [String:CJ] = ["connection":.id(a.id),"secret":.string("replacement"),"scopes":.array([.string("list")])]
        await #expect(throws: (any Error).self) { try await f.manage("rotateAccount", legacy, as: f.remote.id) }
        await #expect(throws: (any Error).self) { try await f.bind(a, in: f.area) }
        #expect(try f.vault.read(a).access == "synthetic-access")
        let status = try await f.manage("accountStatus", ["connection":.id(a.id), "workspaceID":.id(a.workspace)])
        #expect(status["status"] == .string("paused") && status["canRotate"] == .bool(false))
        try f.vault.remove(a.generation)
        try await Self.change(f, id: id, paused: false)
        let current = await f.service.store.snapshot()
        #expect(current.accountState(a.id) == .reauthorizationRequired)
        #expect(current.accountState(b.id) == .active)
    }
}
#endif
