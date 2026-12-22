import Foundation
import AidesCore
import Testing
@testable import AidesServer

struct HostContractTests {
    @Test func stableReleaseAndWireRequirementsAreIndependent() throws {
        #expect(HostCapability.minimum == "0.8.0")
        let requirement = CJ.object(["file": .int(1), "format": .int(1)])
        for (release, supported) in [("0.7.4", false), ("0.7.999", false), ("0.8.0-beta.1", false),
                                     ("0.8.0", true), ("0.8.1", true), ("0.10.0", true), ("1.0.0", true)] {
            #expect(try PackageContract.supports(HostCapability.minimum, host: release) == supported)
            let advertised = HostCapability.capabilities(for: release)
            #expect(HostCapability.accepts(requirement, advertised: advertised) == supported)
        }
        #expect(!HostCapability.accepts(requirement, advertised: .object(["file": .int(1)])))
        #expect(!HostCapability.accepts(requirement, advertised: .object(["file": .int(1), "format": .int(2)])))
        #expect(HostCapability.accepts(.object([:]), advertised: nil))
        #expect(try !PackageContract.supports("0.8.1", host: "0.8.0"))
        #if !DEBUG
        #expect(HostCapability.componentVersion == AidesVersion.current)
        #endif
    }

    @Test func signedProjectionRequiresStableHostFloor() async throws {
        let source = MockReleaseSource()
        let keys = ["test": source.key.publicKey.rawRepresentation.base64EncodedString()]
        for (release, valid) in [("0.7.4", false), ("0.7.999", false), ("0.8.0-beta.1", false),
                                 ("0.8.0", true), ("0.8.1", true), ("1.0.0", true)] {
            try await source.publish(changes: [
                "minAidesVersion": .string(release),
                "entries": .array([.object(["kind": .string("connector"), "id": .string("demo")])]),
                "capabilities": .array([.object([
                    "connector": .string("demo"), "operation": .string("list"), "adapter": .string("host"),
                    "availability": .array([.string("view")]), "effects": .array([.string("read")]),
                    "resources": .array([.string("directory")])
                ])])
            ])
            let bytes = try await source.fetch(OfficialCatalog.url)
            let catalog = try? OfficialCatalog(bytes, keys: keys)
            #expect((catalog != nil) == valid, "\(release)")
        }
    }

    @Test func hostConformance() throws {
        let path = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path:"Fixtures/ComponentContract/host.json")
        let cases = try JSONDecoder().decode(CJ.self,from:Data(contentsOf:path)).list
        #expect(cases.count >= 58)
        for row in cases {
            let minimum = try row.field("minimum")
            let connector = try #require(row["connector"])
            let op = try #require(connector["operations"]?.list.first)
            let valid = row["valid"] == .bool(true)
            let name = try row.field("name")
            let ok = (try? ComponentExecutionContract.validate(op,in:connector,path:name,minimum:minimum)) != nil
            #expect(ok == valid, "\(name)")
            let manifest = #"""
            {"schemaVersion":1,"minAidesVersion":"\#(minimum)","id":"demo","name":"Demo","version":"1.0.0",
             "connectors":[{"id":"source","name":"Source","entry":"connector/source.json"}]}
            """#
            let contract = PackageContract(files:["component.json":Data(manifest.utf8),
                                                   "connector/source.json":try JSONEncoder().encode(connector)])
            let accepted = (try? contract.validate()) != nil
            let supported = try PackageContract.supports(minimum)
            #expect(accepted == (valid && supported), "\(name)")
        }
    }
}
