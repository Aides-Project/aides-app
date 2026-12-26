import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupCompatibilityTests {
    @Test func oldClientsRejectGroupedProfilesOnly() throws {
        let json = #"""
        {"schemaVersion":1,"minAidesVersion":"0.8.3","id":"demo","name":"Demo","version":"1.0.0",
         "connectors":[{"id":"one","name":"One","entry":"connector/one.json"}]}
        """#
        let manifest = try JSONDecoder().decode(ComponentManifest.self, from: Data(json.utf8))
        func requirements(_ id: String) -> CJ {
            let execution = CJ.object(["adapter":.string("host"),"capability":.string("service"),
                                        "version":.int(1),"profile":.object(["id":.string(id)])])
            return InstalledComponent.hostRequirements(manifest, definitions: [
                "connector/one.json":.object(["operations":.array([.object(["execution":execution])])])
            ])
        }
        let previous = CJ.object(["service":.int(1),"ecosystemServices":.int(2)])
        #expect(requirements("worldbank") == previous)
        #expect(HostCapability.accepts(previous, advertised: previous))
        #expect(HostCapability(rawValue:"serviceGroups") == nil)
        for profile in ["wikipedia", "searchconsoleagent", "ga4", "nextcloud", "discord", "carddav", "googlehealth"] {
            let required = requirements(profile)
            #expect(required == .object(["service":.int(1),"ecosystemServices":.int(2),"serviceGroups":.int(1)]))
            #expect(!HostCapability.accepts(required, advertised:previous))
            #expect(HostCapability.accepts(required, advertised:HostCapability.capabilities(for:"0.8.3")))
            #expect(!HostCapability.accepts(required, advertised:HostCapability.capabilities(for:"0.8.2")))
            #expect(!HostCapability.accepts(required, advertised:.object([
                "service":.int(1),"ecosystemServices":.int(2),"serviceGroups":.int(2)])))
        }
        let standalone = CJ.object(["serviceGroups":.int(1)])
        #expect(!HostCapability.accepts(standalone, advertised:standalone))
        for profile in ["jiraagentagent","asanaa","oauth.v2.demo","lastfm","homeassistant"] {
            #expect(!HostCapability.isGroupProfile(profile))
        }
    }
}
