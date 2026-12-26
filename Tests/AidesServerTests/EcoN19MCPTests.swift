import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoN19MCPTests {
    @Test func neverReuseRESTAuthority() {
        #expect(EcoN19.reviewedMCP.isEmpty)
        for route in EcoN19.routes {
            #expect(route.methods == ["oauth"])
            if route.profile == "zoomagent" {
                #expect(route.callers == ["agent"])
                #expect(route.uses == [.display,.localModel])
                #expect(route.origin == "https://mcp.zoom.us")
            } else {
                #expect(!route.callers.contains("agent"))
                #expect(route.uses == [.display])
                #expect(route.scopes.contains("identity"))
                #expect(route.origin == "https://api.zoom.us")
            }
        }
    }

    @Test func projectionAndReadback() async throws {
        let api = EcoN19APITests()
        var fields = try api.draft()
        fields["move"] = .string("+30")
        let client = try ZoomMCP(owner:ZoomOwner("org:user"),input:.object(fields),
            searchPin:String(repeating:"a",count:64),updatePin:String(repeating:"b",count:64)) {
            name,pin,args,read in
            if read {
                #expect(name == "search_meetings" && pin.hasPrefix("a"))
                var row = try #require(api.body(api.start).objectValue)
                row["occurrence_id"] = .string("1")
                row["join_url"] = .string("private")
                let page = CJ.object(["meetings":.array([.object(row)]),"next_page_token":.string("")])
                return .object(["structuredContent":page])
            }
            #expect(name == "meeting_update" && pin.hasPrefix("b"))
            #expect(args["occurrence_id"] == .string("1"))
            #expect(args["start_time"] == .string(api.moved))
            return .object(["isError":.bool(false)])
        }
        // A nominal success with the old date still visible is never verified.
        await #expect(throws:ComponentAdapterError.unknown) {
            try await client.execute("shift",now:.distantPast)
        }
        let (matches,_) = try await client.search("Review")
        #expect(matches.first?.row["join_url"] == nil)
    }
}
