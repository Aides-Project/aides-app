#if DEBUG
import AidesCore
import Foundation
import Testing
import Vapor
@testable import AidesServer

private struct ResourceFixture {
    let f: OperationFixture
    let registry: ComponentRegistry
    let start: [String:CJ]
    let binding: [String:CJ]

    init(_ f: OperationFixture, directory: Bool = false) async throws {
        self.f = f
        try await f.registerResourceHost()
        let registry = ComponentRegistry(workspace: f.service.host.directory)
        self.registry = registry
        try LocalImport.makeDirectory(registry.data)
        let manifest = #"""
        {"id":"demo","name":"Demo","schemaVersion":1,"minAidesVersion":"0.8.0","version":"1.0.0",
        "connectors":[{"id":"source","name":"Source","entry":"connector/source.json"}]}
        """#
        let execution = directory ?
            #"{"adapter":"host","capability":"command","action":"status","profile":{"id":"git"},"version":1}"# :
            #"{"adapter":"host","capability":"file","action":"list","version":1}"#
        let action = directory ? "status" : "list"
        let resource = directory ? "repository" : "file"
        let connector = #"""
        {"resources":[{"id":"\#(resource)","type":"directory"}],"operations":[
            {"id":"\#(action)","name":"Test","effects":["read"],"availability":["view"],
             "resources":["\#(resource)"],"input":{"type":"object","additionalProperties":true},
             "output":{"type":"object","additionalProperties":true},"execution":\#(execution)}]}
        """#
        let archive = LocalImport(source:"test",files:["component.json":Data(manifest.utf8),
            "connector/source.json":Data(connector.utf8)])
        let area = try #require(f.project.areaID)
        let installation = try await f.service.store.update { state in
            try registry.install(archive, state: &state)
            let key = try #require(state.installed?.keys.first)
            state.components.areaMembers = [area:[key]]
            return key
        }
        var scope: [String:CJ] = ["area": .id(area), "entry": .string("source"), "installation": .string(installation)]
        binding = scope.merging(["kind": .string("connector"), "resources": .array([.string(resource)]),
                                 "operations": .array([.string(action)])]) { _, new in new }
        scope["target"] = .id(f.owner)
        scope["op"] = .string("start")
        scope["purpose"] = .string(directory ? "directory" : "source")
        if !directory {
            scope["folder"] = .bool(false)
            scope["resource"] = .string(resource)
            scope["actions"] = .array([.string("read")])
        }
        start = scope
    }

    func save(_ token: UUID, device: UUID? = nil, override: [String:CJ] = [:]) async throws -> ComponentBinding {
        var raw = binding
        if start["purpose"] == .string("directory") { raw["directoryToken"] = .id(token) }
        else { raw["fileTokens"] = .object(["source": .id(token)]) }
        let args = CJ.object(raw.merging(override) { _, new in new })
        return try await f.service.store.update { state in
            try state.saveBinding(args, registry: registry, device: device ?? f.peer)
            return try #require(state.bindings?.last)
        }
    }
}

struct ComponentResourceChoiceTests {
    @Test(arguments: [true, false])
    func unboundPickerCannotSurviveMigrationOrLeaveAndRejoin(directory: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let fixture = try await ResourceFixture(f, directory:directory)
        let id = try await f.chooseResource(fixture.start).identifier("id")
        let url = directory ? f.folder : f.folder.appending(path:"check.sh")
        _ = try await f.selectResource(id, url)
        var state = await f.service.store.snapshot()
        let choice = try #require(state.context.resourceChoices[id])
        let installation = try #require(fixture.start["installation"]?.uuid)
        let package = try #require(state.installed?[installation.uuidString])
        try choice.check(state)
        #expect(state.bindings?.isEmpty != false)
        state.components.pausedAreas = [choice.area]
        try state.migratePausedComponents(registry:fixture.registry)
        #expect(state.context.resourceChoices[id] == nil)
        #expect(throws:(any Error).self) { try choice.check(state) }
        let next = try ResourceChoice(.object(fixture.start), device:f.peer, state:state)
        try next.check(state)
        for action in ["leave","join"] {
            let request = CJ.object(["action":.string(action), "workspaceID":.id(choice.workspace),
                "area":.id(choice.area), "installation":.id(installation),
                "generation":.id(try #require(package.generation))])
            try state.editAreaComponents(request, registry:fixture.registry)
            #expect(throws:(any Error).self) { try next.check(state) }
            #expect(throws:(any Error).self) { try choice.check(state) }
        }
        let fresh = try ResourceChoice(.object(fixture.start), device:f.peer, state:state)
        #expect(fresh.stamp != next.stamp && fresh.stamp != choice.stamp)
        try fresh.check(state)
    }

    @Test func connectionPauseStopsNewAndPendingChoicesAcrossResume() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let fixture = try await ResourceFixture(f, directory: true)
        var state = await f.service.store.snapshot()
        let id = UUID()
        state.components.connections[id] = .object(["id":.id(id), "installation":try #require(fixture.binding["installation"]),
                                                   "entry":.string("source"), "name":.string("Test")])
        state.reconcileAccounts()
        let payload = CJ.object(fixture.start.merging(["connection":.id(id)]) { _,new in new })
        let choice = try ResourceChoice(payload, device:f.peer, state:state)
        try choice.check(state)
        state.context.resourceChoices[choice.id] = choice
        let account = try #require(state.accounts.links[id]?.account)
        _ = try state.setAccountPaused(true,account:account,connection:nil,host:f.service.host,providers:[:])
        #expect(state.context.resourceChoices[choice.id] == nil)
        #expect(throws: (any Error).self) { try choice.check(state) }
        #expect(throws: (any Error).self) { try ResourceChoice(payload,device:f.peer,state:state) }
        // Simulate a successful revalidation of this synthetic connection.
        state.accounts.identities[account]?.paused = false
        let fresh = try ResourceChoice(payload,device:f.peer,state:state)
        try fresh.check(state)
        #expect(throws: (any Error).self) { try choice.check(state) }
    }

    @Test(arguments: [true, false])
    func legacyHandoffRequiresCurrentProvedHost(directory: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let fixture = try await ResourceFixture(f, directory: directory)
        let suffix = directory ? ".directory" : ".file-grant"
        let gateway = OperationGateway(registry: fixture.registry)
        let pickerData: Data
        if directory {
            pickerData = try JSONEncoder().encode(["path": f.folder.resolvingSymlinksInPath().path])
        } else {
            let grant = ComponentFileGrant(pin: try .choose(f.folder.appending(path: "check.sh"), directory: false),
                actions: ["read"], resource: "file", installation: try #require(fixture.binding["installation"]?.text),
                area: try #require(f.project.areaID), entry: "source", binding: nil)
            pickerData = try JSONEncoder().encode(grant)
        }
        func stage(_ key: UUID) throws -> URL {
            let file = fixture.registry.data.appending(path: key.uuidString + suffix)
            try pickerData.write(to: file, options: .withoutOverwriting)
            return file
        }
        func submit(_ ticket: UUID, as actor: UUID) async throws {
            let revision = try #require(await f.service.store.snapshot().contextRevision)
            var raw = fixture.binding
            if directory { raw["directoryToken"] = .id(ticket) }
            else { raw["fileTokens"] = .object(["source": .id(ticket)]) }
            _ = try await gateway.manage(.object(["action": .string("bind"), "revision": .int(revision),
                "hostCapabilities": HostCapability.advertisement, "binding": .object(raw)]), device: actor, service: f.service)
        }
        func denied(_ key: UUID, device: UUID) async throws {
            do {
                try await submit(key, as: device)
                Issue.record("Unproved actor redeemed a legacy picker handoff")
            } catch let error as Abort { #expect(error.status == .forbidden) }
        }

        try await f.service.store.update { state in
            state.contextRevision = state.contextRevision ?? 0
            state.devices = nil
        }
        let ticket = UUID()
        let file = try stage(ticket)
        try await denied(ticket, device: f.peer)
        try await denied(ticket, device: f.owner)
        try await f.service.store.update { state in
            var board = DeviceBoard()
            board.host = f.owner
            board.profiles = [DeviceProfile(f.owner, alias: "Fixture", enabled: false)]
            state.devices = board
        }
        try await denied(ticket, device: f.owner)
        try await f.registerResourceHost()
        try await denied(ticket, device: f.peer)
        #expect(FileManager.default.fileExists(atPath: file.path))
        try await submit(ticket, as: f.owner)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        try await denied(ticket, device: f.owner)

        // Both identities can prove access to this Mac. A host switch must
        // invalidate the outgoing identity's handoff, even on switching back.
        let workspace = try #require(await f.service.store.snapshot().workspaceID)
        func prove(_ actor: UUID) async throws {
            var registration = DeviceCall(.register, workspace: workspace)
            registration.profile = DeviceProfile(actor, alias: "Fixture", enabled: false)
            registration.localProof = try f.service.host.createDesktopProof(workspace: workspace, device: actor)
            _ = try await f.service.deviceCall(registration, device: actor)
        }
        let previous = UUID()
        _ = try stage(previous)
        let request = try await f.chooseResource(fixture.start).identifier("id")
        try await prove(f.peer)
        try await denied(previous, device: f.peer)
        try await prove(f.owner)
        try await denied(previous, device: f.owner)
        #expect(await f.service.store.snapshot().context.resourceChoices[request] == nil)

        let stale = UUID()
        let pending = try stage(stale)
        _ = try await f.service.revoke(f.owner, deviceID: f.peer)
        #expect(await f.service.store.snapshot().devices?.host == f.peer)
        try await denied(stale, device: f.peer)
        let newcomer = try await f.service.pair(code: f.service.host.createInvite(), name: "Other").deviceID
        let beforeRemoval = UUID()
        _ = try stage(beforeRemoval)
        _ = try await f.service.revoke(f.peer, deviceID: newcomer)
        #expect(await f.service.store.snapshot().devices?.host == nil)
        try await denied(beforeRemoval, device: newcomer)
        let newHost = try await f.service.pair(code: f.service.host.createInvite(), name: "Replacement").deviceID
        try await prove(newHost)
        try await denied(stale, device: newHost)
        #expect(FileManager.default.fileExists(atPath: pending.path))
        let fresh = UUID()
        _ = try stage(fresh)
        try await submit(fresh, as: newHost)
    }

    @Test(arguments: [true, false])
    func peerBindsHostResourceOnceAndCanReuseSameScope(directory: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let fixture = try await ResourceFixture(f, directory: directory)
        let id = try await f.chooseResource(fixture.start).identifier("id")
        let url = directory ? f.folder : f.folder.appending(path: "check.sh")
        let ready = try await f.selectResource(id, url)
        #expect(ready["name"] == .string(url.lastPathComponent))
        await #expect(throws: (any Error).self) { try await fixture.save(id, device: f.owner) }
        await #expect(throws: (any Error).self) { try await fixture.save(id, override: ["projects": .array([.id(f.project.id)])]) }
        let binding = try await fixture.save(id)
        await #expect(throws: (any Error).self) { try await fixture.save(id) }
        let snapshot = await f.service.store.snapshot()
        let settings = try #require(snapshot.components.settings[binding.id])
        if directory {
            #expect(settings["directoryTarget"] == .id(f.owner))
            let expected = try ComponentAdapterHost.directoryID(url)
            #expect(settings["directoryID"] == .string(expected))
        } else {
            let grant = try #require(try HostFileSelection.grants(settings)["source"])
            #expect(grant.target == f.owner && grant.binding == binding.id && grant.actions == ["read"])
            #expect(grant.pin.name == url.lastPathComponent)
        }
        let catalog = try snapshot.componentCatalog(.object(["area": .id(binding.area)]), device: f.peer)
        #expect(!String(decoding: try JSONEncoder().encode(catalog), as: UTF8.self).contains(f.root.path))
        if !directory {
            let query = CJ.object(["area": .id(binding.area)])
            let expected = CJ.object([binding.id.uuidString: .object(["source": .id(f.owner)])])
            #expect(catalog["fileTargets"] == expected)
            #expect(try snapshot.componentCatalog(.object([:]), device: f.peer)["fileTargets"] == nil)
            #expect(try snapshot.componentCatalog(query, device: UUID())["fileTargets"] == nil)
            var other = snapshot
            let area = Area(name: "Other", icon: .book, sortOrder: 1)
            other.app.areas.append(area)
            #expect(try other.componentCatalog(.object(["area": .id(area.id)]), device: f.peer)["fileTargets"] == .object([:]))
            other.components.pausedAreas = [binding.area]
            #expect(try other.componentCatalog(query, device: f.peer)["fileTargets"] == .object([:]))
            other.components.pausedAreas = []
            other.app.devices.removeAll { $0.id == f.owner }
            #expect(try other.componentCatalog(query, device: f.peer)["fileTargets"] == .object([:]))
        }
        var fields = fixture.start
        fields["op"] = .string("available")
        let available = try await f.chooseResource(fields)
        #expect(available["items"]?.list.first?["reuse"] == .id(binding.id))
        fields["op"] = .string("start")
        fields["reuse"] = .id(binding.id)
        if !directory {
            let expanded = fields.merging(["actions": CJ.array([.string("read"), .string("transfer")])]) { _, new in new }
            await #expect(throws: (any Error).self) { try await f.chooseResource(expanded) }
        }
        let reuse = try await f.chooseResource(fields)
        #expect(reuse["status"] == .string("ready"))
        _ = try await fixture.save(reuse.identifier("id"))
        let stale = try await f.chooseResource(fields).identifier("id")
        try await f.service.store.update { state in
            state.bindings?[0].generation = UUID()
            state.bindings?[0].version += 1
        }
        await #expect(throws: (any Error).self) { try await fixture.save(stale) }
        try await f.service.store.update { state in state.devices?.host = f.peer }
        let changed = await f.service.store.snapshot()
        #expect(throws: (any Error).self) { try changed.activeBinding(binding.id) }
        #expect(try changed.componentCatalog(.object(["area": .id(binding.area)]), device: f.peer)["fileTargets"] == .object([:]))
    }

    @Test func existingFileAndInstallationAreRecheckedBeforeSaving() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let fixture = try await ResourceFixture(f)
        let url = f.folder.appending(path: "sample.txt")
        try Data("one".utf8).write(to: url)
        let id = try await f.chooseResource(fixture.start).identifier("id")
        await #expect(throws: (any Error).self) { try await f.selectResource(id, f.service.host.directory) }
        _ = try await f.selectResource(id, url)
        try Data("two".utf8).write(to: url, options: .atomic)
        await #expect(throws: (any Error).self) { try await fixture.save(id) }
        let next = try await f.chooseResource(fixture.start).identifier("id")
        _ = try await f.selectResource(next, url)
        let key = try #require(fixture.start["installation"]?.text)
        try await f.service.store.update { state in state.installed?[key]?.generation = UUID() }
        await #expect(throws: (any Error).self) { try await fixture.save(next) }
    }
}
#endif
