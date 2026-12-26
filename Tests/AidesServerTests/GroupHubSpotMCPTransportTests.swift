#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupHubSpotMCPTransportTests {
    /// A typed adapter, an alias or a different service must never obtain a
    /// raw HTTP operation with this credential or on the official MCP host.
    @Test func onlyMCPMayReachHubSpot() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let host = try AidesServer.Host(environment:["AIDES_DATA_DIR":root.path])
        let store = try await AidesService(host:host).store
        let real = HubSpotReview.resource
        let unrelated = "https://api.example.com"
        for (profile,entry,origin) in [
            ("hubspot","hubspot",real), ("hubspot","other",unrelated),
            ("other","hubspot",unrelated), ("other","other",real)
        ] {
            let account = try HostAccount.decode(.object([
                "id":.id(UUID()), "generation":.id(UUID()), "workspace":.id(UUID()), "owner":.id(UUID()),
                "installation":.id(UUID()), "entry":.string(entry), "declaration":.string(entry),
                "origin":.string(origin), "name":.string("Test"), "subject":.string("12:34"),
                "method":.string("oauth"), "privateNetwork":.bool(false), "permissions":.array([.string("read")])
            ]))
            let route = ServiceRoute(profile:profile, operation:"deals", action:"read", origin:origin,
                endpoint:.official(origin), methods:["oauth"], scopes:["read"], callers:["view"],
                inputs:["resource"], uses:[.display])
            let binding = ComponentBinding(area:UUID(),component:account.installation.uuidString,
                                           kind:.connector,entry:entry)
            let request = HostRequest(input:.object(["resource":.string("12")]),
                operation:.object(["id":.string("deals")]), execution:.null, settings:.null,
                action:"read", capability:"service", caller:"view", profile:profile,
                binding:binding, device:UUID(), id:UUID(), target:nil, directory:nil, host:host, store:store,
                selector:"12", localModel:nil, conditional:nil, check:{
                    Issue.record("Unreviewed HTTP path reached the credential lease")
                    throw ComponentAdapterError.invalid
                }, credential:{
                    Issue.record("Unreviewed HTTP path requested credentials")
                    throw ComponentAdapterError.invalid
                })
            let session = try ServiceSession(request,route:route,transport:.init(),account:account,
                                             endpoint:ServiceEndpoint(official:origin))
            await #expect(throws:ComponentAdapterError.denied) { try await session.send(.get,path:[]) }
            await #expect(throws:ComponentAdapterError.denied) { try await session.send(.query(.object([:])),path:[]) }
        }
    }
}
#endif
