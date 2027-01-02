import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct WorkbookMetricTests {
    private let metric = ComponentCellMetric(sheet: "交易", cell: "A3")

    @Test func singleAddressAndExactSheetOnly() {
        for cell in ["A1", "Z9", "AA10", "XFD1048576"] {
            #expect(ComponentCellMetric(sheet: "Q1 支出", cell: cell).isValid)
        }
        for cell in ["", "A", "A0", "A01", "$A$3", "A3:A3", "A1,B1", "a3", "XFE1", "A1048577", "B3\n"] {
            #expect(!ComponentCellMetric(sheet: "Q1", cell: cell).isValid)
        }
        for sheet in ["", " ", "Q:Q", "A/B", "Q\n1", "'Q1", "Q1'", String(repeating: "a", count: 32)] {
            #expect(!ComponentCellMetric(sheet: sheet, cell: "A1").isValid)
        }
    }

    @Test func projectionDropsEveryOtherFieldAndNeverShowsACache() throws {
        func result(_ value: String, _ status: String, _ type: String = "number", sheet: String = "交易",
                    address: String = "A3", count: Int = 1) -> CJ {
            let cell = CJ.object(["address":.string(address), "value":.string(value), "status":.string(status),
                                  "type":.string(type), "formula":.string("secret"), "format":.string("private")])
            return .object(["sheet":.string(sheet), "range":.string("A3"), "sheets":.array([.string("Other")]),
                            "cells":.array(Array(repeating:cell, count:count))])
        }
        for (value, status, type) in [("9","calculated","number"),("-1.05","literal","money"),("","pending","number")] {
            let expected = CJ.object(["value":.string(value), "status":.string(status)])
            let answer = try WorkbookMetric.project(result(value, status, type), metric: metric)
            #expect(answer == .object(["value":.string(value), "status":.string(status), "result":expected]))
        }
        for invalid in [result("99","pending"), result("9","literal","text"), result("1","literal","date"),
                        result("NaN","calculated"), result("","literal"), result("1","formula"),
                        result("1","literal",sheet:"Other"), result("1","literal",address:"A2"),
                        result("1","literal",count:0), result("1","literal",count:2)] {
            #expect(throws: ComponentAdapterError.invalid) { try WorkbookMetric.project(invalid, metric: metric) }
        }
    }

    @Test func oneTimeSelectionSealedToConnectorHostAndVersion() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = ComponentRegistry(workspace: root.appending(path: "workspace"))
        try LocalImport.makeDirectory(registry.data)
        let binding = ComponentBinding(area: UUID(), component: UUID().uuidString, kind: .connector, entry: "counts")
        let host = UUID()
        let item = root.appending(path: "private.xlsx")
        try Data("opaque".utf8).write(to: item)
        let pin = try ComponentFilePin.choose(item, directory: false)
        func handoff(_ actions: Set<String>, _ value: ComponentCellMetric?) throws -> CJ {
            let grant = ComponentFileGrant(pin: pin, actions: actions, resource: "book", installation: binding.component,
                area: binding.area, entry: binding.entry, binding: nil, metric: value)
            let key = UUID()
            try JSONEncoder().encode(grant).write(to: registry.data.appending(path: key.uuidString + ".file-grant"))
            return .object(["fileTokens":.object(["source":.id(key)])])
        }
        var values: [String:CJ] = ["resources":.array([.string("book")])]
        func edit(_ raw: CJ, resource: String? = "book") throws {
            try HostFileSelection.edit(raw, prior:.object(values), binding:binding, registry:registry,
                                       fields:&values, metricResource:resource, target:host)
        }
        #expect(throws: ComponentAdapterError.denied) { try edit(handoff(["read"],nil)) }
        #expect(throws: ComponentAdapterError.denied) { try edit(handoff(["metric","list"],metric)) }
        #expect(throws: ComponentAdapterError.denied) { try edit(handoff(["metric"],metric), resource:nil) }
        let token = try handoff(["metric"],metric)
        try edit(token)
        #expect(throws: (any Error).self) { try edit(token) }
        let view = HostFileSelection.visible(.object(values))
        #expect(view == .object(["source":.object(["resource":.string("book"), "actions":.array([.string("metric")])])]))
        let grant = try WorkbookMetric.selected(binding, settings:.object(values), target:host)
        #expect(grant.metric == metric && grant.pin == pin)
        let other = ComponentBinding(area: binding.area, component: binding.component, kind: .connector, entry: binding.entry)
        #expect(throws: ComponentAdapterError.denied) { try WorkbookMetric.selected(other, settings:.object(values), target:host) }
        #expect(throws: ComponentAdapterError.denied) { try WorkbookMetric.selected(binding, settings:.object(values), target:UUID()) }
        #expect(throws: ComponentAdapterError.denied) { try WorkbookMetric.selected(binding, settings:.object(values), target:nil) }
        let workspace = try AidesServer.Host(environment: ["AIDES_DATA_DIR": root.appending(path: "test-host").path])
        let service = try await AidesService(host: workspace)
        let settings = CJ.object(values)
        let card = ComponentBinding(area: binding.area, component: binding.component, kind: .widget, entry: "cell")
        try await service.store.update { state in
            var board = DeviceBoard()
            board.host = host
            state.devices = board
            state.bindings = [binding, card]
            state.components.settings[card.id] = .object(["connector": .id(binding.id)])
            state.components.settings[binding.id] = settings
        }
        try await WorkbookObservation.observe(pin, connector: binding, store: service.store)
        try await WorkbookObservation.observe(pin, connector: binding, store: service.store)
        try Data("other".utf8).write(to: root.appending(path: "different.xlsx"))
        // Longer than both retired fixed timeouts. A healthy subscription
        // must still be watching for the first real edit.
        try await Task.sleep(for: .seconds(11))
        #expect(await service.store.snapshot().context.widgetSignals.isEmpty)
        try Data("opaque".utf8).write(to: item, options: .atomic)
        let deadline = ContinuousClock.now + .seconds(3)
        while await service.store.snapshot().context.widgetSignals.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let event = await service.store.snapshot()
        #expect(Set(event.context.widgetSignals.keys) == [binding.id])
        #expect(event.components.settings[binding.id] == settings)
        await #expect(throws: (any Error).self) {
            try await WorkbookObservation.observe(pin, connector: binding, store: service.store)
        }
        #expect(throws: (any Error).self) { try grant.pin.withParent { _ in } }

        // Hiding the final instance must also detach the event source, even
        // when an unrelated commit later exposes the original grant again.
        let replacement = try ComponentFilePin.choose(item, directory: false)
        let renewed = ComponentFileGrant(pin: replacement, actions: ["metric"], resource: "book",
            installation: binding.component, area: binding.area, entry: binding.entry, binding: nil, metric: metric)
        let next = UUID()
        try JSONEncoder().encode(renewed).write(to: registry.data.appending(path: next.uuidString + ".file-grant"))
        try edit(.object(["fileTokens": .object(["source": .id(next)])]))
        let newSettings = CJ.object(values)
        try await service.store.update { $0.components.settings[binding.id] = newSettings }
        try await WorkbookObservation.observe(replacement, connector: binding, store: service.store)
        try await service.store.update { state in
            state.components.widgetLayout = [card.id: .object(["hidden": .bool(true)])]
        }
        await #expect(throws: ComponentAdapterError.denied) {
            try await WorkbookObservation.observe(replacement, connector: binding, store: service.store)
        }
        try await service.store.update { $0.components.widgetLayout = nil }
        try Data("unobserved".utf8).write(to: item)
        try await Task.sleep(for: .milliseconds(200))
        #expect(await service.store.snapshot().context.widgetSignals == event.context.widgetSignals)
        try edit(.object(["revokeFiles":.array([.string("source")])]))
        #expect(throws: ComponentAdapterError.denied) { try WorkbookMetric.selected(binding, settings:.object(values), target:host) }
    }
}
