import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct CellMetricPickerTests {
    @Test func handoffContainsSelectionOnlyOnHost() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try LocalImport.makeDirectory(root)
        let url = root.appending(path: "Private.xlsx")
        try Data("workbook".utf8).write(to:url)
        let area = UUID(), binding = UUID()
        let draft = ComponentJSON.object(["area":.string(area.uuidString), "id":.string(binding.uuidString),
            "entry":.string("summary"), "installation":.string(UUID().uuidString), "resources":.array([.string("selected")])])
        var choices = ComponentFileChoices()
        #expect(choices.metric == nil && !choices.changed)
        choices.pins["source"] = try ComponentFilePin.choose(url, directory:false)
        choices.actions = ["metric"]
        #expect(throws:(any Error).self) { try choices.stage(draft, in:root) }
        choices.metricSheet = "Quarterly"
        choices.metricCell = "A3"
        let (wire, files) = try choices.stage(draft, in:root)
        let file = try #require(files.first)
        #expect(wire == draft.updating("fileTokens",.object(["source":.string(file.deletingPathExtension().lastPathComponent)])))
        let grant = try JSONDecoder().decode(ComponentFileGrant.self, from:Data(contentsOf:file))
        #expect(grant.metric == ComponentCellMetric(sheet:"Quarterly", cell:"A3"))
        #expect(grant.binding == binding && grant.area == area && grant.actions == ["metric"])
        #expect(grant.pin.name == "Private.xlsx")
    }

    @Test func foregroundValidityRequiresLiveWidgetAndPositiveHostReply() async throws {
        let area = UUID()
        let definition = try JSONDecoder().decode(ComponentJSON.self, from: Data(#"""
        {"resources":[{"id":"selected","type":"directory"}],"operations":[{
          "id":"check","availability":["widget"],"effects":["read"],"resources":["selected"],
          "execution":{"adapter":"host","capability":"format","version":1,"action":"inspect","profile":{"id":"xlsx"}},
          "input":{"properties":{"params":{"properties":{"metric":{"type":"boolean","enum":[true]}}}}}
        }]}
        """#.utf8))
        let package = ComponentJSON.object(["id":.string("demo"), "connectors":.object(["summary":definition])])
        let connector = ComponentJSON.object(["area":.string(area.uuidString), "id":.string("numbers"),
            "entry":.string("summary"), "installation":.string("demo"), "kind":.string("connector"),
            "enabled":.bool(true), "version":.number(3)])
        let widget = ComponentJSON.object(["area":.string(area.uuidString), "id":.string("card"),
            "entry":.string("daily"), "installation":.string("demo"), "kind":.string("widget"), "version":.number(1),
            "connector":.string("numbers"), "connectorVersion":.number(3), "enabled":.bool(true)])
        var shown = widget
        var requests = [ComponentClient.Payload]()
        let client = ComponentClient(area:area) { payload in
            if payload["action"] == .string("catalog") {
                return .object(["revision":.number(1), "installations":.array([package]), "bindings":.array([connector,shown])])
            }
            requests.append(payload)
            return requests.count == 1 ? .object(["current":.bool(true)]) : .object([:])
        }
        await client.refresh()
        #expect(client.usesCellMetric(widget) && !client.usesCellMetric(connector))
        try await client.checkCellMetric(widget)
        #expect(requests.first?["action"] == .string("page") && requests.first?["checkMetric"] == .bool(true))
        #expect(requests.first?["input"] == nil && requests.first?["operation"] == nil)
        await #expect(throws:(any Error).self) { try await client.checkCellMetric(widget) }
        shown = widget.updating("widgetLayout",.object(["hidden":.bool(true)]))
        await client.refresh(force:true)
        await #expect(throws:CancellationError.self) { try await client.checkCellMetric(widget) }
        #expect(requests.count == 2)
    }
}
