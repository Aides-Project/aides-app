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
        let packages = try read("index.json").items("packages")
        var count = 0
        for package in packages {
            let base = package.fieldID + "/"
            let manifest = try read(base + "component.json")
            for entry in manifest.items("widgets") {
                let page = try read(base + entry.text("entry"))
                let name = try #require(entry.strings("requires").first { $0.hasPrefix("connector:") })
                let key = String(name.dropFirst("connector:".count))
                let source = try #require(manifest.items("connectors").first { $0.fieldID == key })
                let definition = try read(base + source.text("entry"))
                let metric = ComponentCellMetric.resource(in: definition) != nil
                try #require(page.items("actions").isEmpty)
                // These package-level fallbacks are deliberately static. Only the
                // reviewed native panel can initiate a foreground read.
                let privateTiles = ["health/polar", "health/googlehealth", "mastodon/mastodon"]
                if privateTiles.contains(base + entry.fieldID) {
                    try #require(page["dataSources"] == nil && page["refresh"] == nil)
                    let lines = page.items("layout")
                    try #require(!lines.isEmpty && lines.allSatisfy { $0.text("type") == "text" })
                } else {
                    try #require(!page.items("dataSources").isEmpty)
                }
                for read in page.items("dataSources") {
                    let op = try #require(definition.items("operations").first { $0.fieldID == read.text("operation") })
                    #expect(op.strings("availability").contains("widget"))
                }
                let target = page.text("target")
                if metric {
                    #expect(target.isEmpty)
                } else {
                    let view = try #require(manifest.items("views").first { $0.fieldID == target })
                    try #require(view.strings("requires").contains(name))
                }
                let area = UUID()
                let install = ComponentJSON.string(UUID().uuidString)
                let connector = ComponentJSON.string(UUID().uuidString)
                let item = ComponentJSON.object(["id": install, "manifest": manifest,
                                                 "connectors": .object([key: definition])])
                let binding = ComponentJSON.object(["id": connector, "kind": .string("connector"),
                    "entry": .string(key), "area": .string(area.uuidString), "installation": install,
                    "enabled": .bool(true), "version": .number(1)])
                let card = binding.updating("kind", .string("widget")).updating("entry", entry["id"])
                    .updating("connector", connector).updating("connectorVersion", .number(1))
                    .updating("id", .string(UUID().uuidString))
                let view = card.updating("kind", .string("view")).updating("entry", .string(target))
                    .updating("id", .string(UUID().uuidString))
                let other = view.updating("connector", .string(UUID().uuidString))
                    .updating("id", .string(UUID().uuidString))
                var reads = 0
                for hidden in [false, true] {
                    let current = hidden ? card.updating("widgetLayout", .object(["hidden": .bool(true)])) : card
                    let allowed = view.updating("enabled", .bool(!hidden))
                    let rows = [current, binding] + (metric ? [] : [allowed, other])
                    let client = ComponentClient(area: area) { payload in
                        switch payload["action"] {
                        case .string("catalog"):
                            return .object(["revision": .number(1), "bindings": .array(rows), "installations": .array([item])])
                        case .string("page"):
                            #expect(!hidden && payload["binding"] == card["id"])
                            reads += 1
                            return .object(["page": page])
                        default:
                            Issue.record("Unexpected widget request")
                            throw ServerError.invalidResponse
                        }
                    }
                    await client.refresh()
                    #expect(client.usesCellMetric(current) == metric)
                    if hidden {
                        await #expect(throws: CancellationError.self) {
                            _ = try await client.pageRequest("page", binding: card)
                        }
                    } else {
                        let response = try await client.pageRequest("page", binding: card)
                        #expect(response["page"] == page)
                    }
                    let destination = client.pageDestination(target, from: current)
                    #expect(destination == (metric || hidden ? nil : view.fieldID))
                }
                #expect(reads == 1)
                count += 1
                print("UIQA widget", base + entry.fieldID, key, metric ? "isolated metric" : target)
            }
        }
        try #require(count > 0)
    }
}
#endif
