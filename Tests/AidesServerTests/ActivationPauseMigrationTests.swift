import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ActivationPauseMigrationTests {
    @Test func evenMissingPackagesKeepTheirScopeAndCannotReclaimRetiredGrants() throws {
        let area = UUID(), workspace = UUID(), installation = UUID()
        let key = installation.uuidString
        func connector(_ area: UUID, enabled: Bool) -> ComponentBinding {
            var row = ComponentBinding(area: area, component: key, kind: .connector, entry: "primary")
            row.enabled = enabled
            row.generation = UUID()
            row.version = 11
            return row
        }
        var live = connector(area, enabled: true)
        live.projects = [UUID()]
        let manual = connector(area, enabled: false)
        let stale = connector(area, enabled: false)
        let revoked = connector(area, enabled: false)
        let unknown = connector(area, enabled: false)
        let sibling = connector(UUID(), enabled: true)
        let staleGeneration = UUID()

        var state = ServerState()
        state.workspaceID = workspace
        state.bindings = [live, manual, stale, revoked, unknown, sibling]
        let settings = CJ.object([
            "operations": .array([.string("read")]), "name": .string("Keep me"),
            "configuration": .object(["mode": .string("local")]), "connection": .id(UUID()),
            "resources": .array([.string("original")]), "expires": .int(12345),
            "slots": .object(["items": .object(["dataset": .id(UUID())])])
        ])
        state.components.settings = [live.id: settings, sibling.id: settings]
        func choice(_ row: ComponentBinding, enabled: Bool, generation: UUID? = nil) -> ActivationChoice {
            ActivationChoice(workspace: workspace, installation: installation, area: row.area, kind: row.kind,
                             entry: row.entry, binding: row.id, version: "1.0.0", reviewed: ["read": "previous"],
                             selected: ["read"], enabled: enabled, removed: false,
                             disabledGeneration: generation, suspendedSelection: enabled ? nil : true)
        }
        state.components.activationChoices = [
            choice(manual, enabled: false, generation: manual.generation),
            choice(stale, enabled: false, generation: staleGeneration),
            choice(revoked, enabled: true), choice(sibling, enabled: true)
        ]
        let retired = try state.disablePausedFeatures(in: area, installation: key)
        #expect(retired.count == 5 && retired[live.id]?.enabled == true)
        let disabled = try #require(state.bindings?.filter { $0.area == area })
        #expect(disabled.allSatisfy { !$0.enabled && $0.version == 12 && $0.generation == retired[$0.id]?.generation })
        #expect(disabled.first { $0.id == live.id }?.projects == live.projects)
        #expect(state.components.settings[live.id]?["operations"] == .array([]))
        for (field, value) in settings.objectValue ?? [:] where field != "operations" {
            #expect(state.components.settings[live.id]?[field] == value)
        }
        let choices = try #require(state.components.activationChoices?.filter { $0.area == area })
        #expect(choices.count == disabled.count)
        #expect(choices.allSatisfy { !$0.enabled && $0.selected.isEmpty && $0.suspendedSelection == nil })
        #expect(choices.first { $0.binding == live.id }?.disabledGeneration == live.generation)
        #expect(choices.first { $0.binding == manual.id }?.disabledGeneration == manual.generation)
        #expect(choices.first { $0.binding == manual.id }?.reviewed == ["read": "previous"])
        #expect(choices.first { $0.binding == stale.id }?.disabledGeneration == staleGeneration)
        #expect(choices.first { $0.binding == revoked.id }?.requiresReview == true)
        #expect(choices.first { $0.binding == unknown.id }?.requiresReview == true)
        #expect(state.bindings?.last?.enabled == true && state.bindings?.last?.version == sibling.version)
        #expect(state.components.settings[sibling.id] == settings)
        #expect(state.components.activationChoices?.first { $0.binding == sibling.id }?.selected == Set(["read"]))
    }

    @Test func unboundEntriesStayOffThroughRepairAndUpgrade() throws {
        let area = Area(name: "Sample", icon: .hammer, sortOrder: 0)
        let workspace = UUID(), installation = UUID()
        let key = installation.uuidString
        let manifest = #"""
        {"schemaVersion":1,"id":"sample","name":"Sample","version":"1.0.0",
         "connectors":[{"id":"entry","name":"Source","entry":"connectors/source.json"}],
         "skills":[{"id":"entry","name":"Skill","entry":"skills/sample.md"}],
         "views":[{"id":"entry","name":"View","entry":"views/sample.json"}],
         "widgets":[{"id":"entry","name":"Widget","entry":"widgets/sample.json","requires":["connector:entry"]}]}
        """#
        func package(_ version: String) throws -> InstalledComponent {
            let body = manifest.replacingOccurrences(of: "1.0.0", with: version)
            let parsed = try JSONDecoder().decode(ComponentManifest.self, from: Data(body.utf8))
            let hashes = Dictionary(uniqueKeysWithValues: parsed.entries.map { ($0.1.entry, version) })
            return InstalledComponent(manifest: parsed, source: "synthetic", hashes: hashes,
                                      installation: installation, definitions: [
                                        "connectors/source.json": .object(["operations": .array([
                                            .object(["id": .string("read")])
                                        ])])
                                      ])
        }
        var state = ServerState()
        state.workspaceID = workspace
        state.app.areas = [area]
        state.components.areaMembers = [area.id: [key]]
        let first = try package("1.0.0")
        state.installed = [key: first]
        func prior(_ kind: EntryKind, removed: Bool = false, review: Bool = false) -> ActivationChoice {
            ActivationChoice(workspace: workspace, installation: installation, area: area.id,
                             kind: kind, entry: "entry", binding: nil, version: "1.0.0",
                             reviewed: [:], selected: kind == .connector ? ["read"] : [],
                             enabled: !removed && !review, removed: removed, requiresReview: review)
        }
        state.components.activationChoices = [prior(.connector), prior(.skill, removed: true), prior(.view, review: true)]
        let retired = try state.disablePausedFeatures(in: area.id, installation: key)
        #expect(retired.isEmpty)
        let data = try JSONEncoder().encode(state.components)
        state.components = try JSONDecoder().decode(ComponentWorkspace.self, from: data)
        for current in [first, try package("2.0.0")] {
            if current.manifest.version != first.manifest.version {
                state.installed = [key: current]
                try state.prepareActivationUpgrade(from: first, to: current)
            }
            let choices = try #require(state.components.activationChoices)
            #expect(choices.count == 4)
            #expect(choices.allSatisfy { !$0.enabled && $0.selected.isEmpty })
            #expect(choices.first { $0.kind == .skill }?.removed == true)
            #expect(choices.first { $0.kind == .view }?.requiresReview == true)
            let planner = ActivationPlanner(state: state, request: .object([:]), intent: .object(["repair": .bool(true)]),
                                            package: current, workspace: workspace, area: area.id,
                                            installation: installation, device: UUID())
            let rows = try planner.entries()
            #expect(rows.count == 4)
            #expect(rows.allSatisfy { $0["status"] == .string("disabled") })
            #expect(rows.first { $0["kind"] == .string("connector") }?["selected"] == .array([]))
        }
    }

    @Test func versionOverflowDoesNotPartlyCloseTheInstallation() throws {
        let area = UUID(), key = UUID().uuidString
        let first = ComponentBinding(area: area, component: key, kind: .view, entry: "a")
        var last = ComponentBinding(area: area, component: key, kind: .widget, entry: "b")
        last.version = Int.max
        var state = ServerState()
        state.workspaceID = UUID()
        state.bindings = [first, last]
        #expect(throws: (any Error).self) {
            try state.disablePausedFeatures(in: area, installation: key)
        }
        #expect(state.bindings?.allSatisfy { $0.enabled } == true)
        #expect(state.bindings?.first?.version == first.version)
        #expect(state.components.activationChoices == nil)
    }
}
