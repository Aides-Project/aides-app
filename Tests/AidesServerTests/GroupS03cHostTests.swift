import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupS03cHostTests {
    typealias F = JiraFixture

    @Test func pinnedMethodsAndStrictReplies() throws {
        let scope = try F.scope()
        let endpoint = try ServiceEndpoint(official:JiraScope.origin)
        #expect(try endpoint.url().absoluteString == JiraScope.origin)
        let path = scope.base + ["issue","100"]
        let body: CJ = .object(["fields":.object(["duedate":.null])])
        let edit = ServiceCommand.replace(body)
        let plan = try edit.prepare(on:endpoint,path:path,action:"update",headers:[:],profile:"jira")
        #expect(plan.mutating && plan.method == "PUT")
        #expect(try ComponentJSONDocument.decode(#require(plan.body),path:"test") == body)
        #expect(throws:ComponentAdapterError.denied) {
            try edit.prepare(on:endpoint,path:path,action:"read",headers:[:],profile:"jira")
        }
        #expect(throws:ComponentAdapterError.denied) {
            try edit.prepare(on:endpoint,path:["me"],action:"update",headers:[:],profile:"jira")
        }
        let empty = ServiceResponse(status:204,headers:[:],body:Data())
        #expect(try GroupS03c.decode(empty,expected:204) == .null)
        #expect(throws:ComponentAdapterError.invalid) { try GroupS03c.decode(empty,expected:201) }
        for invalid in [#"[],"extra":{}"#,#"[{"id":"1","id":"2"}]"#,#"{"id":"100","id":"101"}"#,#"{"errorMessages":["private"]}"#,#"{"total":1.00000000000000001}"#] {
            let reply = ServiceResponse(status:200,headers:["content-type":"application/json"],body:Data(invalid.utf8))
            #expect(throws:ComponentAdapterError.invalid) { try GroupS03c.decode(reply,expected:200) }
        }
        let denied = ServiceResponse(status:403,headers:[:],body:Data())
        #expect(throws:ComponentAdapterError.denied) { try GroupS03c.decode(denied,expected:200) }
    }

    @Test func isolatedBackoffAndResume() async throws {
        let gate = JiraGate(), id = UUID(), now = ContinuousClock.now
        await gate.wait(id,seconds:20,at:now)
        await #expect(throws:JiraBackoff(seconds:15)) { try await gate.check(id,at:now + .seconds(5)) }
        try await gate.check(UUID(),at:now)
        try await gate.check(id,at:now + .seconds(21))
        let limited = try F.api(F.scope()) { _,_,_ in
            try GroupS03c.decode(.init(status:429,headers:["retry-after":"20"],body:Data()),expected:200)
        }
        #expect(try await GroupS03c.run(limited)["retryAfter"] == .int(20))
        for error in [ServiceTransportError.connection,.timeout] {
            let offline = try F.api(F.scope()) { _,_,_ in throw error }
            #expect(try await GroupS03c.run(offline)["status"] == .string("offline"))
        }
        let resumed = try F.api(F.scope()) { _,_,_ in .object(["issues":.array([]),"isLast":.bool(true)]) }
        #expect(try await GroupS03c.run(resumed)["status"] == .string("empty"))
    }

    @Test func generationBoundApproval() throws {
        let scope = try F.scope()
        let changed = try JiraScope("issues",input:scope.input,selector:scope.resource,
            settings:.object(["resources":.array([.string(scope.resource)])]),caller:"view",
            scopes:F.scopes,subject:F.subject,binding:"new-generation")
        #expect(try changed.version([F.issue()]) != scope.version([F.issue()]))
        #expect(throws:ComponentAdapterError.denied) {
            try JiraScope("issues",input:scope.input,selector:scope.resource,
                settings:.object(["resources":.array([.string(scope.resource)]),"resourcePurposes":.object([:])]),
                caller:"view",scopes:F.scopes,subject:F.subject,binding:"same")
        }
    }
}
