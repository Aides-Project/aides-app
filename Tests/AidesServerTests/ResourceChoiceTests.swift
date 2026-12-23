import AidesCore
import Foundation
import Testing
@testable import AidesServer

extension OperationFixture {
    func registerResourceHost() async throws {
        try await service.store.update { state in
            var board = DeviceBoard()
            board.host = owner
            var host = DeviceProfile(owner, alias: "Fixture", enabled: false)
            host.verifiedHost = true
            board.profiles = [host, DeviceProfile(peer, alias: "Paired", enabled: false)]
            state.devices = board
        }
    }

    func chooseResource(_ fields: [String:CJ], device: UUID? = nil) async throws -> CJ {
        try await service.resourceChoice(.object(fields), device: device ?? peer)
    }

    func selectResource(_ id: UUID, _ url: URL, device: UUID? = nil, request: UUID? = nil) async throws -> CJ {
        let registry = ComponentRegistry(workspace: service.host.directory)
        try LocalImport.makeDirectory(registry.data)
        let token = UUID()
        let file = registry.data.appending(path: token.uuidString + ".directory")
        try JSONEncoder().encode(["path": url.path, "request": (request ?? id).uuidString]).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        return try await chooseResource(["op": .string("select"), "ticket": .id(token), "id": .id(id)], device: device ?? owner)
    }

    func projectChoice() async throws -> [String:CJ] {
        let state = await service.store.snapshot()
        let existing = try #require(state.checkFolders?[project.id])
        return ["op": .string("start"), "purpose": .string("project"), "project": .id(project.id),
                "area": .id(existing.area), "target": .id(owner), "previous": .id(existing.binding.id),
                "platform": .string("linux"), "canReport": .bool(false)]
    }
}

struct ResourceChoiceTests {
    @Test func existingProjectCanBeSelectedByPeerAndRemovedByAnotherDevice() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await f.registerResourceHost()
        var input = try await f.projectChoice()
        input["op"] = .string("available")
        let choices = try await f.chooseResource(input)
        let item = try #require(choices["items"]?.list.first)
        #expect(item["name"] == .string(f.folder.lastPathComponent))
        #expect(item["reuse"] == input["previous"])
        input["op"] = .string("start")
        input["reuse"] = item["reuse"]
        let ready = try await f.chooseResource(input)
        let ticket = try ready.identifier("id")
        #expect(ready["status"] == .string("ready"))
        #expect(!String(decoding: try JSONEncoder().encode(ready), as: UTF8.self).contains(f.root.path))
        await #expect(throws: (any Error).self) {
            try await f.service.setFolder(f.project.id, change: .init(ticket: ticket), device: f.owner)
        }
        let result = try await f.service.setFolder(f.project.id, change: .init(ticket: ticket), device: f.peer)
        let binding = try #require(result.projects.first?.checkBinding)
        #expect(binding.platform == .linux && !binding.canReport)
        let state = await f.service.store.snapshot()
        let grant = try #require(state.checkFolders?[f.project.id])
        #expect(grant.grantor == f.owner && grant.requester == f.peer)
        _ = try Policy().freeze(.init(binding: binding.id, policy: nil, runCheck: true),
                                chat: f.chat, model: f.model, in: state, reviewer: nil)
        await #expect(throws: (any Error).self) {
            try await f.service.setFolder(f.project.id, change: .init(ticket: ticket), device: f.peer)
        }
        let removed = try await f.service.setFolder(f.project.id, change: .init(remove: binding.id), device: f.owner)
        #expect(removed.projects.first?.checkBinding == nil)
    }

    @Test(arguments: ["ok","script","target","unpaired","cancel","restart"])
    func hostPickerOnlyCompletesOriginalLiveProjectRequest(_ scenario: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await f.registerResourceHost()
        let input = try await f.projectChoice()
        let pending = try await f.chooseResource(input)
        let id = try pending.identifier("id")
        let list = try await f.chooseResource(["op": .string("list")], device: f.owner)
        #expect(list["items"]?.list == [pending])
        await #expect(throws: (any Error).self) { try await f.chooseResource(["op": .string("list")]) }
        await #expect(throws: (any Error).self) { try await f.selectResource(id, f.folder, device: f.peer) }
        await #expect(throws: (any Error).self) { try await f.selectResource(id, f.folder, request: UUID()) }
        let ready = try await f.selectResource(id, f.folder)
        #expect(ready["status"] == .string("ready"))
        let response = try await f.chooseResource(["op": .string("status"), "id": .id(id)])
        #expect(response == ready)
        await #expect(throws: (any Error).self) { try await f.selectResource(id, f.folder) }
        switch scenario {
        case "ok":
            _ = try await f.service.setFolder(f.project.id, change: .init(ticket: id), device: f.peer)
            return
        case "script": try Data("false".utf8).write(to: f.folder.appending(path: "check.sh"), options: .atomic)
        case "target": try await f.service.store.update { state in state.devices?.host = f.peer }
        case "unpaired": try await f.service.store.update { state in state.app.devices.removeAll { $0.id == f.peer } }
        case "cancel": _ = try await f.chooseResource(["op": .string("cancel"), "id": .id(id)])
        default:
            let restarted = try await AidesService(host: f.service.host)
            #expect(await restarted.store.snapshot().context.resourceChoices.isEmpty)
            return
        }
        await #expect(throws: (any Error).self) {
            try await f.service.setFolder(f.project.id, change: .init(ticket: id), device: f.peer)
        }
    }

    @Test func denyUntrustedTargetAndRawPaths() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let input = try await f.projectChoice()
        await #expect(throws: (any Error).self) { try await f.chooseResource(input) }
        try await f.registerResourceHost()
        let invalid: [[String:CJ]] = [["path": .string(f.folder.path)], ["target": .id(f.peer)], ["area": .id(UUID())],
                                     ["requester": .id(f.owner)], ["previous": .id(UUID())], ["project": .id(UUID())]]
        for extra in invalid {
            let edited = input.merging(extra) { _, new in new }
            await #expect(throws: (any Error).self) { try await f.chooseResource(edited) }
        }
        let id = try await f.chooseResource(input).identifier("id")
        let rejected = try await f.chooseResource(["op": .string("reject"), "id": .id(id)], device: f.owner)
        #expect(rejected["status"] == .string("rejected"))
        await #expect(throws: (any Error).self) { try await f.selectResource(id, f.folder) }
    }
}
