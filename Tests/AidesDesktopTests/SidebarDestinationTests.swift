import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct SidebarDestinationTests {
    private final class Fixture {
        let area = UUID(), workspace = UUID()
        var generation = UUID()
        var member = true
        var paused = false
        var revision = 1

        func catalog() -> ComponentJSON {
            let views = ["12345678-A", "12345678-B"].map { id in
                ComponentJSON.object(["id": .string(id), "area": .string(area.uuidString),
                    "name": .string("Today's meetings"), "installation": .string(id),
                    "kind": .string("view"), "enabled": .bool(true)])
            }
            let packages = views.map { view in
                ComponentJSON.object(["id": .string(view.fieldID), "generation": .string(generation.uuidString),
                    "manifest": .object(["name": .string("Meetings")]),
                    "pausedComponentAreas": .array(paused ? [.string(area.uuidString)] : []),
                    "memberAreas": .array(member ? [.string(area.uuidString)] : [])])
            }
            return .object(["revision": .number(Double(revision)), "workspaceID": .string(workspace.uuidString),
                            "memberships": .bool(true), "areaEnabled": .bool(true), "componentPause": .number(1),
                            "installations": .array(packages), "bindings": .array(views)])
        }
    }

    @Test func pausedPagesDisappearEvenWithStaleEnabledFlags() async throws {
        let host = Fixture()
        let client = ComponentClient(area: host.area) { request in
            #expect(request["action"] == .string("catalog"))
            return host.catalog()
        }
        await client.refresh()
        let page = try #require(client.destinations().first)
        let binding = try #require(client.bindings.first)
        host.paused = true
        await client.refresh(force: true)
        #expect(client.destinations().isEmpty)
        #expect(client.pagePresentation(binding).needsReview)
        #expect(!page.matches(client, in: host.area))
        #expect(client.members.count == 2)
        host.paused = false
        await client.refresh(force: true)
        #expect(client.destinations().count == 2)
    }

    @Test func duplicateTitlesDoNotSelectByDisplayNameOrShortCode() async throws {
        let host = Fixture()
        let client = ComponentClient(area: host.area) { request in
            #expect(request["action"] == .string("catalog"))
            return host.catalog()
        }
        await client.refresh()
        let pages = client.destinations()
        #expect(pages.count == 2 && Set(pages.map(\.name)).count == 2)
        #expect(pages.allSatisfy { !$0.name.contains(" · ") && $0.title == "Today's meetings" })
        for page in pages {
            #expect(page.matches(client, in: host.area))
            #expect(!page.matches(client, in: UUID()))
            let target = try #require(page.installation)
            #expect(target.id == page.id && target.generation == host.generation.uuidString && !target.adding)
            #expect(ContextPage.entry(project: nil, initialComponents: false, installation: target) == .installation(target))
        }
        host.generation = UUID()
        await client.refresh(force: true)
        #expect(pages.allSatisfy { !$0.matches(client, in: host.area) })
        let refreshed = try #require(client.destinations().first)
        host.member = false
        await client.refresh(force: true)
        #expect(!refreshed.matches(client, in: host.area))
        #expect(client.destinations().allSatisfy { $0.installation == nil })
        host.member = true
        host.revision += 1
        await client.refresh(force: true)
        #expect(!refreshed.matches(client, in: host.area))
    }
}
