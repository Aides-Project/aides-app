import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct WidgetLayoutEditorTests {
    @Test func lostLayoutReplyDoesNotReplayChangesOrDiscardTheDraft() async throws {
        let area = UUID()
        var writes = 0
        let client = ComponentClient(area: area) { payload in
            if payload["action"] == .string("widgetLayout") {
                writes += 1
                throw URLError(.networkConnectionLost)
            }
            let layout = ComponentJSON.object(["name": .string(writes == 0 ? "" : "Saved"),
                                               "hidden": .bool(false), "size": .string("large")])
            let item = ComponentJSON.object([
                "kind": .string("widget"), "id": .string("card"), "version": .number(1),
                "area": .string(area.uuidString), "enabled": .bool(true), "widgetLayout": layout
            ])
            return .object(["revision": .number(7), "widgetRevision": .number(Double(writes)),
                            "bindings": .array([item]), "installations": .array([])])
        }
        await client.refresh()
        var draft = try #require(WidgetLayoutDraft(client))
        draft.rows[0].name = "Saved"
        await #expect(throws: URLError.self) { try await draft.save(to: client) }
        #expect(draft.changed && !draft.current(in: client))
        let recovered = try #require(draft.reviewingChanges(in: client))
        #expect(!recovered.changed && recovered.rows.first?.name == "Saved")
        await #expect(throws: ServerError.self) { try await draft.save(to: client) }
        #expect(writes == 1)
    }

    @Test func placementIsExplicitAndLayoutConflictsCanBeReviewedBeforeSaving() async throws {
        let area = UUID(), workspace = UUID()
        var generation = UUID()
        var revision = 1
        var requests = [String]()
        func item(_ id: String, _ order: Int, hidden: Bool) -> ComponentJSON {
            .object(["id": .string(id), "name": .string("日历"), "installation": .string("source"),
                     "area": .string(area.uuidString), "kind": .string("widget"), "order": .number(Double(order)),
                     "size": .string("large"), "enabled": .bool(true), "version": .number(1),
                     "widgetLayout": hidden ? .object(["hidden": .bool(true)]) : .null])
        }
        let first = item("first", 0, hidden: false)
        let next = item("next", 1, hidden: true)
        let other = item("other", 2, hidden: false)
        var items = [other, first, next, item("last", 3, hidden: true)]
        func catalog() -> ComponentJSON {
            .object(["revision": .number(1), "workspaceID": .string(workspace.uuidString),
                     "widgetRevision": .number(Double(revision)), "bindings": .array(items),
                     "installations": .array([.object(["id": .string("source"), "generation": .string(generation.uuidString)])])])
        }
        let client = ComponentClient(area: area) { payload in
            requests.append(payload["action"]?.stringValue ?? "")
            if payload["action"] == .string("widgetLayout") {
                let rows = try #require(payload["items"]?.arrayValue)
                let added = try #require(rows.first { $0.fieldID == "next" })
                #expect(added["hidden"] == .bool(false))
                #expect(added["name"] == .string("我的日历"))
                #expect(added["size"] == .string("small"))
                #expect(rows.first { $0.fieldID == "last" }?["hidden"] == .bool(true))
                revision += 1
                return .object([:])
            }
            return catalog()
        }
        await client.refresh()
        var draft = try #require(WidgetLayoutDraft(client))
        #expect(draft.placed.map(\.id) == ["first", "other"])
        #expect(draft.available.map(\.id) == ["next", "last"])
        #expect(draft.placed.first?.size == "large")
        await #expect(throws: CancellationError.self) { try await client.pageRequest("page", binding: next) }
        #expect(requests == ["catalog"])
        draft.movePlaced("other", by: -1)
        draft.place("next")
        draft.place("next")
        #expect(draft.placed.map(\.id) == ["other", "first", "next"])
        #expect(draft.available.map(\.id) == ["last"])
        draft.rows[draft.rows.count - 1].name = "我的日历"
        let otherSession = ComponentClient(area: area) { _ in catalog() }
        await otherSession.refresh()
        #expect(draft.reviewingChanges(in: otherSession) == nil)
        await #expect(throws: ServerError.self) { try await draft.save(to: otherSession) }

        items[2] = next.updating("widgetLayout", .object(["size": .string("small"), "hidden": .bool(true)]))
        revision += 1
        await client.refresh(force: true)
        await #expect(throws: ServerError.self) { try await draft.save(to: client) }
        let reviewed = try #require(draft.reviewingChanges(in: client))
        #expect(reviewed.placed.map(\.id) == ["other", "first", "next"])
        #expect(reviewed.placed.last?.size == "small")
        #expect(requests == ["catalog", "catalog"])
        try await reviewed.save(to: client)
        #expect(requests.filter { $0 == "widgetLayout" }.count == 1)
        generation = UUID()
        await client.refresh(force: true)
        #expect(draft.reviewingChanges(in: client) == nil)
        items.removeAll { $0.fieldID == "next" }
        await client.refresh(force: true)
        #expect(draft.reviewingChanges(in: client) == nil)
    }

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
