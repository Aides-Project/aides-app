import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ChatSummaryNegotiationTests {
    @Test func chatSummaryIsAnIndependentNonExecutableCapability() throws {
        let requirement = CJ.object(["chatSummary": .int(1)])
        #expect(HostCapability(rawValue: "chatSummary") == nil)
        #expect(HostCapability.chatMinimum == "0.8.3")
        for release in ["0.8.0", "0.8.2", "0.8.3-beta.1", "0.8.3", "0.9.0", "1.0.0"] {
            let compatible = try PackageContract.supports(HostCapability.chatMinimum, host: release)
            let advertised = HostCapability.capabilities(for: release)
            #expect(HostCapability.accepts(requirement, advertised: advertised) == compatible)
        }
        #if DEBUG
        #expect(HostCapability.accepts(requirement, advertised: HostCapability.advertisement))
        #else
        #expect(HostCapability.componentVersion == AidesVersion.current)
        #endif
    }

    @Test func requirementsIncludeAllViewsAndWidgetsWithoutAffectingOldPackages() throws {
        let manifest = #"""
        {"schemaVersion":1,"minAidesVersion":"0.8.3","id":"demo","name":"Demo","version":"1.0.0",
         "views":[{"id":"view","name":"View","entry":"views/view.json"}],
         "widgets":[{"id":"panel","name":"Panel","entry":"widgets/panel.json"}]}
        """#
        let model = try JSONDecoder().decode(ComponentManifest.self, from: Data(manifest.utf8))
        let plot = CJ.object(["layout": .array([.object(["type": .string("plot")])])])
        let chat = CJ.object(["chat": .array([.object(["mode": .string("entry")])])])
        let view = "views/view.json", widget = "widgets/panel.json"
        let legacy = HostCapability.capabilities(for: "0.8.2")
        let current = HostCapability.capabilities(for: "0.8.3")
        let old = InstalledComponent(manifest: model, source: "test", hashes: [:], definitions: [view: plot])
        try old.requireClient(.object(["hostCapabilities": legacy]))
        for definitions in [[view: plot, widget: chat], [view: chat, widget: plot]] {
            let package = InstalledComponent(manifest: model, source: "test", hashes: [:], definitions: definitions)
            #expect(package.hostRequirements == .object(["plotView": .int(1), "chatSummary": .int(1)]))
            for caps in [CJ.null, legacy, .object(["chatSummary": .int(1)]),
                         .object(["chatSummary": .int(2), "plotView": .int(1)])] {
                #expect(throws: StorageError.self) {
                    try package.requireClient(.object(["hostCapabilities": caps]))
                }
            }
            try package.requireClient(.object(["hostCapabilities": current]))
        }
    }
}
