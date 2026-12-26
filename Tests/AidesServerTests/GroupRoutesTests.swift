import AidesCore
import Testing
@testable import AidesServer

struct GroupRoutesTests {
    @Test func everyOperationHasOneReviewedHandler() {
        let registered = ServiceHost.adapters.flatMap { $0.routes }
        for adapter in GroupAdapters.all {
            #expect(!adapter.routes.isEmpty)
            #expect(EcosystemAdapters.all.contains { ObjectIdentifier($0) == ObjectIdentifier(adapter) })
            for route in adapter.routes {
                #expect(HostCapability.isGroupProfile(route.profile))
                #expect(registered.filter {
                    $0.profile == route.profile && $0.operation == route.operation
                }.count == 1)
            }
        }
        #expect(!registered.contains { $0.profile == "lastfm" })
    }
}
