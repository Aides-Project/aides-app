import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentPageNavigationTests {
    private let area = UUID()
    private let install = UUID().uuidString

    private func row(_ id: String, entry: String, connector: String? = nil) -> ComponentJSON {
        var item: ComponentJSON = .object([
            "area": .string(area.uuidString), "id": .string(id), "entry": .string(entry),
            "installation": .string(install), "name": .string(entry), "kind": .string("connector"),
            "enabled": .bool(true), "version": .number(1)
        ])
        if let connector {
            item = item.updating("kind", .string("view")).updating("connector", .string(connector))
                .updating("connectorVersion", .number(1))
        }
        return item
    }

    private func client(_ rows: [ComponentJSON], paused: Bool = false,
                        unavailable: [String] = []) async -> ComponentClient {
        let package = ComponentJSON.object([
            "id": .string(install), "memberAreas": .array([.string(area.uuidString)]),
            "pausedComponentAreas": .array(paused ? [.string(area.uuidString)] : [])
        ])
        let catalog = ComponentJSON.object([
            "revision": .number(1), "workspaceID": .string(UUID().uuidString),
            "memberships": .bool(true), "areaEnabled": .bool(true), "componentPause": .number(1),
            "installations": .array([package]), "bindings": .array(rows),
            "unavailablePages": .array(unavailable.map(ComponentJSON.string))
        ])
        let client = ComponentClient(area: area) { request in
            #expect(request["action"] == .string("catalog"))
            return catalog
        }
        await client.refresh()
        return client
    }

    @Test func onlyOneAuthorizedSameSourceDestinationCanNavigate() async {
        let source = row("posts", entry: "Posts", connector: "work")
        let terms = row("terms", entry: "Terms", connector: "work")
        let local = row("drafts", entry: "Drafts", connector: "local")
        let rows = [source, terms, local, row("work", entry: "Office"), row("local", entry: "Local")]
        let live = await client(rows)
        let direct = ComponentNavigationRoute.resolve("Terms", from: source, client: live, online: true)
        #expect(direct == .direct(id: "terms", epoch: live.epoch))
        #expect(ComponentNavigationRoute.resolve("Drafts", from: source, client: live, online: true) == .sidebar(["Drafts"]))
        #expect(live.pageDestination("Drafts", from: source) == nil)
        #expect(ComponentNavigationRoute.resolve("Terms", from: source, client: live, online: true,
                                                allowsDirect: false) == .sidebar(["Terms"]))
        #expect(ComponentNavigationRoute.resolve("Terms", from: source, client: live, online: false) == .offline)
        let inactive = await client(rows, paused: true)
        #expect(ComponentNavigationRoute.resolve("Terms", from: source, client: inactive, online: true) == .unverified)
        let stale = await client(rows, unavailable: ["terms"])
        #expect(ComponentNavigationRoute.resolve("Terms", from: source, client: stale, online: true) == .setup)
        live.invalidate()
        #expect(ComponentNavigationRoute.resolve("Terms", from: source, client: live, online: true) == .unverified)
    }

    @Test func ambiguousAccessOnlyNamesActualSidebarEntries() async throws {
        let source = row("posts", entry: "Posts", connector: "work")
        let target = row("terms", entry: "Terms", connector: "work")
        let duplicate = target.updating("id", .string("other"))
        let hidden = row("private", entry: "Terms", connector: "work").updating("name", .string("Sensitive"))
        let scoped = [
            hidden.updating("projects", .array([.string(UUID().uuidString)])),
            hidden.updating("area", .string(UUID().uuidString)),
            hidden.updating("installation", .string(UUID().uuidString)),
            hidden.updating("enabled", .bool(false)),
            hidden.updating("connectorVersion", .number(2))
        ]
        let base = [source, row("work", entry: "Work")] + scoped
        let live = await client(base + [target, duplicate])
        let route = ComponentNavigationRoute.resolve("Terms", from: source, client: live, online: true)
        guard case let .sidebar(names) = route else { Issue.record("Ambiguity must not navigate"); return }
        #expect(Set(names).count == 2)
        #expect(names.allSatisfy { $0.hasPrefix("Terms") && !$0.contains("Sensitive") })
        let empty = await client(base)
        #expect(ComponentNavigationRoute.resolve("Terms", from: source, client: empty, online: true) == .setup)
    }

    @Test func groupsOnlyPlainAdjacentNavigationRows() {
        let item = ComponentJSON.object(["type": .string("navigation"), "target": .string("example")])
        let row = ComponentJSON.object(["type": .string("row"), "children": .array([item])])
        let controls = [row, row, row.updating("visibleWhen", .string("enabled")),
                        row.updating("accessibility", .string("label")), item]
        #expect(ComponentNavigationRoute.group(controls, at: 0) == [item, item])
        #expect(ComponentNavigationRoute.group(controls, at: 1) == [])
        #expect(ComponentNavigationRoute.group(controls, at: 0, visible: { _ in false }) == nil)
        for index in 2..<controls.count {
            #expect(ComponentNavigationRoute.group(controls, at: index) == nil)
        }
    }
}
