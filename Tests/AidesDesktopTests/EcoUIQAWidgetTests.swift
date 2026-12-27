#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

extension EcoUIQATests {
    /// Replay only the documented desktop catalog transport. A similarly named
    /// view on another connector, disabled destination, or hidden widget cannot
    /// inherit the user's selection.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_ECO_UIQA_WIDGETS"] != nil))
    func widgetRoutes() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["AIDES_ECO_UIQA_WIDGETS"]))
        func read(_ name: String) throws -> ComponentJSON {
            try ComponentJSONDocument.decode(Data(contentsOf: root.appending(path: name)), path: name)
        }
        func presentationVersion(_ page: ComponentJSON) throws -> ComponentJSON {
            let version = try #require(page["presentationVersion"]?.intValue)
            try #require(NativePresentation.supported.contains(version))
            return .number(Double(version))
        }
        let packages = try read("index.json").items("packages")
        var count = 0
        for package in packages {
            let base = package.fieldID + "/"
            let manifest = try read(base + "component.json")
            try #require(manifest.fieldID == package.fieldID)
            for entry in manifest.items("widgets") {
                let page = NativePresentation.livePage(try read(base + entry.text("entry")))
                let name = try #require(entry.strings("requires").first { $0.hasPrefix("connector:") })
                let key = String(name.dropFirst("connector:".count))
                let source = try #require(manifest.items("connectors").first { $0.fieldID == key })
                let definition = try read(base + source.text("entry"))
                let target = page.text("target")
                var presentations = ["widget." + entry.fieldID: try presentationVersion(page)]
                if !target.isEmpty {
                    let view = try #require(manifest.items("views").first { $0.fieldID == target })
                    try #require(view.strings("requires").contains(name))
                    let destination = try read(base + view.text("entry"))
                    presentations["view." + target] = try presentationVersion(destination)
                }
                let item = ComponentJSON.object(["id": .string(UUID().uuidString), "manifest": manifest,
                    "presentations": .object(presentations), "connectors": .object([key: definition])])
                let route = base + entry.fieldID
                try await checkWidgetRoute(page, entry: entry, item: item, key: key, definition: definition)
                count += 1
                print("UIQA widget", route, key, target.isEmpty ? "no destination" : target)
            }
        }
        try #require(count > 0)
    }

    private func checkWidgetRoute(_ page: ComponentJSON, entry: ComponentJSON, item: ComponentJSON,
                                  key: String, definition: ComponentJSON) async throws {
        let metric = ComponentCellMetric.resource(in: definition) != nil
        let operations = definition.items("operations")
        let execution = operations.first?["execution"]
        let pinned = operations.count == 1 && execution?.text("adapter") == "host" &&
            execution?.text("capability") == "file" && execution?.text("action") == "list" &&
            execution?["profile"]?.text("id") == "pinned"
        let isolated = metric || pinned || WeatherSetup.usesOpenMeteo(definition)
        let target = page.text("target")
        try #require(isolated == target.isEmpty)
        if isolated { try #require(page["target"] == nil) }
        for read in page.items("dataSources") {
            let op = try #require(operations.first { $0.fieldID == read.text("operation") })
            #expect(op.strings("availability").contains("widget"))
        }
        try checkWidgetActions(page, operations: operations)
        let area = UUID()
        let connector = ComponentJSON.string(UUID().uuidString)
        let binding = ComponentJSON.object(["id": connector, "kind": .string("connector"),
            "entry": .string(key), "area": .string(area.uuidString), "installation": try #require(item["id"]),
            "enabled": .bool(true), "version": .number(1)])
        let card = binding.updating("kind", .string("widget")).updating("entry", entry["id"])
            .updating("connector", connector).updating("connectorVersion", .number(1))
            .updating("id", .string(UUID().uuidString))
        let view = card.updating("kind", .string("view")).updating("entry", .string(target))
            .updating("id", .string(UUID().uuidString))
        let otherLink = binding.updating("id", .string(UUID().uuidString))
        let other = view.updating("connector", otherLink["id"]).updating("id", .string(UUID().uuidString))
        let mail = MailWidget(entry: entry, package: item)
        var catalog = ComponentJSON.object(["revision": .number(1), "installations": .array([item])])
        var active = binding
        if let mail {
            try #require(mail.accepts(page))
            let account = ComponentJSON.object(["id": .string(UUID().uuidString), "entry": .string(key),
                "installation": try #require(item["id"]), "declaration": .string(key), "name": .string("Fixture"),
                "method": .string(MailOAuthProvider(rawValue: key) == nil ? "appPassword" : "oauth"),
                "origin": try #require(definition.items("connections").first?["origin"]),
                "scopes": .array((["mail.list", "mail.sync"] + [mail.counter.scope].compactMap { $0 }).map(ComponentJSON.string))])
            active = binding.updating("connection", account["id"]).updating("operations",
                .array(["refresh", mail.counter.rawValue, "folders", "inbox"].map(ComponentJSON.string)))
            let rule = ComponentJSON.object(["binding": connector, "trigger": .string("schedule"),
                "network": .bool(true), "enabled": .bool(true), "operation": .string("refresh")])
            catalog = catalog.updating("connections", .array([account])).updating("rules", .array([rule]))
        }
        var reads = 0
        for state in RouteState.allCases {
            if state == .noMailGrant && mail == nil { continue }
            let current = state == .hidden ? card.updating("widgetLayout", .object(["hidden": .bool(true)])) : card
            let allowed = view.updating("enabled", .bool(state != .disabled))
            let rows = [current, active] + (isolated ? [] : [allowed, otherLink, other])
            let snapshot = catalog.updating("bindings", .array(rows))
            let canRead = state != .hidden && state != .noMailGrant
            let client = ComponentClient(area: area) { payload in
                switch payload["action"] {
                case .string("catalog"):
                    return state == .noMailGrant ? snapshot.updating("rules", .array([])) : snapshot
                case .string("page"):
                    #expect(canRead && payload["binding"] == card["id"])
                    reads += 1
                    return .object(["page": page])
                default:
                    Issue.record("Unexpected widget request")
                    throw ServerError.invalidResponse
                }
            }
            await client.refresh()
            #expect(client.usesCellMetric(current) == metric)
            if client.healthTilePackage(current) != nil || client.isMastoTile(current) {
                // These native panels may initiate a foreground read. Their package fallbacks cannot.
                try #require(page["dataSources"] == nil && page["refresh"] == nil && page.items("actions").isEmpty)
                let lines = page.items("layout")
                try #require(!lines.isEmpty && lines.allSatisfy { $0.text("type") == "text" })
            } else {
                try #require(!page.items("dataSources").isEmpty)
            }
            if canRead {
                let response = try await client.pageRequest("page", binding: card)
                #expect(response["page"] == page)
            } else {
                await #expect(throws: CancellationError.self) {
                    _ = try await client.pageRequest("page", binding: card)
                }
            }
            let destination = client.pageDestination(target, from: current)
            #expect(destination == (isolated || state != .visible ? nil : view.fieldID))
        }
        #expect(reads == 2)
    }

    private enum RouteState: CaseIterable { case visible, hidden, disabled, noMailGrant }

    /// The optional foreground title list is local and read-only. The replay
    /// validates its button and result without ever invoking the script.
    private func checkWidgetActions(_ page: ComponentJSON, operations: [ComponentJSON]) throws {
        let actions = page.items("actions")
        guard let action = actions.first else { return }
        try #require(actions.count == 1 && action["input"] == .object([:]))
        let op = try #require(operations.first { $0.fieldID == action.text("operation") })
        try #require(op.strings("effects") == ["read"] && op.strings("availability") == ["widget"])
        let execution = try #require(op["execution"])
        try #require(execution.text("adapter") == "javascript" && execution.strings("reads") == ["list"])
        let controls = page.items("layout").filter { $0["action"] == action["id"] }
        try #require(controls.map { $0.text("type") } == ["button", "result"])
        #expect(controls.last?.strings("fields") == ["time", "title"])
    }
}
#endif
