import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoN07MCPTests {
    @Test func readOnlySearchNeedsPinAndExactTeam() async throws {
        let team = "00000000-0000-4000-8000-000000000003"
        let input = CJ.object(["title":.string("Design")])
        let fixture = String(repeating:"a",count:64)
        for pin in [nil, "invalid"] {
            await #expect(throws: ComponentAdapterError.unavailable) {
                try await LinearMCP.run(input,team:team,pin:pin) { _,_,_,_ in throw ComponentAdapterError.failed }
            }
        }
        let result = try await LinearMCP.run(input,team:team,pin:fixture) { path,tool,pin,args in
            #expect(path == ["mcp","readonly"])
            #expect(tool == "list_issues")
            #expect(pin == fixture)
            #expect(args == ["team":.string(team),"limit":.int(12),
                             "query":.string("Design"),"includeArchived":.bool(false)])
            return .object(["content":.array([.object(["type":.string("text"),
                "text":.string(#"{"issues":[],"hasNextPage":false}"#)])])])
        }
        #expect(result["status"] == .string("empty"))
        await #expect(throws: ComponentAdapterError.denied) {
            try await LinearMCP.run(.object(["resource":.string("wrong"),"title":.string("Design")]),
                                    team:team,pin:fixture) { _,_,_,_ in throw ComponentAdapterError.failed }
        }
    }
}
