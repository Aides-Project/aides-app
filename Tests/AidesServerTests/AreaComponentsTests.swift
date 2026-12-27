import AidesCore
import Foundation
import Testing
import Vapor
@testable import AidesServer

struct AreaComponentsTests {
    @Test func legacyIconRequiresVerifiedManifestAndExplicitManagementView() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = ComponentRegistry(workspace: root)
        let bytes = Data(#"{"schemaVersion":1,"id":"sample","name":"Sample","version":"1.0.0","icon":"calendar"}"#.utf8)
        let current = try JSONDecoder().decode(ComponentManifest.self, from: bytes)
        #expect(current.icon == "calendar")
        let old = try JSONDecoder().decode(ComponentManifest.self, from:
            Data(#"{"schemaVersion":1,"id":"sample","name":"Sample","version":"1.0.0"}"#.utf8))
        let package = InstalledComponent(manifest: old, source: "local",
            hashes: ["component.json":LocalImport.digest(bytes)], installation: UUID(), definitions: [:])
        let folder = registry.root.appending(path: package.directoryName)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "component.json")
        try bytes.write(to: file)
        var state = ServerState()
        state.installed = [package.storageKey:package]
        func icon(_ source: ComponentRegistry?) throws -> String? {
            let catalog = try state.componentCatalog(.object([:]), iconRegistry: source)
            return catalog["installations"]?.list.first?["manifest"]?["icon"]?.stringValue
        }
        #expect(try icon(nil) == nil)
        #expect(try icon(registry) == "calendar")
        #expect(state.installed?[package.storageKey]?.manifest.icon == nil)
        try (bytes + Data([32])).write(to: file)
        #expect(try icon(registry) == nil)
    }

    @Test func migratingBindingsDoesNotInferMembershipFromDataOwnership() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var f = try LookupFixture(root)
        let area = try #require(f.pin.scope.areaID)
        let b = Area(name: "Data only", icon: .book, sortOrder: 1)
        f.state.app.areas.append(b)
        let package = try #require(f.state.installed?.values.first)
        let dataset = ComponentDataset(area: b.id, name: "Old records", definition: ComponentDataset.documents, manager: package.installation)
        f.state.components.datasets[dataset.id] = dataset
        f.state.bindings?[1].enabled = false
        let raw = try AppJSON.encoder().encode(f.state.components)
        f.state.components = try AppJSON.decoder().decode(ComponentWorkspace.self, from: raw)
        #expect(f.state.components.areaMembers == nil)
        f.state.migrateComponentMembership()
        f.state.migrateComponentMembership()
        #expect(f.state.components.areaMembers == [area:[package.storageKey]])
        #expect(f.state.bindings?[1].enabled == false)
        let catalog = try f.state.componentCatalog(.object([:]))
        let first = try #require(catalog["installations"]?.list.first)
        #expect(first["areas"]?.strings.contains(b.id.uuidString) == true)
        #expect(first["memberAreas"]?.strings == [area.uuidString])
        #expect(first["bindingCount"]?.intValue == 2)
        f.state.app.areas.removeAll { $0.id == area }
        f.state.migrateComponentMembership()
        #expect(f.state.componentMembership.isEmpty)
        #expect(f.state.components.datasets[dataset.id] != nil)
    }

    @Test func catalogAdvertisesAlwaysOnWithoutOverridingFeatureChoices() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var f = try LookupFixture(root)
        let area = try #require(f.pin.scope.areaID)
        let project = Project(name: "Scope", areaID: area)
        f.state.app.projects.append(project)
        let key = try #require(f.state.installed?.keys.first)
        let notice = UUID()
        f.state.components.pauseMigrationNotices = [area: [key: notice]]
        f.state.bindings?[1].enabled = false
        for fields: [String: CJ] in [[:], ["area": .id(area)], ["area": .id(area), "project": .id(project.id)]] {
            let catalog = try f.state.componentCatalog(.object(fields))
            #expect(catalog["componentsAlwaysOn"] == .int(1))
            #expect(catalog["componentPause"] == nil && catalog["areaEnabled"] == .bool(true))
            let item = try #require(catalog["installations"]?.list.first)
            #expect(item["memberAreas"] == .array([.id(area)]))
            #expect(item["pausedMemberAreas"] == .array([]) && item["pausedComponentAreas"] == .array([]))
            let noticeValue: CJ? = fields.count == 1 ? .id(notice) : nil
            #expect(item["pauseMigrationNotice"] == noticeValue)
            guard fields["area"] != nil else { continue }
            let rows = try #require(catalog["bindings"]?.list)
            #expect(rows.count == 2)
            for binding in f.state.bindings ?? [] {
                let row = try #require(rows.first { $0["id"] == .id(binding.id) })
                #expect(row["enabled"] == .bool(binding.enabled))
                #expect(row["configuredEnabled"] == .bool(binding.enabled))
            }
        }
        #expect(f.state.components.pauseMigrationNotices?[area]?[key] == notice)
    }

    @Test func retiredSwitchesLeaveProjectAccessIntactUntilMemberRemoval() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var f = try LookupFixture(root)
        let area = try #require(f.pin.scope.areaID)
        let project = Project(name: "Project", areaID: area)
        f.state.app.projects.append(project)
        let gateway = OperationGateway(registry: f.registry)
        let draft = OptionsRequest(Chat(title: "Project chat", role: .task, projectID: project.id, areaID: area))
        func options() throws -> TurnCatalog {
            try gateway.options(draft, device: f.pin.deviceID, in: f.state)
        }
        let package = try #require(f.state.installed?.values.first)
        let membership: [String:CJ] = ["workspaceID":.id(try #require(f.state.workspaceID)), "area":.id(area),
            "installation":.string(package.storageKey), "generation":.id(try #require(package.generation))]
        let before = try f.state.componentCatalog(.object(["area":.id(area)]))
        let registry = f.registry
        for action in ["areaEnabled", "componentEnabled"] {
            for enabled in [true, false] {
                var fields = membership
                if action == "areaEnabled" { fields["installation"] = nil; fields["generation"] = nil }
                fields["action"] = .string(action)
                fields["enabled"] = .bool(enabled)
                do {
                    try f.state.editAreaComponents(.object(fields), registry: registry)
                    Issue.record("A retired switch was accepted")
                } catch let error as Abort {
                    #expect(error.status == .conflict && error.reason.lowercased().contains("update"))
                }
            }
        }
        #expect(try f.state.componentCatalog(.object(["area":.id(area)])) == before)
        #expect(try !options().skills.isEmpty)
        #expect(try !options().resources.isEmpty)
        let rejected = try #require(f.state.bindings?.first)
        try f.state.editAreaComponents(.object(membership.merging(["action":.string("leave")]) { _,v in v }),
                                       registry:f.registry)
        #expect(try options().skills.isEmpty)
        #expect(try options().resources.isEmpty)
        let legacy = try gateway.inventory(f.state, device: f.pin.deviceID)
        #expect(legacy.bindings.isEmpty && legacy.documents.count == 2)
        var attempted = f.state
        #expect(throws: (any Error).self) {
            try gateway.apply(.init(0,.bind(rejected)), device: f.pin.deviceID, state: &attempted)
        }
        let frozen = try gateway.runCatalog(for: f.pin, in: f.state, local: true, checking: nil).1
        #expect(frozen.skills.isEmpty && frozen.resources.isEmpty)
        #expect(f.state.components.datasets.values.first?.documentIDs.contains(f.first.id) == true)
        #expect(try Data(contentsOf:f.registry.file(f.first.id)).count > 0)
        try f.state.editAreaComponents(.object(membership.merging(["action":.string("join")]) { _,v in v }),
                                       registry:f.registry)
        #expect(f.state.bindings?.isEmpty == true && f.state.documents?.count == 2)
        #expect(try options().resources.isEmpty)
    }

    @Test func concurrentRetiredActionsAreAuthenticatedAndNeverAdvanceRevisions() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try Host(environment: ["AIDES_DATA_DIR": root.path])
        let service = try await AidesService(host: host)
        let registry = ComponentRegistry(workspace: host.directory)
        let gateway = OperationGateway(registry: registry)
        let local = PairedDevice(name: "Local"), peer = PairedDevice(name: "Peer")
        let area = Area(name: "Study", icon: .book, sortOrder: 0)
        try await service.store.update { state in
            state.app.areas = [area]
            state.app.devices = [local, peer]
            try registry.install(LocalImport(at: ComponentTests.library), state: &state)
            let key = try #require(state.installed?.keys.first)
            state.components.areaMembers = [area.id: [key]]
            try state.bind(ComponentBinding(area: area.id, component: key, kind: .skill, entry: "review-spec"))
        }
        let initial = await service.store.snapshot()
        let item = try #require(initial.installed?.values.first)
        let current = try #require(initial.contextRevision)
        let workspace = try #require(initial.workspaceID)
        let generation = try #require(item.generation)
        let query = CJ.object(["area": .id(area.id)])
        let before = try initial.componentCatalog(query)
        var requests = [CJ]()
        for action in ["areaEnabled", "componentEnabled"] {
            for enabled in [true, false] {
                var fields: [String: CJ] = ["action": .string(action), "workspaceID": .id(workspace),
                    "area": .id(area.id), "revision": .int(current), "enabled": .bool(enabled)]
                if action == "componentEnabled" {
                    fields["installation"] = .string(item.storageKey)
                    fields["generation"] = .id(generation)
                }
                requests.append(.object(fields))
                fields["revision"] = .int(current + 1)
                requests.append(.object(fields))
            }
        }
        do {
            _ = try await gateway.manage(requests[0], device: UUID(), service: service)
            Issue.record("Unpaired request was accepted")
        } catch let error as Abort {
            #expect(error.status == .unauthorized)
        }
        let responses = try await withThrowingTaskGroup(of: Bool.self) { group in
            for device in [local.id, peer.id] {
                for request in requests {
                    group.addTask {
                        do {
                            _ = try await gateway.manage(request, device: device, service: service)
                            return false
                        } catch let error as Abort {
                            return error.status == .conflict && error.reason.lowercased().contains("update")
                        }
                    }
                }
            }
            var rejected = 0
            for try await response in group where response { rejected += 1 }
            return rejected
        }
        #expect(responses == 16)
        let after = await service.store.snapshot()
        #expect(after.contextRevision == current && after.app.revision == initial.app.revision)
        #expect(try after.componentCatalog(query) == before)
        #expect(after.bindings?.first?.enabled == true)
    }

    @Test func membershipUpdatesRequireTheCurrentWorkspaceGenerationAndRevision() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try Host(environment: ["AIDES_DATA_DIR": root.path])
        let service = try await AidesService(host: host)
        let registry = ComponentRegistry(workspace:host.directory)
        let gateway = OperationGateway(registry:registry)
        let a = PairedDevice(name:"A"), b = PairedDevice(name:"B")
        let area = Area(name:"Study",icon:.book,sortOrder:0)
        try await service.store.update { state in
            state.app.areas = [area]
            state.app.devices = [a,b]
            try registry.install(LocalImport(at: ComponentTests.library), state: &state)
        }
        let initial = await service.store.snapshot()
        let item = try #require(initial.installed?.values.first)
        let request: [String:CJ] = ["action":.string("join"), "workspaceID":.id(try #require(initial.workspaceID)),
            "area":.id(area.id), "revision":.int(initial.contextRevision ?? 0), "installation":.string(item.storageKey),
            "generation":.id(try #require(item.generation))]
        for field in ["workspaceID","generation","installation","area"] {
            let stale = CJ.object(request.merging([field:.id(UUID())]) { _,v in v })
            await #expect(throws: (any Error).self) { try await gateway.manage(stale, device:a.id, service:service) }
        }
        async let left = try? gateway.manage(.object(request), device:a.id, service:service)
        async let right = try? gateway.manage(.object(request), device:b.id, service:service)
        let results = await [left,right]
        #expect(results.compactMap { $0 }.count == 1)
        let reopened = try await AidesService(host:host)
        let current = await reopened.store.snapshot()
        #expect(current.componentMembership[area.id] == [item.storageKey])
        #expect(current.bindings?.isEmpty != false && current.components.settings.isEmpty)
        var stale = current
        #expect(throws: (any Error).self) {
            try gateway.apply(.init(current.contextRevision ?? 0, .uninstall(item.storageKey,[])), device:a.id, state:&stale)
        }
        _ = try await gateway.manage(.object(["action":.string("uninstall"), "installation":.string(item.storageKey),
                                               "revision":.int(try #require(current.contextRevision))]),device:b.id, service:reopened)
        #expect(await reopened.store.snapshot().componentMembership.isEmpty)
    }
}
