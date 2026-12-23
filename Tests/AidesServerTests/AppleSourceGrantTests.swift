import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct AppleSourceGrantTests {
    @Test func independentDeviceActionAndModelConsent() throws {
        let target = PairedDevice(name: "Same"), other = PairedDevice(name: "Same")
        var state = ServerState()
        state.app.devices = [target, other]
        var binding = ComponentBinding(area: UUID(), component: UUID().uuidString, kind: .connector, entry: "events")
        binding.generation = UUID()
        binding.version = 3
        let id = UUID()
        var source: [String:CJ] = ["profile":.string("apple.calendar"), "device":.id(target.id), "grant":.id(id),
            "resource":.string("token"), "label":.string("Work"), "revision":.int(3),
            "actions":.array([.string("list"),.string("create")]), "cloud":.bool(false)]
        func select(_ name: String = "list", cloud: Bool = false, device: UUID? = nil) throws -> AppleSourceGrant {
            let settings = CJ.object(["apple":.object(source), "resources":.array([.string("apple")]),
                                     "operations":.array([.string("list"),.string("delete")])])
            return try AppleSourceGrant(settings:settings, binding:binding, profile:"apple.calendar",
                                        operation:name, cloud:cloud, target:device, state:state)
        }
        #expect(try select().device == target.id)
        #expect(throws:ComponentAdapterError.denied) { try select("create") }
        #expect(throws:ComponentAdapterError.denied) { try select("delete") }
        #expect(throws:ComponentAdapterError.denied) { try select(device:other.id) }
        #expect(throws:ComponentAdapterError.denied) { try select(cloud:true) }
        source["cloud"] = .bool(true)
        #expect(throws:ComponentAdapterError.denied) { try select(cloud:true) }
        binding.eligible = true
        #expect(try select(cloud:true).grant == id)
        for (key, bad) in [("revision",CJ.int(4)), ("profile",.string("apple.contacts")),
                           ("resource",.string("/tmp")), ("resource",.string(" ")),
                           ("label",.string("A\nB")), ("grant",.null), ("actions",.array([]))] {
            let prior = source.updateValue(bad, forKey:key)
            #expect(throws:ComponentAdapterError.denied) { try select() }
            source[key] = prior
        }
        state.app.devices = [other]
        #expect(throws:(any Error).self) { try select() }
    }

    @Test func originIsPinnedEvenForSameVersionAndHash() throws {
        let manifest = try JSONDecoder().decode(ComponentManifest.self,
            from: Data(#"{"schemaVersion":1,"id":"sample","version":"1.0.0","name":"Sample"}"#.utf8))
        func package(_ owner:Int, _ repository:Int, _ source:String = "hash") -> InstalledComponent {
            InstalledComponent(manifest:manifest, source:source, hashes:[:], installation:UUID(),
                github:.init(repository:"example", ownerID:owner, repositoryID:repository,
                            version:"1.0.0", digest:"hash"), digest:"hash")
        }
        let owner = OfficialCatalog.ownerID
        var signed = package(owner, 123)
        let pin = try signed.appleProvenance()
        signed.github = package(owner, 124).github
        #expect(try signed.appleProvenance() != pin)
        #expect(throws:ComponentAdapterError.denied) { try package(-1,123).appleProvenance() }
        #expect(throws:ComponentAdapterError.denied) { try package(owner,123,"different").appleProvenance() }
    }
}
