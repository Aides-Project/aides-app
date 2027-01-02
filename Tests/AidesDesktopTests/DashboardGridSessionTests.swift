import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct DashboardGridSessionTests {
    private let area = UUID()
    private let workspace = UUID()

    private func client(project: UUID? = nil, packages: [ComponentJSON] = []) -> ComponentClient {
        let snapshot = ComponentJSON.object([
            "workspaceID": .string(workspace.uuidString), "revision": .number(7), "memberships": .bool(true),
            "areaEnabled": .bool(true), "componentsAlwaysOn": .number(1),
            "bindings": .array([]), "installations": .array(packages)
        ])
        return ComponentClient(area: area, project: project) { request in
            #expect(request["action"] == .string("catalog"))
            return snapshot
        }
    }

    @Test func browsingNeedsNeitherAnInstanceNorAnEditableLayout() async throws {
        let client = client()
        await client.refresh()
        #expect(client.widgetRevision == nil)
        #expect(DashboardEmptyState.resolve(client) == .install)
        let target = try #require(DashboardGalleryTarget(client: client, area: area, workspace: workspace))
        await client.refresh(force: true)
        #expect(target.matches(client: client, area: area, workspace: workspace))
        #expect(!target.matches(client: client, area: UUID(), workspace: workspace))
        #expect(!target.matches(client: client, area: area, workspace: UUID()))
        #expect(!target.matches(client: self.client(), area: area, workspace: workspace))
        #expect(DashboardGalleryTarget(client: client, area: area, workspace: UUID()) == nil)
        #expect(DashboardGalleryTarget(client: self.client(project: UUID()), area: area, workspace: workspace) == nil)
    }

    @Test func distinguishMissingDefinitionsFromUnconfiguredWidgets() async {
        let package: ComponentJSON = .object([
            "id": .string(UUID().uuidString), "generation": .string(UUID().uuidString),
            "memberAreas": .array([.string(area.uuidString)]), "manifest": .object(["id": .string("sample")])
        ])
        let empty = client(packages: [package])
        await empty.refresh()
        #expect(DashboardEmptyState.resolve(empty) == .noWidgets)
        let available = client(packages: [package.updating("manifest", .object([
            "id": .string("sample"), "widgets": .array([.object(["id": .string("status")])])
        ]))])
        await available.refresh()
        #expect(DashboardEmptyState.resolve(available) == .setup)
    }

    @Test func placementAndRestrictedBindingsNeverConstructLivePanels() async {
        let packageID = UUID().uuidString, generation = UUID().uuidString
        let package: ComponentJSON = .object([
            "id": .string(packageID), "generation": .string(generation),
            "memberAreas": .array([.string(area.uuidString)])
        ])
        let bindingID = UUID().uuidString
        let id = WidgetGridItem.instanceID(bindingID: bindingID, size: .medium)
        let page: ComponentJSON = .object([
            "id": .string(bindingID), "version": .number(1), "area": .string(area.uuidString), "name": .string("Today"),
            "kind": .string("widget"), "enabled": .bool(true), "configuredEnabled": .bool(true),
            "installation": .string(packageID)
        ])
        let row: ComponentJSON = .object([
            "id": .string(id), "binding": .string(bindingID), "version": .number(1), "generation": .string(generation), "name": .string(""),
            "size": .string("medium"), "hidden": .bool(false), "placeholder": .bool(false)
        ])
        func load(_ item: ComponentJSON, _ binding: ComponentJSON) async -> ComponentClient {
            let snapshot = ComponentJSON.object([
                "workspaceID": .string(workspace.uuidString), "revision": .number(7), "memberships": .bool(true),
                "areaEnabled": .bool(true), "componentsAlwaysOn": .number(1), "widgetRevision": .number(4),
                "bindings": .array([binding]), "installations": .array([package]),
                "widgetGrid": .object(["version": .number(3), "areaRevision": .number(4), "items": .array([item])])
            ])
            let client = ComponentClient(area: area) { request in
                #expect(request["action"] == .string("catalog"))
                return snapshot
            }
            await client.refresh()
            return client
        }
        let normal = await load(row, page)
        #expect(DashboardGridCards(normal).content(id) == .live(page))
        #expect(DashboardGridCards(normal).canMove(id))
        let restricted = await load(row.updating("placeholder", .bool(true)), page)
        #expect(DashboardGridCards(restricted).content(id) == .repair(page))
        let replaced = await load(row.updating("generation", .string(UUID().uuidString)), page)
        #expect(DashboardGridCards(replaced).content(id) == .unavailable)
        let project = await load(row, page.updating("projects", .array([.string(UUID().uuidString)])))
        #expect(DashboardGridCards(project).content(id) == .unavailable)
        let hidden = await load(row.updating("hidden", .bool(true)),
                                page.updating("widgetLayout", .object(["hidden": .bool(true)])))
        #expect(DashboardGridCards(hidden).content(id) == .unavailable)
        #expect(hidden.widgetLayout.place(id, size: .medium))
        #expect(DashboardGridCards(hidden).content(id) == .placing)
        #expect(!DashboardGridCards(hidden).canMove(id))
        hidden.invalidate()
        #expect(DashboardGridCards(hidden).content(id) == .unavailable)
    }

    @Test func onlyTheSelectedPlacedSizeCanBeRemovedEvenIfItsSourceNeedsRepair() async throws {
        let binding = UUID().uuidString
        let installation = UUID().uuidString
        let generation = UUID().uuidString
        let package: ComponentJSON = .object([
            "id": .string(installation), "generation": .string(generation),
            "memberAreas": .array([.string(area.uuidString)])
        ])
        let page: ComponentJSON = .object([
            "id": .string(binding), "version": .number(1), "area": .string(area.uuidString),
            "name": .string("Agenda"), "kind": .string("widget"), "enabled": .bool(true),
            "configuredEnabled": .bool(true), "installation": .string(installation)
        ])
        func instance(_ size: WidgetGridSize, at row: Int) -> ComponentJSON {
            let id = WidgetGridItem.instanceID(bindingID: binding, size: size)
            return .object(["id": .string(id), "binding": .string(binding), "generation": .string(generation),
                            "version": .number(1), "size": .string(size.rawValue), "hidden": .bool(false),
                            "placeholder": .bool(false), "row": .number(Double(row)), "column": .number(0),
                            "name": .string(size == .medium ? "Historic label" : "")])
        }
        let original = [instance(.medium, at: 3), instance(.large, at: 0), instance(.small, at: 2)]
        @MainActor final class Catalog {
            var rows: [ComponentJSON] = []
            var version = 3
            var revision = 0
        }
        let catalog = Catalog()
        catalog.rows = original
        let client = ComponentClient(area: area) { request in
            #expect(request["action"] == .string("catalog"))
            return .object([
                "workspaceID": .string(workspace.uuidString), "revision": .number(7), "memberships": .bool(true),
                "areaEnabled": .bool(true), "componentsAlwaysOn": .number(1), "widgetRevision": .number(Double(catalog.revision)),
                "bindings": .array([page.updating("widgetLayout", original.first)]), "installations": .array([package]),
                "widgetGrid": .object(["version": .number(Double(catalog.version)), "areaRevision": .number(Double(catalog.revision)), "columns": .number(2),
                                       "items": .array(catalog.rows)])
            ])
        }
        await client.refresh()
        let layout = client.widgetLayout
        let frozen = AddedWidget.rows(client)
        #expect(frozen.map { $0.item.size } == [.large, .small, .medium])
        #expect(frozen.map(\.title) == ["Agenda", "Agenda", "Historic label"])
        #expect(frozen.filter { $0.matches("historic") }.count == 1)
        #expect(frozen.allSatisfy { $0.canRemove(from: layout) })
        let middle = try #require(frozen.last)
        catalog.rows = original.map { $0.updating("placeholder", .bool(true)) }
        catalog.revision += 1
        await client.refresh(force: true)
        #expect(!middle.remove(from: layout))
        let expired = AddedWidget.rows(client)
        #expect(expired.count == 3)
        #expect(expired.allSatisfy { !$0.matches("Agenda") && !$0.matches("Historic") })
        let target = try #require(expired.first { $0.item.size == .medium })
        #expect(target.remove(from: layout))
        #expect(!target.remove(from: layout))
        #expect(AddedWidget.rows(client).map { $0.item.size } == [.large, .small])
        client.invalidate()
        #expect(AddedWidget.rows(client).isEmpty)
        #expect(!target.remove(from: layout))

        catalog.version = 2
        catalog.rows = [original[0].updating("id", .string(binding)).updating("binding", nil)]
        catalog.revision += 1
        await client.refresh(force: true)
        let legacy = try #require(AddedWidget.rows(client).first)
        #expect(legacy.title == "Historic label")
        #expect(!legacy.remove(from: client.widgetLayout))
        #expect(!DashboardGridCards(client).canMove(binding))
    }

    @Test func aNewWidgetBindingHasNoLayoutFields() {
        let entry = ComponentJSON.object(["id": .string("agenda"), "name": .string("Agenda")])
        let draft = BindingDraft(area: area, installation: UUID().uuidString, kind: "widget", entry: entry)
        #expect(draft.value["size"] == nil && draft.value["order"] == nil && draft.value["widgetLayout"] == nil)
    }

    @Test func legacyReadOnlyProjectionRespectsHiddenAndRestrictedPages() async throws {
        let area = UUID()
        func item(_ id: String) -> ComponentJSON {
            .object(["id": .string(id), "name": .string("Spending"), "installation": .string("local"),
                     "area": .string(area.uuidString), "kind": .string("widget"),
                     "enabled": .bool(true), "version": .number(6), "projects": .array([])])
        }
        let hidden = item("next").updating("widgetLayout", .object(["hidden": .bool(true)]))
        let allowed = [item("desk"), item("travel"), hidden]
        let unavailable = [item("project").updating("projects", .array([.string("scoped")])),
                           item("disabled").updating("enabled", .bool(false)),
                           item("stale").updating("connector", .string("not-authorized")),
                           item("other").updating("area", .string(UUID().uuidString))]
        var requests = [String]()
        let client = ComponentClient(area: area) { payload in
            requests.append(payload["action"]?.stringValue ?? "")
            return .object(["revision": .number(1), "widgetRevision": .number(2),
                            "installations": .array([]), "bindings": .array(allowed + unavailable)])
        }
        await client.refresh()
        let layout = client.widgetLayout
        let grid = try #require(layout.grid)
        #expect(grid.visible.map(\.id) == ["desk", "travel"])
        #expect(grid["next"]?.hidden == true && grid.items.count == 3)
        let card = try #require(grid["travel"])
        #expect(!layout.canEdit)
        #expect(!layout.hide(card.id))
        #expect(!layout.move(card.id, to: .init(row: 2, column: 0), token: layout.token))
        #expect(!layout.place(WidgetGridItem.instanceID(bindingID: card.id, size: .large), size: .large))
        await #expect(throws: CancellationError.self) { try await client.pageRequest("page", binding: hidden) }
        #expect(requests == ["catalog"])
        client.invalidate()
        #expect(client.destinations("widget").isEmpty && layout.grid == nil)
    }

    @Test func layoutRevisionAloneRefreshesTheCatalogWithoutRotatingAnActivePageLease() async {
        let area = UUID()
        var calls = 0
        let client = ComponentClient(area: area) { _ in
            calls += 1
            return .object(["revision": .number(6), "widgetRevision": .number(calls == 1 ? 1 : 2), "installations": .array([])])
        }
        await client.refresh()
        let original = client.epoch
        await client.refresh()
        #expect(client.widgetRevision == 2 && client.epoch == original)
    }
}
