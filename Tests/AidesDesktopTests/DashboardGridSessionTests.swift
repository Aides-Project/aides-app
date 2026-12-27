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
}
