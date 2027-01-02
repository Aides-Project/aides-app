import AidesCore
import Foundation
import Testing
@testable import AidesServer

private actor WidgetEndpoint {
    private(set) var deliveries = 0
    private(set) var active = 0

    private(set) var externalRequests = 0
    func rejectedTransport() throws -> (Data, HTTPURLResponse) {
        externalRequests += 1
        throw ComponentAdapterError.denied
    }
    func begin() async throws {
        deliveries += 1
        active += 1
        defer { active -= 1 }
        try await Task.sleep(for: .milliseconds(150))
    }

    func waitForDelivery(_ expected:Int) async throws {
        for _ in 0..<500 {
            if deliveries >= expected { return }
            try await Task.sleep(for:.milliseconds(2))
        }
        throw ComponentAdapterError.limit
    }
}

struct WidgetReadTests {
    @Test func sharedInFlightReadsRequireEachLiveDeviceAndBinding() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let host = try Host(environment:["AIDES_DATA_DIR":root.appending(path:"workspace").path])
        let service = try await AidesService(host:host)
        let registry = ComponentRegistry(workspace:host.directory)
        let manifest = #"""
        {"id":"sample","name":"Sample","schemaVersion":1,"minAidesVersion":"0.5.0","version":"1.0.0",
        "connectors":[{"id":"source","name":"Source","entry":"connector/source.json"}],
        "widgets":[{"id":"today","name":"Today","entry":"widgets/today.json","requires":["connector:source"]}]}
        """#
        let connector = #"""
        {"datasets":[{"id":"sample","name":"Sample","version":1,"collections":[{"id":"rows","schema":{"type":"object"}}]}],
        "operations":[{"id":"check","name":"Check","effects":["read"],"availability":["widget"],
        "input":{"type":"object","properties":{"day":{"type":"string"}},"required":["day"]},"output":{"type":"object"},
        "execution":{"adapter":"storage","action":"list","collection":"rows"}},
        {"id":"external","name":"External","effects":["read","outbound"],"availability":["widget"],
        "input":{"type":"object","properties":{"day":{"type":"string"}},"required":["day"]},"output":{"type":"object"},
        "execution":{"adapter":"http","method":"GET","url":"https://example.org/check","query":["day"]}}]}
        """#
        let widget = #"""
        {"title":"Today","dataSources":[{"id":"summary","operation":"check","input":{"day":"one"}},
        {"id":"remote","operation":"external","input":{"day":"one"}}],
        "layout":[{"type":"stat","title":"Values","source":"summary","fields":["value"]}]}
        """#
        let archive = LocalImport(source:"test",files:["component.json":Data(manifest.utf8),
            "connector/source.json":Data(connector.utf8),"widgets/today.json":Data(widget.utf8)])
        let area = Area(name:"Counts",icon:.book,sortOrder:0)
        let first = PairedDevice(name:"One"), second = PairedDevice(name:"Two")
        let pages = try await service.store.update { state in
            state.app.devices += [first,second]
            state.app.areas.append(area)
            try registry.install(archive,state:&state)
            let id = try #require(state.installed?.keys.first)
            var result = [ComponentBinding]()
            for index in 0..<2 {
                let dataset = try state.editDataset(.object([
                    "action": .string("createDataset"), "installation": .string(id), "area": .id(area.id),
                    "entry": .string("source"), "name": .string("Rows \(index)")
                ]), in: registry)
                try state.saveBinding(.object(["installation":.string(id),"area":.id(area.id),"kind":.string("connector"),
                    "entry":.string("source"),"dataset": try #require(dataset["dataset"]),
                    "operations":.array([.string("check"), .string("external")])]),registry:registry)
                let provider = try #require(state.bindings?.last)
                try state.saveBinding(.object(["installation":.string(id),"area":.id(area.id),"kind":.string("widget"),
                    "entry":.string("today"),"connector":.id(provider.id)]),registry:registry)
                result.append(try #require(state.bindings?.last))
            }
            return result
        }
        let endpoint = WidgetEndpoint()
        let delivery = ComponentDelivery(transport:{ _ in try await endpoint.rejectedTransport() })
        @Sendable func read(_ device:UUID,_ day:String = "one",_ index:Int = 0, operation: String = "check") async throws -> CJ {
            let page = pages[index]
            return try await WidgetReads.$beforeProjection.withValue({ try await endpoint.begin() }) {
                try await service.invokePage(.object(["action":.string("invoke"),"binding":.id(page.id),
                    "version":.int(page.version),"area":.id(area.id),"operation":.string(operation),
                    "requestID":.id(UUID()),"readOnly":.bool(true),"input":.object(["day":.string(day)])]),
                    device:device,delivery:delivery)
            }
        }
        // A valid widget grant does not allow a render to drive HTTP.
        for device in [first.id, second.id] {
            await #expect(throws: ComponentAdapterError.denied) { try await read(device, operation: "external") }
        }
        #expect(await endpoint.externalRequests == 0)
        #expect(await endpoint.deliveries == 0)
        async let left = read(first.id)
        async let right = read(second.id)
        let pair = try await [left,right]
        #expect(pair[0] == pair[1] && pair[0]["status"] == .string("ok"))
        #expect(await endpoint.deliveries == 1)

        // No completed-value cache. Different selectors and different page
        // instances each require an independent execution.
        async let next = read(first.id)
        async let different = read(first.id,"two")
        async let separate = read(first.id,"one",1)
        _ = try await [next,different,separate]
        #expect(await endpoint.deliveries == 4)

        let dismissed = Task { try await read(first.id) }
        try await endpoint.waitForDelivery(5)
        dismissed.cancel()
        await #expect(throws:CancellationError.self) { try await dismissed.value }
        for _ in 0..<50 {
            if await endpoint.active == 0 { break }
            try await Task.sleep(for:.milliseconds(2))
        }
        #expect(await endpoint.active == 0)

        // The follower is removed while the leader is awaiting the transport.
        let leader = Task { try await read(first.id) }
        try await endpoint.waitForDelivery(6)
        let follower = Task { try await read(second.id) }
        try await Task.sleep(for:.milliseconds(40))
        try await service.store.update { state in state.app.devices.removeAll { $0.id == second.id } }
        _ = try await leader.value
        await #expect(throws:(any Error).self) { try await follower.value }
        #expect(await endpoint.deliveries == 6)

        let revoked = Task { try await read(first.id) }
        try await endpoint.waitForDelivery(7)
        try await service.store.update { state in state.detach([pages[0].id]) }
        await #expect(throws:(any Error).self) { try await revoked.value }
        #expect(await endpoint.deliveries == 7)
    }
}
