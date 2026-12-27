import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentActivationReceiptImpactTests {
    typealias JSON = ComponentJSON
    let area = UUID()
    let item = JSON.object(["id": .string(UUID().uuidString)])
    let pageID = UUID().uuidString
    let sourceID = UUID().uuidString
    var source: JSON {
        .object(["id": .string(sourceID), "kind": .string("connector"), "entry": .string("calendar"),
                 "version": .number(3), "area": .string(area.uuidString), "installation": .string(item.fieldID),
                 "enabled": .bool(true)])
    }
    var page: JSON {
        source.updating("kind", .string("view")).updating("id", .string(pageID)).updating("version", .number(7))
            .updating("connector", .string(sourceID)).updating("connectorVersion", .number(3))
            .updating("name", .string("Planner"))
    }
    var unknown: JSON {
        .object(["binding": .string(pageID), "version": .number(7), "status": .string("unknown"),
                 "area": .string(area.uuidString), "summary": .string("do-not-display")])
    }

    @Test func previewAndDirectEditsOnlyWarnForCurrentUnconfirmedResults() async {
        let client = ComponentClient(area: area) { fields in
            #expect(fields["action"] == .string("catalog"))
            return .object(["revision": .number(1), "installations": .array([item]), "bindings": .array([source, page])])
        }
        await client.refresh()
        let row = source.updating("binding", source["id"]).updating("status", .string("ready"))
        let old = row.updating("unchanged", .bool(true))
        let off = row.updating("shouldDisable", .bool(true)).updating("status", .string("unavailable"))
        for change in [row, off] {
            let preview = ComponentActivationReceiptImpact.notice(preview: [change], item: item, client: client, pending: [unknown])
            #expect(preview?.contains("Planner") == true)
            #expect(preview?.contains("do-not-display") == false)
            for binding in [source, page] {
                let direct = ComponentActivationReceiptImpact.notice(binding: binding, item: item, client: client, pending: [unknown])
                #expect(preview == direct)
            }
        }
        #expect(ComponentActivationReceiptImpact.notice(preview: [old], item: item, client: client, pending: [unknown]) == nil)
        #expect(ComponentActivationReceiptImpact.notice(preview: [row], item: item, client: client, pending: nil) == nil)
        let unrelated = [unknown.updating("modelRunning", .bool(true)), unknown.updating("status", .string("waiting")),
                         unknown.updating("version", .number(8)), unknown.updating("area", .string(UUID().uuidString)),
                         unknown.updating("project", .string(UUID().uuidString)), unknown.updating("binding", .string(sourceID))]
        #expect(ComponentActivationReceiptImpact.notice(preview: [row], item: item, client: client, pending: unrelated) == nil)
    }

    @Test func widgetMustStillPointAtTheCorrectSourceVersion() {
        let change = source.updating("binding", source["id"])
        let widget = page.updating("kind", .string("widget"))
        func affected(_ candidate: JSON) -> [JSON] {
            ComponentActivationReceiptImpact.affected(changes: [change], item: item, area: area,
                bindings: [source, candidate], pending: [unknown])
        }
        #expect(affected(widget) == [widget])
        for other in [widget.updating("connector", .string(UUID().uuidString)), widget.updating("connectorVersion", .number(4)),
                      widget.updating("installation", .string(UUID().uuidString)), widget.updating("enabled", .bool(false)),
                      widget.updating("projects", .array([.string(UUID().uuidString)]))] {
            #expect(affected(other).isEmpty)
        }
    }
}
