import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct DataPurposePolicyTests {
    private func operation(_ profile: String, adapter: String = "host") -> CJ {
        .object(["id": .string("search"), "availability": .array([.string("view")]),
            "execution": .object(["adapter": .string(adapter), "capability": .string("service"),
                "profile": .object(["id": .string(profile)])])])
    }

    @Test func missingAuthorityDoesNotBecomeLegacy() throws {
        let state = ServerState()
        let binding = ComponentBinding(area: UUID(), component: UUID().uuidString, kind: .connector, entry: "fixture")
        let op = operation("oauth.v2.fixture")
        let execution = try #require(op["execution"])
        #expect(DataPurposePolicy.managed(execution))
        #expect(ContentUse.privateTurn(execution))
        #expect(!ContentUse.permits(op, account: nil, basis: nil, explicit: false))
        #expect(throws: ComponentAdapterError.denied) {
            try DataPurposePolicy.grant(for: op, binding: binding, state: state)
        }
        for legacy in ["oauth.fixture", "googledrive", "gmailagent", "rss", "notion"] {
            #expect(try DataPurposePolicy.grant(for: operation(legacy), binding: binding, state: state) == nil)
        }
        let impostor = try #require(operation("oauth.v2.fixture", adapter: "http")["execution"])
        #expect(!DataPurposePolicy.managed(impostor))
    }

    @Test func unreviewedCloudUseCannotOverrideSensitiveSource() {
        for profile in ["homeassistant", "immich", "paperless", "usda", "aeroapi", "dropbox", "oauth.v2.dropbox"] {
            let ceiling = DataPurposePolicy.sensitivity(for: profile)
            #expect(!ceiling.contains(.cloudModel))
            #expect(ceiling.contains(.display))
            #expect(ceiling.contains(.localModel))
        }
    }
}
