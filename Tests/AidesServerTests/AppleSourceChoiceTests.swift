import AidesCore
import Foundation
import Testing
import Vapor
@testable import AidesServer

struct AppleSourceFixture {
    let f: OperationFixture
    let registry: ComponentRegistry
    let area: UUID
    let instance = UUID()
    let installedGeneration = UUID()

    init(_ f: OperationFixture) async throws {
        self.f = f
        registry = ComponentRegistry(workspace: f.service.host.directory)
        let area = try #require(f.project.areaID)
        self.area = area
        let manifest = try JSONDecoder().decode(ComponentManifest.self, from: Data(#"""
        {"id":"synthetic","name":"Demo","schemaVersion":1,"minAidesVersion":"0.8.1","version":"1.0.0",
         "connectors":[{"id":"source","name":"Source","entry":"connector/source.json"}]}
        """#.utf8))
        let connector = try JSONDecoder().decode(CJ.self, from: Data(#"""
        {"resources":[{"id":"apple","type":"resource"}],"operations":[
            {"id":"list","name":"List","effects":["read"],"availability":["view","agent"],
             "resources":["apple"],"input":{"type":"object","additionalProperties":false},
             "output":{"type":"object","additionalProperties":true},"execution":{
             "adapter":"host","capability":"apple","action":"read","profile":{"id":"apple.calendar"},"version":1}}]}
        """#.utf8))
        let instance = self.instance, generation = installedGeneration
        try await f.service.store.update { state in
            state.installed = [instance.uuidString: InstalledComponent(manifest: manifest, source: "test", hashes: [:],
                generation: generation, installation: instance, github: ComponentOrigin(repository: "fixture",
                    ownerID: OfficialCatalog.ownerID, repositoryID: 7, version: "1.0.0", digest: "test"),
                digest: "test", definitions: ["connector/source.json": connector])]
            state.components.areaMembers = [area:[instance.uuidString]]
            state.contextRevision = 0
        }
    }

    var scope: [String:CJ] {
        ["kind": .string("connector"), "entry": .string("source"), "installation": .id(instance),
         "area": .id(area), "operations": .array([.string("list")]), "projects": .array([.id(f.project.id)]),
         "eligible": .bool(true), "appleCloud": .bool(false), "enabled": .bool(true)]
    }

    func request(_ binding: [String:CJ], state: ServerState) -> CJ {
        .object(["action": .string("appleSelect"), "workspaceID": state.workspaceID.map(CJ.id) ?? .null,
                 "revision": .int(state.contextRevision ?? -1), "target": .id(f.owner),
                 "generation": .id(installedGeneration), "hostCapabilities": HostCapability.advertisement,
                 "scope": .object(binding)])
    }

    func choose(_ binding: [String:CJ], state: inout ServerState) throws -> AppleSourceChoice {
        var choice = try AppleSourceChoice(request(binding, state: state), from: f.peer, in: state, registry: registry)
        choice.finish(.init(value: .object(["label": .string("Demo"), "resourceID": .string("opaque-fixture")])))
        state.context.appleChoices[choice.invocation.id] = choice
        return choice
    }

    func save(_ binding: [String:CJ], ticket: UUID? = nil, from actor: UUID? = nil,
              in state: inout ServerState) throws -> ComponentBinding {
        // Same transaction order as components/manage. A failed edit never commits.
        var copy = state
        try copy.editContext(copy.contextRevision ?? -1, device: actor ?? f.peer)
        var raw = binding
        raw["appleTicket"] = ticket.map(CJ.id)
        try copy.saveBinding(.object(raw), registry: registry, device: actor ?? f.peer)
        state = copy
        return try #require(copy.bindings?.last)
    }
}

struct AppleSourceChoiceTests {
    @Test func newAndReplacementBindTheFutureIdentityAndRedactPrivateSelectors() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let fixture = try await AppleSourceFixture(f)
        var state = await f.service.store.snapshot()
        var raw = fixture.scope
        let first = try fixture.choose(raw, state: &state)
        let call = first.invocation
        #expect(call.authorization && !call.mutation && call.resource.isEmpty)
        #expect(call.profile == "apple.calendar" && call.operation == "selectSource")
        #expect(call.target == f.owner && call.origin == f.peer)
        #expect(first.response["resourceID"] == nil)
        let binding = try fixture.save(raw, ticket: call.id, in: &state)
        #expect(binding.id == call.binding && binding.generation == call.generation)
        #expect(binding.projects == [f.project.id] && binding.eligible)
        let settings = try #require(state.components.settings[binding.id])
        #expect(settings["resources"] == .array([.string("apple")]))
        #expect(settings["apple"]?["cloud"] == .bool(false))
        #expect(settings["apple"]?["revision"]?.intValue == binding.version)
        let operation = try #require(state.installed?[binding.component]?.definition(binding)?["operations"]?.list.first)
        let active = try AppleHost.selection(operation, caller: "view", binding: binding, settings: settings, state: state)
        #expect(active.resource == "opaque-fixture" && active.device == f.owner)
        #expect(throws: (any Error).self) {
            try AppleHost.selection(operation, caller: "agent", binding: binding, settings: settings, state: state, cloud: true)
        }
        let catalog = try state.componentCatalog(.object(["area": .id(fixture.area)]))
        let visible = try #require(catalog["bindings"]?.list.first?["apple"])
        #expect(visible["resource"] == nil && visible["grant"] == nil)
        #expect(visible["label"] == .string("Demo") && visible["device"] == .id(f.owner))
        #expect(throws: (any Error).self) { try fixture.save(raw, ticket: call.id, in: &state) }
        raw["id"] = .id(binding.id)
        raw["version"] = .int(binding.version)
        #expect(throws: (any Error).self) { try fixture.save(raw, in: &state) }
        raw["appleCloud"] = .bool(true)
        let next = try fixture.choose(raw, state: &state)
        let updated = try fixture.save(raw, ticket: next.invocation.id, in: &state)
        #expect(updated.id == binding.id && updated.generation == next.invocation.generation)
        #expect(updated.generation != binding.generation)
        let source = state.components.settings[updated.id]?["apple"]
        #expect(source?["grant"] != settings["apple"]?["grant"])
        #expect(source?["cloud"] == .bool(true) && source?["revision"]?.intValue == 2)
        state.app.devices.removeAll { $0.id == f.owner }
        #expect(throws: (any Error).self) { try state.activeBinding(updated.id) }
        raw["version"] = .int(updated.version)
        raw["operations"] = .array([])
        raw["resources"] = .array([.string("apple")])
        _ = try fixture.save(raw, in: &state)
        #expect(state.components.settings[updated.id]?["apple"] == nil)
        #expect(state.components.settings[updated.id]?["resources"] == .array([]))
    }

    @Test func selectionRejectsChangedScopeStaleStateAndForgedSources() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let fixture = try await AppleSourceFixture(f)
        var state = await f.service.store.snapshot()
        let raw = fixture.scope
        let choice = try fixture.choose(raw, state: &state)
        let ticket = choice.invocation.id
        for (key, value) in ["area": CJ.id(UUID()), "installation": .id(UUID()), "appleCloud": .bool(true),
                             "operations": .array([]), "projects": .array([]), "apple": .object([:]),
                             "expires": .int(2_000_000_000), "eligible": .bool(false)] {
            var modified = raw
            modified[key] = value
            #expect(throws: (any Error).self) { try fixture.save(modified, ticket: ticket, in: &state) }
        }
        #expect(throws: (any Error).self) { try fixture.save(raw, ticket: ticket, from: f.owner, in: &state) }
        #expect(throws: (any Error).self) { try fixture.save(raw, ticket: UUID(), in: &state) }
        var other = state
        other.components.areaEpochs = [fixture.area: UUID()]
        #expect(throws: (any Error).self) { try choice.check(other) }
        other = state
        other.installed?[fixture.instance.uuidString]?.generation = UUID()
        #expect(throws: (any Error).self) { try fixture.save(raw, ticket: ticket, in: &other) }
        other = state
        other.revokeResourceChoices(for: f.owner)
        #expect(other.context.appleChoices.isEmpty)
        other = state
        other.workspaceID = UUID()
        #expect(throws: (any Error).self) { try choice.check(other) }
        state.components.pausedAreas = [fixture.area]
        #expect(throws: (any Error).self) { try fixture.save(raw, ticket: ticket, in: &state) }
    }

    @Test func migrationInvalidatesPreBindingChoiceEvenWithUnchangedRevision() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let fixture = try await AppleSourceFixture(f)
        var state = await f.service.store.snapshot()
        let choice = try fixture.choose(fixture.scope, state: &state)
        let ticket = choice.invocation.id
        try choice.check(state)
        #expect(state.bindings?.isEmpty != false)
        let revision = state.contextRevision
        state.components.memberPauses = [fixture.area:[
            fixture.instance.uuidString:.init(paused:true,epoch:UUID())]]
        try state.migratePausedComponents(registry:fixture.registry)
        #expect(state.contextRevision == revision)
        #expect(state.context.appleChoices[ticket] == nil)
        #expect(throws:(any Error).self) { try choice.check(state) }
        // Reinserting an old transient record does not grant its selected source.
        state.context.appleChoices[ticket] = choice
        #expect(throws:(any Error).self) { try fixture.save(fixture.scope, ticket:ticket, in:&state) }
        let fresh = try fixture.choose(fixture.scope, state:&state)
        #expect(fresh.areaEpoch != choice.areaEpoch)
        let source = try fixture.save(fixture.scope, ticket:fresh.invocation.id, in:&state)
        #expect(source.id == fresh.invocation.binding)
    }

    @Test func malformedOrOverbroadTargetRepliesCannotBecomeGrants() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let fixture = try await AppleSourceFixture(f)
        let state = await f.service.store.snapshot()
        for value in [CJ.object(["resourceID": .string("/outside"), "label": .string("Sample")]),
                      .object(["resourceID": .string("id"), "label": .string("  ")]),
                      .object(["resourceID": .string("id"), "label": .string("Sample"), "path": .string("extra")])] {
            var choice = try AppleSourceChoice(fixture.request(fixture.scope, state: state), from: f.peer,
                                               in: state, registry: fixture.registry)
            choice.finish(.init(value: value))
            #expect(choice.result?.failure == .invalid)
            #expect(choice.response["label"] == nil)
        }
    }
}
