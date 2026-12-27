import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentGalleryTargetTests {
    @Test func browsingRequiresTheSameAreaMemberButNoActiveWidgetOrLayout() async throws {
        let area = UUID(), workspace = UUID()
        let definition = ComponentJSON.object(["id": .string("agenda")])
        let item = ComponentJSON.object([
            "id": .string(UUID().uuidString), "generation": .string(UUID().uuidString),
            "memberAreas": .array([.string(area.uuidString)]),
            "manifest": .object(["widgets": .array([definition])])
        ])
        let setup = try #require(ComponentSetupTarget(item, device: UUID(), reset: 0))
        #expect(ComponentGalleryTarget.offersWidgets(item))
        #expect(!ComponentGalleryTarget.offersWidgets(item.updating("manifest", .object(["views": .array([definition])]))))

        var package = item
        let client = ComponentClient(area: area) { _ in
            .object(["workspaceID": .string(workspace.uuidString), "memberships": .bool(true),
                     "areaEnabled": .bool(true), "revision": .number(7), "installations": .array([package])])
        }
        await client.refresh()
        let gallery = try #require(ComponentGalleryTarget(client: client, installation: setup, workspace: workspace))
        #expect(gallery.matches(client: client, area: area, workspace: workspace))
        #expect(!gallery.matches(client: client, area: UUID(), workspace: workspace))
        #expect(!gallery.matches(client: client, area: area, workspace: UUID()))
        let other = ComponentClient(area: area) { _ in .object([:]) }
        #expect(!gallery.matches(client: other, area: area, workspace: workspace))

        for replacement in [item.updating("generation", .string(UUID().uuidString)),
                            item.updating("memberAreas", .array([])),
                            item.updating("manifest", .object([:]))] {
            package = replacement
            await client.refresh(force: true)
            #expect(!gallery.matches(client: client, area: area, workspace: workspace))
            #expect(ComponentGalleryTarget(client: client, installation: setup, workspace: workspace) == nil)
        }
    }
}
