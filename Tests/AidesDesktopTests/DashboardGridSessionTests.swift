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
        let id = UUID().uuidString
        let page: ComponentJSON = .object([
            "id": .string(id), "version": .number(1), "area": .string(area.uuidString), "name": .string("Today"),
            "kind": .string("widget"), "enabled": .bool(true), "configuredEnabled": .bool(true),
            "installation": .string(packageID)
        ])
        let row: ComponentJSON = .object([
            "id": .string(id), "version": .number(1), "generation": .string(generation), "name": .string(""),
            "size": .string("medium"), "hidden": .bool(false), "placeholder": .bool(false)
        ])
        func load(_ item: ComponentJSON, _ binding: ComponentJSON) async -> ComponentClient {
            let snapshot = ComponentJSON.object([
                "workspaceID": .string(workspace.uuidString), "revision": .number(7), "memberships": .bool(true),
                "areaEnabled": .bool(true), "componentsAlwaysOn": .number(1), "widgetRevision": .number(4),
                "bindings": .array([binding]), "installations": .array([package]),
                "widgetGrid": .object(["version": .number(2), "areaRevision": .number(4), "items": .array([item])])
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
        #expect(hidden.widgetLayout.place(id, size: .small))
        #expect(DashboardGridCards(hidden).content(id) == .placing)
        #expect(!DashboardGridCards(hidden).canMove(id))
        hidden.invalidate()
        #expect(DashboardGridCards(hidden).content(id) == .unavailable)
    }
}
