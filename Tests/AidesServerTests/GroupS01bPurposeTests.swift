import Foundation
import Testing
@testable import AidesServer

struct GroupS01bPurposeTests {
    @Test func independentAnonymousReadAndModelPermissions() throws {
        let all = Set(DataPurpose.allCases)
        func grant(_ uses: Set<DataPurpose>, expiry: Date = .distantFuture) -> DataPurposeGrant {
            DataPurposeGrant(source: "wikidata", expiresAt: expiry, platform: all, user: uses,
                             resource: all, selection: all, sensitivity: all)
        }
        #expect(Set(GroupS01b.routes.map(\.operation)) == ["searchentities","getentity","searchentitiesagent","getentityagent"])
        for route in GroupS01b.routes {
            #expect(route.profile == "wikidata" && route.action == "read")
            #expect(!route.requiresResource && route.scopes.isEmpty && route.methods.isEmpty)
            #expect(route.uses.isDisjoint(with: [.storage,.index,.vector,.automation]))
            let display = grant([.display])
            let local = grant([.display,.localModel])
            if route.operation.hasSuffix("agent") {
                try route.requireSelectedPurposes(local, caller: "agent", localModel: true)
                try route.requireSelectedPurposes(grant([.display,.cloudModel]), caller: "agent", localModel: false)
                #expect(throws: ComponentAdapterError.denied) {
                    try route.requireSelectedPurposes(display, caller: "agent", localModel: true)
                }
                #expect(throws: ComponentAdapterError.denied) {
                    try route.requireSelectedPurposes(local, caller: "agent", localModel: false)
                }
                #expect(throws: ComponentAdapterError.denied) {
                    try route.requireSelectedPurposes(display, caller: "view", localModel: nil)
                }
            } else {
                try route.requireSelectedPurposes(display, caller: "view", localModel: nil)
                #expect(throws: ComponentAdapterError.denied) {
                    try route.requireSelectedPurposes(grant([.display], expiry: .distantPast), caller: "view", localModel: nil)
                }
                #expect(throws: ComponentAdapterError.denied) {
                    try route.requireSelectedPurposes(local, caller: "agent", localModel: true)
                }
                #expect(throws: ComponentAdapterError.denied) {
                    try route.requireSelectedPurposes(nil, caller: "view", localModel: nil)
                }
            }
        }
    }
}
