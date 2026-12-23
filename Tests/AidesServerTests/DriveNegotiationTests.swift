import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct DriveNegotiationTests {
    @Test func genericServiceSupportDoesNotEnableDriveOnOlderClients() throws {
        let json = #"""
        {"schemaVersion":1,"minAidesVersion":"0.8.1","id":"demo","name":"Demo","version":"1.0.0",
         "connectors":[{"id":"source","name":"Source","entry":"connector/source.json"}]}
        """#
        let manifest = try JSONDecoder().decode(ComponentManifest.self, from: Data(json.utf8))
        func package(_ profile: String) -> InstalledComponent {
            let op = CJ.object(["execution": .object(["adapter": .string("host"), "capability": .string("service"),
                "version": .int(1), "profile": .object(["id": .string(profile)])])])
            return InstalledComponent(manifest:manifest, source:"test", hashes:[:],
                definitions:["connector/source.json": .object(["operations": .array([op])])])
        }
        let legacy = HostCapability.capabilities(for:"0.8.0")
        let current = HostCapability.capabilities(for:"0.8.1")
        #expect(HostCapability(rawValue:"driveView") == nil)
        #expect(legacy["driveView"] == nil && current["driveView"] == .int(1))
        for name in ["onedrive","webdav","gmail"] {
            try package(name).requireClient(.object(["hostCapabilities":legacy]))
        }
        for name in ["googledrive","googledriveagent"] {
            let item = package(name)
            #expect(item.hostRequirements == .object(["service":.int(1), "driveView":.int(1)]))
            for caps in [CJ.null, legacy, HostCapability.capabilities(for:"0.8.1-rc.1"),
                         .object(["driveView":.int(1)]), .object(["service":.int(1),"driveView":.int(2)])] {
                #expect(throws:StorageError.self) { try item.requireClient(.object(["hostCapabilities":caps])) }
            }
            try item.requireClient(.object(["hostCapabilities":current]))
            try item.requireClient(.object(["hostCapabilities":HostCapability.advertisement]))
        }
    }
}
