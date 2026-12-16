import AidesCore
import Foundation
import Testing
@testable import AidesServer

private final class ContractTestBundle {}

private actor StationTransport {
    var deliveries = 0
    func receive(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
        let url = try #require(request.url)
        #expect(url.absoluteString == "https://example.org/count")
        #expect(request.httpMethod == "GET")
        #expect(request.httpBody == nil && request.value(forHTTPHeaderField:"Authorization") == nil)
        deliveries += 1
        return (Data(#"{"count":19}"#.utf8), try #require(HTTPURLResponse(url:url, statusCode:200,
            httpVersion:nil, headerFields:["Content-Type":"application/json"])))
    }
}

struct ComponentContractTests {
    private struct Vector: Decodable {
        let filename: String
        let digest: String
        let ok: Bool
        let code: String?
        let field: String?
    }

    private let fixtures = URL(fileURLWithPath:#filePath).deletingLastPathComponent()
        .deletingLastPathComponent().appending(path:"Fixtures/ComponentContract")

    @Test func verifyAllPublicZIPsThroughInstallation() throws {
        let vectors = try JSONDecoder().decode([Vector].self,from:Data(contentsOf:fixtures.appending(path:"vectors.json")))
        #expect(vectors.count == 10 && vectors.filter(\.ok).count == 2)
        #expect(Set(vectors.map(\.filename)).count == vectors.count)
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        for vector in vectors {
            let data = try Data(contentsOf:fixtures.appending(path:vector.filename))
            try #require(LocalImport.digest(data) == vector.digest)
            var state = ServerState()
            let registry = ComponentRegistry(workspace:root.appending(path:UUID().uuidString))
            do {
                try registry.install(ComponentArchive.unpack(data),state:&state)
                #expect(vector.ok, "Improperly accepted \(vector.filename)")
                #expect(state.installed?.count == 1 && state.bindings?.isEmpty != false)
            } catch {
                let code = try #require(vector.code)
                let field = try #require(vector.field)
                #expect(!vector.ok && state.installed?.isEmpty != false)
                #expect(error.localizedDescription == code + ": " + field, "Unexpected diagnostic in \(vector.filename)")
            }
        }
    }

    #if DEBUG
    @Test func newStationArchiveUsesExistingTransportStorageAndSandbox() async throws {
        let bytes = try Data(contentsOf:fixtures.appending(path:"observations.zip"))
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let host = try Host(environment:["AIDES_DATA_DIR":root.appending(path:"workspace").path])
        let service = try await AidesService(host:host)
        let registry = ComponentRegistry(workspace:host.directory)
        let area = Area(name:"Observations",icon:.book,sortOrder:0)
        let user = PairedDevice(name:"Reader")
        let (connector,view,widget) = try await service.store.update { state in
            state.app.devices.append(user)
            state.app.areas.append(area)
            try registry.install(ComponentArchive.unpack(bytes),state:&state)
            let id = try #require(state.installed?.keys.first)
            _ = try state.editDataset(.object(["action":.string("createDataset"),"installation":.string(id),
                "area":.id(area.id),"entry":.string("station"),"name":.string("Counts")]),in:registry)
            let dataset = try #require(state.components.datasets.keys.first)
            state.components.datasets[dataset]?.records["counts"] = [
                .object(["id":.string("a"),"quantity":.int(3)]), .object(["id":.string("b"),"quantity":.int(7)])]
            try state.saveBinding(.object(["installation":.string(id),"area":.id(area.id),
                "entry":.string("station"),"kind":.string("connector"), "dataset":.id(dataset),
                "resources":.array([.string("north")]),
                "operations":.array(["history","total","station","compare"].map(CJ.string))]),registry:registry)
            let connector = try #require(state.bindings?.last)
            func page(_ kind:String,_ entry:String) throws -> ComponentBinding {
                try state.saveBinding(.object(["installation":.string(id),"area":.id(area.id),"entry":.string(entry),
                    "kind":.string(kind),"connector":.id(connector.id)]),registry:registry)
                return try #require(state.bindings?.last)
            }
            return (connector,try page("view","history"),try page("widget","total"))
        }
        let transport = StationTransport()
        let runner = Bundle(for:ContractTestBundle.self).bundleURL.deletingLastPathComponent().appending(path:"AidesComponentRunner")
        let io = ComponentDelivery(transport: { try await transport.receive($0) },testRunnerURL:runner)
        func invoke(_ page:ComponentBinding,_ operation:String,readOnly:Bool) async throws -> CJ {
            try await service.invokePage(.object(["action":.string("invoke"),"area":.id(area.id),"binding":.id(page.id),
                "version":.int(page.version),"requestID":.id(UUID()),"operation":.string(operation),
                "readOnly":.bool(readOnly),"input":.object([:])]),device:user.id,delivery:io)
        }
        func approve(_ id:UUID) async throws -> CJ {
            try await service.invokePage(.object(["action":.string("approve"),"area":.id(area.id),"binding":.id(view.id),
                "version":.int(view.version),"approval":.id(id),"allow":.bool(true)]),device:user.id,delivery:io)
        }

        let history = try await invoke(view,"history",readOnly:true)
        #expect(history["data"]?["items"]?.list.count == 2)
        let total = try await invoke(widget,"total",readOnly:true)
        #expect(total["data"]?["sum"] == .string("10"))
        await #expect(throws:(any Error).self) { try await invoke(widget,"station",readOnly:true) }
        await #expect(throws:(any Error).self) { try await invoke(view,"compare",readOnly:true) }
        let request = try await invoke(view,"compare",readOnly:false)
        let key = try #require(request["approval"]?.uuid)
        #expect(await transport.deliveries == 0)
        let result = try await approve(key)
        #expect(result["data"]?["difference"]?.intValue == 9)
        await #expect(throws:(any Error).self) { try await approve(key) }
        #expect(await transport.deliveries == 1)

        let pending = try await invoke(view,"station",readOnly:false)
        let stale = try #require(pending["approval"]?.uuid)
        try await service.store.update { state in state.detach([connector.id]) }
        await #expect(throws:(any Error).self) { try await approve(stale) }
        #expect(await transport.deliveries == 1)
    }
    #endif
}
