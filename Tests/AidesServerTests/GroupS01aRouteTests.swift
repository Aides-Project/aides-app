import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupS01aRouteTests {
    @Test func publicRoutesRequireOnlyTheSelectedAuthorizedPurpose() throws {
        func grant(_ purposes: Set<DataPurpose>, expires: Date = .distantFuture) -> DataPurposeGrant {
            DataPurposeGrant(source:"fixture", expiresAt:expires, platform:purposes, user:purposes,
                             resource:purposes, selection:purposes, sensitivity:purposes)
        }
        #expect(Set(GroupS01a.routes.map(\.operation)) == ["search","article","searchagent","articleagent"])
        for route in GroupS01a.routes {
            let agent = route.operation.hasSuffix("agent")
            let caller = agent ? "agent" : "view"
            let local: Bool? = agent ? true : nil
            let uses: Set<DataPurpose> = agent ? [.display,.localModel] : [.display]
            #expect(route.callers == [caller])
            #expect(route.action == "read")
            #expect(!route.requiresResource && route.scopes.isEmpty && route.methods.isEmpty)
            #expect(route.uses.isDisjoint(with:[.storage,.automation,.vector,.index]))
            try route.requireSelectedPurposes(grant(uses), caller:caller, localModel:local)
            for bad in [nil, grant([]), grant(uses, expires:.distantPast)] {
                #expect(throws:ComponentAdapterError.denied) {
                    try route.requireSelectedPurposes(bad, caller:caller, localModel:local)
                }
            }
            #expect(throws:ComponentAdapterError.denied) {
                try route.requireSelectedPurposes(grant(uses), caller:"widget", localModel:nil)
            }
            if agent {
                try route.requireSelectedPurposes(grant([.display,.cloudModel]), caller:"agent", localModel:false)
                #expect(throws:ComponentAdapterError.denied) {
                    try route.requireSelectedPurposes(grant(uses), caller:"agent", localModel:false)
                }
                #expect(throws:ComponentAdapterError.denied) {
                    try route.requireSelectedPurposes(grant([.display]), caller:"agent", localModel:true)
                }
            }
        }
    }
}
