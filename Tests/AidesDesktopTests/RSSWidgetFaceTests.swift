import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct RSSWidgetFaceTests {
    typealias JSON = ComponentJSON
    private let source = "https://bulletin.test/feed.xml"
    private let first = String(repeating: "a", count: 64)

    private func reader(widget: Bool = true, marks: Bool = true) async throws -> RSSReader {
        let area = UUID()
        let reads = widget ? ["cached", "marks"] : ["cached", "marks", "feeds"]
        let actions = widget ? [] : ["timeline", "article", "save-feed", "save-mark", "delete-feed", "delete-mark"]
        func references(_ names: [String]) -> JSON {
            .array(names.map { .object(["id": .string($0), "operation": .string($0)]) })
        }
        let page = try ComponentPage(.object([
            "title": .string("Feed"), "dataSources": references(reads), "actions": references(actions),
            "layout": .array([.object(["type": .string("text"), "text": .string("Feed")])])
        ]))
        let operations = (reads + actions).map { name -> JSON in
            let remote = ["cached", "timeline", "article"].contains(name)
            let mode = reads.contains(name) ? "list" : name.hasPrefix("save") ? "commit" : "delete"
            let effects = remote ? ["read", "outbound"] : mode == "list" ? ["read"] : mode == "commit" ? ["create", "update"] : ["delete"]
            let execution: JSON = remote
                ? .object(["adapter": .string("host"), "version": .number(1), "capability": .string("service"),
                           "action": .string("read"), "profile": .object(["id": .string("rss")])])
                : .object(["adapter": .string("storage"), "slot": .string("reading"), "action": .string(mode),
                           "collection": .string(name.contains("mark") ? "marks" : "feeds")])
            let preview = JSON.object(["properties": .object(["contentPreview": .object(["type": .string("object")])])])
            return .object(["id": .string(name), "effects": .array(effects.map(JSON.string)), "execution": execution,
                            "availability": .array([.string("widget"), .string("view")]), "output": name == "article" ? preview : .null])
        }
        let definition = JSON.object(["operations": .array(operations)])
        let connector = JSON.object([
            "id": .string("link"), "kind": .string("connector"), "area": .string(area.uuidString),
            "installation": .string("installed"), "entry": .string("feed"), "enabled": .bool(true),
            "version": .number(1), "resources": .array([.string(source)]),
            "operations": .array(marks ? [.string("cached"), .string("marks")] : [.string("cached")]),
            "slots": .object(["reading": .object(["permissions": .array([.string("read")])])])
        ])
        let binding = JSON.object([
            "id": .string("panel"), "kind": .string(widget ? "widget" : "view"), "area": .string(area.uuidString),
            "entry": .string(widget ? "unread" : "reader"), "installation": .string("installed"), "enabled": .bool(true),
            "connector": .string("link"), "connectorVersion": .number(1), "version": .number(1)
        ])
        let installed = JSON.object(["id": .string("installed"), "connectors": .object(["feed": definition])])
        let client = ComponentClient(area: area) { request in
            #expect(request["action"] == .string("catalog"))
            return .object(["revision": .number(1), "bindings": .array([connector, binding]), "installations": .array([installed])])
        }
        await client.refresh()
        return try RSSReader(client: client, binding: binding, page: page)
    }

    private func snapshot(_ reader: RSSReader, status: String = "ok", stale: Bool = false) throws -> RSSSnapshot {
        let articles: [JSON] = (0..<5).map { index in
            .object(["id": .string(String(repeating: String("abcde".dropFirst(index).prefix(1)), count: 64)),
                     "version": .string(first), "title": .string("Test article \(index)"),
                     "date": .string("2026-12-15T08:30:00Z"), "link": .string("https://private.test/do-not-display")])
        }
        var snapshot = try RSSSnapshot(reader: reader, cache: .object([
            "source": .string(source), "items": .array(status == "empty" ? [] : articles), "status": .string(status),
            "stale": .bool(stale), "asOf": .string("2026-12-15T09:30:00Z")
        ]))
        if reader.allowed.contains("marks"), !snapshot.rows.isEmpty {
            let read = JSON.object(["id": .string(first), "source": .string(source), "version": .number(1),
                                    "read": .bool(true), "favorite": .bool(false)])
            try snapshot.merge(.object(["items": .array([read]), "total": .number(1), "revision": .number(1),
                                        "partial": .bool(false)]), collection: "marks")
        }
        return snapshot
    }

    @Test func liveFacesRespectLimitsDenialAndReadState() async throws {
        let widget = try await reader()
        let other = try await reader(widget: false)
        let noMarks = try await reader(marks: false)
        for lang in ["en", "zh-Hans"] {
            let copy = ComponentCopy(tables: [lang: .object([:])], preferences: [lang])
            for size in WidgetGridSize.allCases {
                func face(_ value: RSSSnapshot, result: JSON? = nil) -> WidgetFaceModel {
                    RSSWidgetFace.model(title: "Research", size: size, presentation: nil, copy: copy, snapshot: value, result: result)
                }
                let normal = try face(snapshot(widget))
                #expect(normal.state == .normal)
                #expect(normal.rows.count == WidgetPresentation.rowLimit(for: size))
                #expect(normal.rows.first?.value == "4/5")
                #expect(normal.accessibilityLabel.contains("bulletin.test"))
                #expect(normal.accessibilityLabel.contains("UTC"))
                #expect(!normal.accessibilityLabel.contains("private.test"))
                if size != .small {
                    #expect(normal.rows[1].value == (lang == "en" ? "Read" : "已读"))
                    #expect(normal.rows[2].value == (lang == "en" ? "Unread" : "未读"))
                }
                let empty = try face(snapshot(widget, status: "empty"))
                let failed = try face(snapshot(widget, status: "unavailable"))
                let denied = try face(snapshot(other))
                #expect([empty.state, failed.state, denied.state] == [.empty, .error, .denied])
                for model in [empty, failed, denied] {
                    #expect(model.rows.isEmpty)
                    #expect(!model.accessibilityLabel.contains("Test article"))
                }
                #expect(!denied.accessibilityLabel.contains("bulletin.test"))
                let missing = try face(snapshot(noMarks))
                #expect(missing.rows.allSatisfy { $0.value == "—" })
                let stale = try face(snapshot(widget, stale: true))
                #expect(stale.state == .normal && stale.message != nil)
                let issue = JSON.object(["source": .string(source), "status": .string("rateLimited")])
                #expect(try face(snapshot(widget), result: issue).message != nil)
                #expect(try face(snapshot(widget), result: issue.updating("source", .string("elsewhere"))).message == nil)
            }
        }
    }
}
