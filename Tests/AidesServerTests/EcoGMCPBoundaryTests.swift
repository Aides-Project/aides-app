import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoGMCPBoundaryTests {
    @Test func humanAndAgentCredentialsCannotCross() {
        for product in WorkspaceMCPProduct.allCases {
            let agent = product.agent, human = product.human
            func permits(_ entry: String, _ profile: String, _ caller: String, _ specialized: Bool,
                         _ local: Bool?, _ capability: String = "service") -> Bool {
                WorkspaceMCPProduct.permitsCredential(entry:entry,profile:profile,caller:caller,
                    capability:capability,localModel:local,specialized:specialized)
            }
            #expect(permits(agent,agent,"agent",true,true))
            #expect(permits(human,human,"view",false,nil))
            #expect(!permits(human,human,"agent",false,true))
            #expect(!permits(human,agent,"agent",true,true))
            #expect(!permits(agent,human,"view",false,nil))
            #expect(!permits(agent,agent,"agent",false,true))
            #expect(!permits(agent,agent,"agent",true,false))
            #expect(!permits(agent,agent,"widget",true,true))
            #expect(!permits(agent,agent,"automation",true,nil,"sync"))
            #expect(permits(human,human,"automation",false,nil,"sync") == (product == .calendar))
        }
        #expect(WorkspaceMCPProduct.permitsCredential(entry:"gmailagent",profile:"gmailagent",
            caller:"agent",capability:"service",localModel:true,specialized:false))
    }

    @Test func routeAndEffectArePinned() throws {
        for product in WorkspaceMCPProduct.allCases {
            for (name,tool) in product.tools {
                func route(_ action: String, _ scopes: Set<String>, _ uses: Set<DataPurpose>) -> ServiceRoute {
                    ServiceRoute(profile:product.agent,operation:"test",action:action,origin:product.origin,
                        endpoint:.specialized,methods:["oauth"],scopes:scopes,callers:["agent"],inputs:[],uses:uses)
                }
                let uses: Set<DataPurpose> = [.display,.localModel]
                let valid = route(tool.action,tool.scopes,uses)
                _ = try product.authorize(tool:name,on:valid)
                #expect(throws:ComponentAdapterError.denied) {
                    try product.authorize(tool:name,on:route(tool.action,[],uses))
                }
                #expect(throws:ComponentAdapterError.denied) {
                    try product.authorize(tool:name,on:route(tool.action,tool.scopes,uses.union([.storage])))
                }
                if tool.action != "read" {
                    #expect(throws:ComponentAdapterError.denied) {
                        try product.authorize(tool:name,on:route("read",tool.scopes,uses))
                    }
                }
            }
        }
    }

    @Test func genericMCPRejectsReservedOriginsBeforeDiscovery() async throws {
        let client = RemoteMCPClient(exchange:{ _,_ in
            Issue.record("Unexpected generic exchange")
            throw ComponentAdapterError.failed
        },check:{})
        for product in WorkspaceMCPProduct.allCases {
            let target = try #require(URL(string:product.url))
            #expect(throws:ComponentAdapterError.invalid) { try MCPAuthorization.official(product.url) }
            await #expect(throws:ComponentAdapterError.denied) {
                try await client.call(url:target,tool:"test",schemaDigest:String(repeating:"a",count:64),
                                      arguments:[:],write:false)
            }
        }
    }

    @Test func oldEndpointsRemainIndependent() throws {
        let fixtures = [
            ("gmail","get_message",false), ("drive","search_files",false),
            ("calendar","get_event",true), ("tasks","list_tasks",true),
            ("docs","read_doc",true), ("slides","read_slide_page",true), ("sheets","get_values",true)
        ]
        for (name,tool,selfMode) in fixtures {
            let origin = "https://" + name + "mcp.googleapis.com"
            let correct = origin + (selfMode ? "/mcp/v1self" : "/mcp/v1")
            let wrong = origin + (selfMode ? "/mcp/v1" : "/mcp/v1self")
            func validate(_ address: String, _ tool: String) throws {
                let endpoint = try ServiceEndpoint(official:address)
                let headers = ["MCP-Protocol-Version":"2026-07-28","Mcp-Method":"tools/call","Mcp-Name":tool]
                _ = try ServiceTransport.fields(endpoint,url:endpoint.url(),method:"POST",headers:headers,size:1)
            }
            try validate(correct,tool)
            #expect(throws:ServiceTransportError.request) { try validate(wrong,tool) }
            for invalid in ["delete_event","delete_task","trash_file","copy_sheet_to_another_spreadsheet"] {
                #expect(throws:ServiceTransportError.request) { try validate(correct,invalid) }
            }
        }
    }
}
