import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ArtWidgetTests {
    private func json(_ text: String) throws -> ComponentJSON {
        try JSONDecoder().decode(ComponentJSON.self, from: Data(text.utf8))
    }

    @Test func rotationUsesOnlyCurrentRowsAndRespectsMotionPreferences() throws {
        let rows = try [json(#"{"title":"Print","objectID":"1"}"#), json(#"{"title":"Print","objectID":"2"}"#)]
        var rotation = ArtRotation()
        #expect(rotation.visible([]).isEmpty)
        #expect(rotation.visible(rows) == [rows[0]])
        rotation.advance(count: rows.count, backward: true)
        #expect(rotation.visible(rows) == [rows[1]])
        #expect(rotation.visible([rows[0]]) == [rows[0]])
        #expect(rotation.visible([]).isEmpty)
        rotation.advance(count: rows.count)
        #expect(rotation.visible(rows) == [rows[0]])
        func runs(count: Int = 2, active: Bool = true, voiceOver: Bool = false, reduced: Bool = false) -> Bool {
            rotation.advances(count: count, active: active, voiceOver: voiceOver, reduceMotion: reduced)
        }
        #expect(runs())
        #expect(!runs(count: 0))
        #expect(!runs(count: 1))
        #expect(!runs(active: false))
        #expect(!runs(voiceOver: true))
        #expect(!runs(reduced: true))
        rotation.paused = true
        #expect(!runs())
        rotation.advance(count: rows.count)
        #expect(rotation.visible(rows) == [rows[1]])
        rotation.paused = false
        rotation.list = true
        #expect(!runs())
        #expect(rotation.visible(rows) == rows)
        #expect(rotation.visible([]).isEmpty)
    }

    @Test func rejectsAutomaticReadsRemoteOperationsAndActions() throws {
        let page = try json(#"""
        {"target":"met","actions":[],"dataSources":[{"id":"saved","operation":"saved",
        "input":{"limit":20,"offset":0,"sort":"fetched","descending":true}}],
        "layout":[{"type":"text"},{"type":"list","source":"saved",
        "fields":["title","objectID","fetched","revision","permalink","citation"]}]}
        """#)
        #expect(ArtWidget.accepts(page))
        let request = try #require(page.items("dataSources").first)
        let remote = request.updating("operation", .string("object"))
        for bad in [page.updating("refresh", .number(60)), page.updating("actions", .array([remote])),
                    page.updating("dataSources", .array([request, remote])),
                    page.updating("dataSources", .array([remote])),
                    page.updating("dataSources", .array([request.updating("input", .object([:]))]))] {
            #expect(!ArtWidget.accepts(bad))
        }
    }

    @Test func deniedAndMixedSourceSnapshotsCannotRepopulateTheWidget() throws {
        let saved = try json(#"{"revision":4,"items":[{"source":"met","objectID":"123"}]}"#)
        let record = try #require(saved.items("items").first)
        #expect(ArtWidget.acceptsSnapshot(saved))
        #expect(ArtWidget.acceptsSnapshot(saved.updating("items", .array([]))))
        #expect(!ArtWidget.acceptsSnapshot(saved.updating("status", .string("restricted"))))
        #expect(!ArtWidget.acceptsSnapshot(saved.updating("items", .array([record, record.updating("source", .string("other"))]))))
        #expect(!ArtWidget.acceptsSnapshot(saved.updating("items", .array(Array(repeating: record, count: 21)))))
    }

    @Test func dashboardGrantRecheckedWithoutPolling() async throws {
        let area = UUID()
        let widget = try json(#"""
        {"id":"widget","kind":"widget","entry":"met","installation":"install","enabled":true,
         "version":1,"connector":"local","connectorVersion":2}
        """#).updating("area", .string(area.uuidString))
        let connector = try json(#"""
        {"id":"local","kind":"connector","entry":"met","installation":"install","enabled":true,
         "version":2,"operations":["saved","object"],"dataPurposes":["display"]}
        """#).updating("area", .string(area.uuidString))
        let package = try json(#"""
        {"id":"install","manifest":{"id":"art","widgets":[{"id":"met","requires":["connector:met"]}]},
         "connectors":{"met":{"operations":[{"id":"saved","effects":["read"],"availability":["view","widget"],
         "execution":{"adapter":"storage","action":"list","slot":"met","collection":"bookmarks"}}]}}}
        """#)
        var catalog = ComponentJSON.null
        var requests = [String]()
        let client = ComponentClient(area: area) { fields in
            requests.append(fields["action"]?.stringValue ?? "")
            return catalog
        }
        func load(_ card: ComponentJSON, _ source: ComponentJSON, enabled: Bool = true) async {
            catalog = .object(["revision": .number(1), "areaEnabled": .bool(enabled),
                               "bindings": .array([card, source]), "installations": .array([package])])
            await client.refresh(force: true)
            requests.removeAll()
        }
        func allowed(online: Bool = true, visible: Bool = true) -> Bool {
            client.canShowArtWidget(widget, online: online, visible: visible)
        }
        await load(widget, connector)
        #expect(allowed())
        #expect(!allowed(online: false))
        #expect(!allowed(visible: false))
        var rotation = ArtRotation()
        for _ in 0..<40 where allowed() { rotation.advance(count: 3) }
        #expect(rotation.index == 1)
        #expect(requests.isEmpty)
        for revoked in [connector.updating("enabled", .bool(false)), connector.updating("version", .number(3)),
                        connector.updating("dataPurposes", .array([])), connector.updating("resourcePurposes", .object([:])),
                        connector.updating("operations", .array([.string("object")])),
                        connector.updating("expires", .number(1))] {
            await load(widget, revoked)
            #expect(!allowed())
        }
        await load(widget.updating("widgetLayout", .object(["hidden": .bool(true)])), connector)
        #expect(!allowed())
        await load(widget, connector, enabled: false)
        #expect(!allowed())
        await load(widget, connector)
        #expect(allowed())
        client.invalidate()
        #expect(!allowed())
    }

    @Test func rotationControlsHaveChineseLabels() {
        for key in ["Previous saved work", "Next saved work", "Saved work [[1]] of [[2]]",
                    "Pause artwork rotation", "Resume artwork rotation", "Show one saved work",
                    "Show saved works as a list"] {
            #expect(L10n.lookup(key, language: .english) == key)
            #expect(L10n.lookup(key, language: .simplifiedChinese) != key)
        }
    }
}
