import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct WidgetLayoutEditorTests {
    @Test func editScopeIsPresentationOnlyAndDiscardedOnConflict() async throws {
        let area = UUID()
        func item(_ id: String) -> ComponentJSON {
            .object(["id": .string(id), "name": .string("Spending"), "installation": .string("local"),
                     "area": .string(area.uuidString), "kind": .string("widget"),
                     "enabled": .bool(true), "version": .number(6), "projects": .array([])])
        }
        let allowed = [item("desk"), item("travel")]
        let unavailable = [item("project").updating("projects", .array([.string("scoped")])),
                           item("disabled").updating("enabled", .bool(false)),
                           item("stale").updating("connector", .string("not-authorized")),
                           item("other").updating("area", .string(UUID().uuidString))]
        var requests = [ComponentClient.Payload]()
        var widgetRevision: Double = 2
        let client = ComponentClient(area: area) { payload in
            if payload["action"] == .string("widgetLayout") {
                requests.append(payload)
                widgetRevision += 1
                return .object([:])
            }
            return .object(["revision": .number(1), "widgetRevision": .number(widgetRevision),
                            "installations": .array([]), "bindings": .array(allowed + unavailable)])
        }
        await client.refresh()
        #expect(Set(client.destinations("widget").map(\.name)).count == 2)
        var draft = try #require(WidgetLayoutDraft(client))
        #expect(draft.rows.map(\.id) == ["desk", "travel"])
        draft.move("travel", to: 0)
        draft.rows[0].name = "Corporate"
        draft.rows[1].hidden = true
        draft.rows[0].size = "large"
        try await draft.save(to: client)
        let sent = try #require(requests.first)
        #expect(sent["area"] == .string(area.uuidString))
        #expect(sent["widgetRevision"] == .number(2) && sent["revision"] == .number(1))
        let items = try #require(sent["items"]?.arrayValue)
        #expect(items.map(\.fieldID) == ["travel", "desk"])
        #expect(items[0]["name"] == .string("Corporate") && items[0]["size"] == .string("large"))
        #expect(items[1]["hidden"] == .bool(true))
        for item in items {
            let fields = try #require(item.objectValue)
            #expect(Set(fields.keys) == ["id", "size", "name", "hidden", "version"])
        }
        await #expect(throws: (any Error).self) { try await draft.save(to: client) }
        #expect(requests.count == 1)
        client.invalidate()
        #expect(client.destinations("widget").isEmpty)
        #expect(WidgetLayoutDraft(client) == nil)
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
