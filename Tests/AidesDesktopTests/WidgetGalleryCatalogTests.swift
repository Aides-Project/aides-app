import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct WidgetGalleryCatalogTests {
    @MainActor private final class Host {
        let workspace = Workspace(preview: true)
        let target = Area(name: "Lab", icon: .book, sortOrder: 9)
        let source = Area(name: "Lab", icon: .calendar, sortOrder: 0)
        let other = Area(name: "Office", icon: .briefcase, sortOrder: 3)
        let hidden = Area(name: "Invisible", icon: .star, sortOrder: 4)
        var workspaceID = UUID()
        var reads = [String]()
        var rows = [ComponentJSON]()
        var bindings = [ComponentJSON]()
        var memberships = true
        var failed = false
        var revision = 7
        var grid: ComponentJSON? = .object([
            "version": .number(3), "areaRevision": .number(0), "columns": .number(2), "items": .array([])
        ])

        init() {
            workspace.deviceID = UUID()
            workspace.state.areas = [other, target, source]
        }

        func item(_ name: String, widgets: [String], areas: [Area]) -> ComponentJSON {
            let definitions = widgets.map { key in
                ComponentJSON.object(["id": .string(key), "name": .string(key.capitalized)])
            }
            return .object([
                "id": .string(UUID().uuidString), "generation": .string(UUID().uuidString),
                "source": .string("github"), "official": .bool(true),
                "memberAreas": .array(areas.map { .string($0.id.uuidString) }),
                "manifest": .object(["id": .string(name.lowercased()), "version": .string("1.2.0"),
                                     "name": .string(name), "widgets": .array(definitions)])
            ])
        }

        func client(project: UUID? = nil) -> ComponentClient {
            ComponentClient(area: target.id, project: project) { [self] fields in
                reads.append(fields["action"]?.stringValue ?? "")
                #expect(fields["area"] == .string(target.id.uuidString))
                if failed { throw URLError(.notConnectedToInternet) }
                return .object([
                    "revision": .number(Double(revision)), "workspaceID": .string(workspaceID.uuidString),
                    "memberships": .bool(memberships), "areaEnabled": .bool(true),
                    "activationVersion": .number(1), "featureSwitchVersion": .number(1),
                    "installations": .array(rows), "bindings": .array(bindings), "widgetRevision": .number(0),
                    "connections": .array([.object(["name": .string("Private account")])])
                ]).updating("widgetGrid", grid)
            }
        }

        func snapshot(_ client: ComponentClient) -> WidgetGalleryCatalog {
            WidgetGalleryCatalog(workspace: workspace, area: target, client: client)
        }

        func all(_ client: ComponentClient) -> [WidgetGalleryDefinition] {
            snapshot(client).definitions(installationID: nil, query: "")
        }
    }

    @Test func allAreasUseDefinitionsNotBindingsAndNeverReadAnotherArea() async throws {
        let host = Host()
        let calendar = host.item("Calendar", widgets: ["today", "agenda"], areas: [host.source, host.target])
        let weather = host.item("Weather", widgets: ["today"], areas: [host.other, host.hidden])
        host.rows = [weather, host.item("Terminal", widgets: [], areas: [host.target]), calendar,
                     host.item("Private", widgets: ["health"], areas: [host.hidden]),
                     host.item("Unassigned", widgets: ["news"], areas: []).updating("areas", .array([.string(host.target.id.uuidString)]))]
        host.bindings = [.object([
            "id": .string(UUID().uuidString), "area": .string(host.target.id.uuidString),
            "installation": calendar["id"] ?? .null, "kind": .string("widget"), "entry": .string("today"),
            "enabled": .bool(false), "name": .string("My private name"),
            "widgetLayout": .object(["hidden": .bool(true)])
        ])]
        let client = host.client()
        await client.refresh()
        let catalog = host.snapshot(client)
        #expect(catalog.problem == nil && catalog.emptyText == nil)
        #expect(catalog.sidebar == [calendar])
        let all = catalog.definitions(installationID: nil, query: "")
        #expect(all.map(\.area.id) == [host.target.id, host.target.id, host.source.id, host.source.id, host.other.id])
        #expect(all.map(\.entryID) == ["today", "agenda", "today", "agenda", "today"])
        #expect(Set(all.map(\.id)).count == 5)
        #expect(all.allSatisfy { $0.sizes == [.small, .medium, .large] })
        #expect(catalog.definitions(installationID: calendar.fieldID, query: "").map(\.id) == Array(all.prefix(2)).map(\.id))
        #expect(catalog.definitions(installationID: weather.fieldID, query: "").isEmpty)
        #expect(catalog.definitions(installationID: nil, query: "  oFFice ").map(\.item) == [weather])
        #expect(catalog.definitions(installationID: nil, query: "PRIVATE").isEmpty)
        let crossArea = try #require(all.last)
        #expect(crossArea.current(workspace: host.workspace, area: host.target, client: client) == weather)
        #expect(crossArea.current(workspace: host.workspace, area: host.other, client: client) == nil)
        #expect(client.members == [host.rows[1], calendar])
        #expect(host.reads == ["catalog"])
    }

    @Test func stableIdentitySurvivesLocalizationSortingAndDifferentInstallations() async throws {
        let host = Host()
        let original = host.item("Calendar", widgets: ["today"], areas: [host.target])
            .updating("locales", .object(["zh-Hans": .object(["widget.today.name": .string("今天")])]))
        let duplicate = host.item("Calendar", widgets: ["today"], areas: [host.target])
        host.rows = [original, duplicate]
        let client = host.client()
        client.componentPreferences = ["zh-Hans"]
        await client.refresh()
        let catalog = host.snapshot(client)
        #expect(catalog.sidebar.map(\.fieldID) == [original.fieldID, duplicate.fieldID].sorted())
        #expect(catalog.definitions(installationID: nil, query: " 今天 ").map(\.item) == [original])
        let ids = host.all(client).map(\.id)
        #expect(Set(ids).count == 2)
        host.rows.reverse()
        client.componentPreferences = ["en"]
        await client.refresh(force: true)
        #expect(host.all(client).map(\.id) == ids)
        #expect(host.all(client).map(\.title) == ["Today", "Today"])
        let first = try #require(host.all(client).first)
        host.rows = [first.item.updating("generation", .string(UUID().uuidString))]
        await client.refresh(force: true)
        #expect(first.current(workspace: host.workspace, area: host.target, client: client) == nil)
        #expect(host.all(client).first?.id != first.id)
    }

    @Test func oldClicksCannotOutliveSourceVisibilityMembershipOrSession() async throws {
        let host = Host()
        let weather = host.item("Weather", widgets: ["today"], areas: [host.source])
        host.rows = [weather]
        let client = host.client()
        await client.refresh()
        let candidate = try #require(host.all(client).first)
        let peer = host.client()
        await peer.refresh()
        #expect(candidate.current(workspace: host.workspace, area: host.target, client: peer) == nil)
        host.workspace.state.areas.removeAll { $0.id == host.source.id }
        #expect(host.all(client).isEmpty)
        #expect(candidate.current(workspace: host.workspace, area: host.target, client: client) == nil)
        host.workspace.state.areas.append(host.source)
        host.rows = [weather.updating("memberAreas", .array([]))]
        await client.refresh(force: true)
        #expect(candidate.current(workspace: host.workspace, area: host.target, client: client) == nil)
        host.rows = [weather]
        host.workspaceID = UUID()
        await client.refresh(force: true)
        #expect(candidate.current(workspace: host.workspace, area: host.target, client: client) == nil)
        let replacement = try #require(host.all(client).first)
        host.workspace.deviceID = UUID()
        #expect(replacement.current(workspace: host.workspace, area: host.target, client: client) == nil)
        host.workspace.state.areas.removeAll { $0.id == host.target.id }
        #expect(host.snapshot(client).problem != nil && host.all(client).isEmpty)
    }

    @Test func malformedProjectionOrFailedReadNeverBecomesAnEmptyWorkspace() async {
        let host = Host()
        let row = host.item("Calendar", widgets: ["week"], areas: [host.target])
        let client = host.client()
        #expect(host.snapshot(client).emptyText == nil)
        for rows in [[row, row], [row.updating("memberAreas", nil)],
                     [host.item("Calendar", widgets: ["week", "week"], areas: [host.target])]] {
            host.rows = rows
            await client.refresh(force: true)
            let catalog = host.snapshot(client)
            #expect(catalog.problem != nil && catalog.emptyText == nil && !catalog.canJoin)
            #expect(catalog.sidebar.isEmpty && host.all(client).isEmpty)
        }
        host.rows = [row]
        let project = host.client(project: UUID())
        await project.refresh()
        #expect(host.snapshot(project).problem != nil && host.all(project).isEmpty)
        host.memberships = false
        await client.refresh(force: true)
        #expect(host.snapshot(client).problem != nil && host.all(client).isEmpty)
        host.failed = true
        await client.refresh(force: true)
        #expect(client.message != nil && host.snapshot(client).problem == client.message)
        #expect(host.snapshot(client).emptyText == nil)
    }

    @Test func legacyAndUnverifiedLayoutsAreReadOnlyEvenWithVisibleDefinitions() async throws {
        let host = Host()
        let widget = host.item("Calendar", widgets: ["agenda"], areas: [host.target, host.source])
        host.rows = [widget]
        let grid = host.grid
        let client = host.client()
        await client.refresh()
        let definition = try #require(host.all(client).first)
        let placement = WidgetGalleryPlacement(workspace: host.workspace, area: host.target, client: client,
                                              definition: definition, size: .small)
        let prior = try #require(placement.choices.first)
        #expect(prior.action == .configure)
        let id = UUID().uuidString
        host.bindings = [.object([
            "id": .string(id), "area": .string(host.target.id.uuidString), "projects": .array([]),
            "kind": .string("widget"), "entry": .string("agenda"), "installation": .string(widget.fieldID),
            "version": .number(1), "enabled": .bool(true)
        ])]
        for reason in [WidgetLayoutQueue.ReadOnlyReason.legacyHost, .unverified] {
            host.grid = reason == .legacyHost ? nil : grid?.updating("items", .array([.object([:])]))
            await client.refresh(force: true)
            let catalog = host.snapshot(client)
            let layout = client.widgetLayout
            #expect(layout.readOnlyReason == reason && layout.message == reason.message)
            #expect(catalog.problem == reason.message && !catalog.canJoin)
            #expect(catalog.sidebar == [widget])
            #expect(catalog.definitions(installationID: nil, query: "agenda").count == 2)
            #expect(!layout.canEdit && !layout.hide(id) && !layout.place(id, size: .small))
            #expect(placement.choices.isEmpty && placement.perform(prior) == .unavailable)
            if reason == .legacyHost {
                #expect(layout.grid?.visible.map(\.id) == [id])
                #expect(DashboardGridCards(client).content(id) == .live(host.bindings[0]))
            } else {
                #expect(DashboardGridCards(client).content(id) == .unavailable)
            }
        }
        #expect(WidgetLayoutQueue.ReadOnlyReason.legacyHost.message != WidgetLayoutQueue.ReadOnlyReason.unverified.message)
        host.bindings = []
        host.grid = grid
        await client.refresh(force: true)
        #expect(client.widgetLayout.message == nil && client.widgetLayout.editable)
        #expect(host.snapshot(client).problem == nil && placement.choices.first?.action == .configure)
        #expect(host.reads.allSatisfy { $0 == "catalog" })
    }

    @Test func readOnlyLayoutNeverOffersActivationFromEmptyGallery() async {
        let host = Host()
        let client = host.client()
        host.rows = [host.item("Calendar", widgets: ["agenda"], areas: [])]
        host.grid = nil
        await client.refresh()
        let snapshot = host.snapshot(client)
        #expect(snapshot.problem == WidgetLayoutQueue.ReadOnlyReason.legacyHost.message)
        #expect(!snapshot.canJoin && snapshot.emptyText == nil)
        #expect(host.reads == ["catalog"])
    }

    @Test func onlyOfferToJoinComponentsWithUsableWidgets() async {
        let host = Host()
        let client = host.client()
        await client.refresh()
        let noPackages = host.snapshot(client)
        #expect(noPackages.emptyText != nil && noPackages.problem == nil && !noPackages.canJoin)
        let calendar = host.item("Calendar", widgets: ["agenda"], areas: [])
        let terminal = host.item("Terminal", widgets: [], areas: [host.target])
        host.rows = [calendar]
        await client.refresh(force: true)
        let noMembers = host.snapshot(client)
        #expect(noMembers.emptyText != nil && noMembers.canJoin)
        host.rows.append(terminal)
        await client.refresh(force: true)
        let noWidgets = host.snapshot(client)
        #expect(noWidgets.emptyText != noMembers.emptyText && noWidgets.canJoin)
        host.rows = [terminal, calendar.updating("invalid", .bool(true))]
        await client.refresh(force: true)
        #expect(!host.snapshot(client).canJoin && host.all(client).isEmpty)
        host.rows = [terminal]
        await client.refresh(force: true)
        #expect(host.snapshot(client).emptyText != noPackages.emptyText && !host.snapshot(client).canJoin)
        #expect(host.reads.allSatisfy { $0 == "catalog" })
    }
}
