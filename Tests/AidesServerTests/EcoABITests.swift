import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoABITests {
    @Test func reviewedServicesAreIndependentFromHostV1AndChat() throws {
        let required = CJ.object(["service": .int(1), "ecosystemServices": .int(2)])
        #expect(HostCapability(rawValue: "ecosystemServices") == nil)
        #expect(HostCapability.ecosystemMinimum == "0.8.3")
        for release in ["0.8.2", "0.8.3-beta.1", "0.8.3", "0.9.0", "1.0.0"] {
            let caps = HostCapability.capabilities(for: release)
            let supported = try PackageContract.supports("0.8.3", host: release)
            #expect(HostCapability.accepts(required, advertised: caps) == supported)
        }
        for bad in [CJ.null, .object(["service": .int(1), "chatSummary": .int(1)]),
                    .object(["ecosystemServices": .int(2)]),
                    .object(["service": .int(2), "ecosystemServices": .int(2)]),
                    .object(["service": .int(1), "ecosystemServices": .int(1)]),
                    .object(["service": .int(1), "ecosystemServices": .int(3)])] {
            #expect(!HostCapability.accepts(required, advertised: bad))
        }
        let forged = CJ.object(["ecosystemServices": .int(1)])
        #expect(!HostCapability.accepts(forged, advertised: forged))
        #if DEBUG
        #expect(HostCapability.accepts(required, advertised: HostCapability.advertisement))
        #else
        #expect(HostCapability.componentVersion == AidesVersion.current)
        #expect(HostCapability.advertisement == HostCapability.capabilities(for: AidesVersion.current))
        #endif
    }

    private func operation(_ profile: String, sync: Bool = false) -> CJ {
        let schema = CJ.object(["type": .string("object"), "properties": .object([:]),
                                "additionalProperties": .bool(false)])
        return .object([
            "id": .string("lookup"), "name": .string("Lookup"), "input": schema, "output": schema,
            "effects": .array([.string("read"), .string("outbound")]),
            "availability": .array([.string(sync ? "automation" : "view")]),
            "execution": .object(["adapter": .string("host"), "version": .int(1),
                "capability": .string(sync ? "sync" : "service"), "action": .string(sync ? "refresh" : "read"),
                "profile": .object(["id": .string(profile)])])
        ])
    }

    @Test func newProfilesRequireStableMinimumEvenOnModernHosts() throws {
        for profile in ["worldbank", "googlecalendaragent", "toggl"] {
            for sync in [true, false] {
                let op = operation(profile, sync: sync)
                for version in ["0.8.2", "0.8.3-rc.1"] {
                    #expect(throws: StorageError.self) {
                        try HostContract.validate(op, minimum: version, path: "test")
                    }
                }
                try HostContract.validate(op, minimum: "0.8.3", path: "test")
                try HostContract.validate(op, minimum: "0.8.4", path: "test")
            }
        }
        try HostContract.validate(operation("notion"), minimum: "0.8.0", path: "test")
    }

    @Test func mixedConnectorsRequireBothCapabilitiesWhileLegacyKeepsWorking() throws {
        let manifest = #"""
        {"schemaVersion":1,"minAidesVersion":"0.8.3","id":"demo","name":"Demo","version":"1.1.0",
         "connectors":[{"id":"a","name":"Old","entry":"connector/a.json"},
                       {"id":"b","name":"New","entry":"connector/b.json"}]}
        """#
        let model = try JSONDecoder().decode(ComponentManifest.self, from: Data(manifest.utf8))
        func package(_ profile: String) -> InstalledComponent {
            InstalledComponent(manifest: model, source: "test", hashes: [:], definitions: [
                "connector/a.json": .object(["operations": .array([operation("fastmail")])]),
                "connector/b.json": .object(["operations": .array([operation(profile, sync: true)])])
            ])
        }
        let legacy = CJ.object(["hostCapabilities": HostCapability.capabilities(for: "0.8.2")])
        for profile in ["onedrive", "oauth.example", "gmailagent", "readerx", "googledocsagentagent"] {
            let installed = package(profile)
            #expect(installed.hostRequirements == .object(["service": .int(1), "sync": .int(1)]))
            try installed.requireClient(legacy)
        }
        for profile in ["oauth.v2.example", "zotero", "googlecalendaragent", "immich", "dropbox"] {
            let installed = package(profile)
            #expect(installed.hostRequirements == .object([
                "service": .int(1), "sync": .int(1), "ecosystemServices": .int(2)
            ]))
            #expect(throws: StorageError.self) { try installed.requireClient(legacy) }
            let current = CJ.object(["hostCapabilities": HostCapability.capabilities(for: "0.8.3")])
            let local = HostCapability.accepts(installed.hostRequirements, advertised: HostCapability.advertisement)
            #expect(((try? installed.requireClient(current)) != nil) == local)
        }
    }
}
