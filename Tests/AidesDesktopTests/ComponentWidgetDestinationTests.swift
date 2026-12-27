import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentWidgetDestinationTests {
    @MainActor private final class Snapshot {
        var widgets: [ComponentJSON] = []
        var unavailable: [ComponentJSON] = []
        var layoutRevision = 1
    }

    @Test func frozenWidgetRequiresItsOwnLiveGrantEvenWhenTheViewRemainsAvailable() async {
        let area = UUID()
        let connector = ComponentJSON.object([
            "id": .string("link"), "area": .string(area.uuidString), "kind": .string("connector"),
            "installation": .string("calendar"), "entry": .string("calendar"),
            "version": .number(1), "enabled": .bool(true)
        ])
        let view = connector.updating("kind", .string("view")).updating("id", .string("reader"))
            .updating("connector", connector["id"]).updating("connectorVersion", connector["version"])
        let source = view.updating("kind", .string("widget")).updating("id", .string("card"))
            .updating("entry", .string("week"))
        let snapshot = Snapshot()
        snapshot.widgets = [source]
        let client = ComponentClient(area: area) { request in
            #expect(request["action"] == .string("catalog"))
            return .object([
                "revision": .number(1), "widgetRevision": .number(Double(snapshot.layoutRevision)),
                "installations": .array([.object(["id": .string("calendar")])]),
                "bindings": .array([connector, view] + snapshot.widgets),
                "unavailablePages": .array(snapshot.unavailable)
            ])
        }
        await client.refresh()
        let epoch = client.epoch
        #expect(client.pageDestination("calendar", from: source) == view.fieldID)

        let moved = source.updating("widgetLayout", .object(["size": .string("large"), "order": .number(2)]))
        snapshot.widgets = [moved]
        snapshot.layoutRevision += 1
        await client.refresh(force: true)
        #expect(client.epoch == epoch)
        #expect(client.pageDestination("calendar", from: source) == view.fieldID)

        let hidden = source.updating("widgetLayout", .object(["hidden": .bool(true)]))
        snapshot.widgets = [hidden]
        snapshot.layoutRevision += 1
        await client.refresh(force: true)
        #expect(client.epoch == epoch)
        #expect(client.pageDestination("calendar", from: source) == nil)
        #expect(client.pageDestination("calendar", from: hidden) == nil)
        #expect(client.pageDestination("calendar", from: view) == view.fieldID)

        for widgets in [[source.updating("version", .number(2))], [source.updating("enabled", .bool(false))],
                        [source.updating("connectorVersion", .number(2))], [source, source], []] {
            snapshot.widgets = widgets
            await client.refresh(force: true)
            #expect(client.pages("view") == [view])
            #expect(client.pageDestination("calendar", from: source) == nil)
        }
        snapshot.widgets = [source]
        snapshot.unavailable = [.string(source.fieldID)]
        await client.refresh(force: true)
        #expect(client.pageDestination("calendar", from: source) == nil)
        snapshot.unavailable = []
        await client.refresh(force: true)
        #expect(client.pageDestination("calendar", from: source) == view.fieldID)
    }
}
