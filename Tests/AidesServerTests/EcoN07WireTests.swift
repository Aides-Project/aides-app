import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoN07WireTests {
    @Test func onlyFixedGraphQLMutationsConsumeTheWrite() throws {
        let endpoint = try ServiceEndpoint(official: EcoN07.origin)
        let proposed = "Keep this \"title\" } mutation { as data"
        let args: CJ = .object(["input":.object(["title":.string(proposed)])])
        let query = ServiceCommand.graphql(LinearAPI.issues, variables:args)
        let mutation = ServiceCommand.graphqlMutation(LinearAPI.createIssue, variables:args)
        for (command, action, writes) in [(query,"read",false), (mutation,"create",true)] {
            let plan = try command.prepare(on:endpoint,path:["graphql"],action:action,headers:[:],profile:"linear")
            #expect(plan.method == "POST")
            #expect(plan.mutating == writes)
            let body = try ComponentJSONDocument.decode(#require(plan.body), path:"request")
            #expect(body["variables"] == args)
            #expect(body["query"]?.stringValue?.contains(proposed) == false)
        }
        #expect(throws: ComponentAdapterError.denied) {
            try mutation.prepare(on:endpoint,path:["graphql"],action:"read",headers:[:],profile:"linear")
        }
        #expect(throws: ComponentAdapterError.denied) {
            try mutation.prepare(on:endpoint,path:["graphql"],action:"create",headers:[:],profile:"linearagent")
        }
        #expect(throws: ComponentAdapterError.denied) {
            try mutation.prepare(on:endpoint,path:["other","graphql"],action:"create",headers:[:],profile:"linear")
        }
    }
}
