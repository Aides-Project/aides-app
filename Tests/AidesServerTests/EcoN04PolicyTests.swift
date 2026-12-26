import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoN04PolicyTests {
    @Test func searchCanProjectToAnApprovedLocalTurnOnly() throws {
        let route = try #require(EcoN04.routes.first { $0.profile == "readwiseagent" && $0.operation == "mcpsearch" })
        let local = ModelProfile(name: "Synthetic", kind: .mlx, endpoint: "", model: "fixture")
        let basis = TaskBasis(target: .init(local), method: nil, reviewer: nil, refiner: nil, refinementEpoch: nil,
            automaticEpochs: [], approvedCloud: false, cloudPreferenceRevision: nil, selectionDigest: "",
            originDigest: "", attachmentDigest: nil, reference: nil, notes: [:], bindings: [:], packages: [:],
            documents: [:], operationGrants: nil, agentVersion: 1)
        let required = try DataPurposePolicy.modelPurposes(basis)
        #expect(required == [.display, .localModel])
        #expect(route.uses == required)
        let all = Set(DataPurpose.allCases)
        func grant(_ consent: Set<DataPurpose>) -> DataPurposeGrant {
            DataPurposeGrant(source: "fixture", expiresAt: .distantFuture, platform: route.uses,
                user: consent, resource: all, selection: all, sensitivity: DataPurposePolicy.sensitivity(for: route.profile))
        }
        #expect(grant(all).allowed == required)
        for denied in required {
            let narrowed = grant(all.subtracting([denied]))
            #expect(!required.isSubset(of: narrowed.allowed))
        }
        // Route purposes are a ceiling. They cannot authorize an unreviewed server.
        #expect(EcoN04.reviewedMCP.isEmpty)
    }

    @Test func everyRouteHasDistinctAuthorityAndPurpose() throws {
        let routes = EcoN04.routes
        #expect(routes.count == 8)
        #expect(Set(routes.map(\.operation)).count == routes.count)
        for route in routes {
            #expect(route.requiresResource)
            #expect(route.uses.isDisjoint(with: [.cloudModel,.index,.vector]))
            #expect(route.callers.contains("automation") == (route.action == "refresh"))
            #expect(route.uses.contains(.storage) == (route.action == "refresh"))
            #expect(route.callers.contains("widget") == (route.operation == "review"))
            if route.action == "update" || route.action == "create" {
                #expect(route.callers == ["view"])
                #expect(route.scopes == ["highlights.read","highlights.write"])
            }
            if route.profile == "readwiseagent" {
                #expect(route.methods == ["oauth"])
                #expect(route.callers == ["agent"])
                #expect(route.action == "read")
                #expect(route.inputs == ["query"])
            } else {
                #expect(route.origin == "https://readwise.io")
                #expect(route.methods == ["token"])
            }
        }
    }
}
