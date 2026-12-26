import AidesCore
import Foundation
import Testing
@testable import AidesServer

private actor LinearReplay {
    var responses: [CJ]
    var writes = [CJ]()
    init(_ responses: [CJ]) { self.responses = responses }
    func send(_ command: ServiceCommand) throws -> CJ {
        switch command {
        case .graphql: break
        case .graphqlMutation(_, let variables): writes.append(variables)
        default: throw ComponentAdapterError.denied
        }
        guard !responses.isEmpty else { throw ComponentAdapterError.unknown }
        return responses.removeFirst()
    }
}

struct EcoN07WriteTests {
    let id = "00000000-0000-4000-8000-000000000001"
    let state = "00000000-0000-4000-8000-000000000002"
    let new = "00000000-0000-4000-8000-000000000003"
    let old = "2026-01-01T00:00:00.000Z"
    let now = "2026-01-01T00:01:00.000Z"
    var org: CJ { .object(["id":.string(id),"name":.string("Lab")]) }
    var viewer: CJ { .object(["id":.string(id),"active":.bool(true),"app":.bool(false),"organization":org]) }
    var target: [String:CJ] {
        ["resource":.string(id+"/"+id),"id":.string(id),"key":.string("UI-2"),"version":.string(old),
         "stateId":.string(state),"assigneeId":.string(""),"priority":.string("1")]
    }
    private func api(_ replay: LinearReplay, _ extra: [String:CJ]) throws -> LinearAPI {
        let input = CJ.object(target.merging(extra,uniquingKeysWith:{ _,new in new }))
        let scope = try LinearScope(subject:id+"/"+id,selector:id+"/"+id,input:input,writing:true)
        return LinearAPI(scope:scope,input:input,send:{ try await replay.send($0) })
    }
    func team(_ key: String, _ rows: [CJ]) -> CJ {
        let page = CJ.object(["nodes":.array(rows),"pageInfo":.object(["hasNextPage":.bool(false)])])
        return .object(["viewer":viewer,"team":.object(["id":.string(id),"name":.string("UI"),
            "organization":org,"archivedAt":.null,key:page])])
    }
    func item(_ updated: Bool = false, assigned: Bool = false) -> CJ {
        .object(["id":.string(id),"identifier":.string("UI-2"),"title":.string("Check layout"),
            "team":org,"archivedAt":.null,"trashed":.bool(false),"dueDate":.null,
            "assignee":assigned ? org : .null,"cycle":.null,"project":.null,"labelIds":.array([]),
            "state":.object(["id":.string(updated ? new : state),"name":.string(updated ? "Done" : "Open")]),
            "url":.string("https://linear.app/example/issue/UI-2/check-layout"),
            "priority":.int(1),"updatedAt":.string(updated ? now : old)])
    }
    func acknowledgement(_ op: String, _ field: String, _ value: String) -> CJ {
        .object([op:.object(["success":.bool(true),field:.object(["id":.string(value)])])])
    }

    @Test func creationChecksTeamStateAndTitle() async throws {
        let choices = team("states",[.object(["id":.string(state),"name":.string("Open"),"archivedAt":.null])])
        let ack = acknowledgement("issueCreate","issue",id)
        for title in ["Check layout","Changed before verification"] {
            let replay = LinearReplay([choices,ack,team("issues",[item()])])
            let api = try api(replay,["title":.string(title),"newId":.string(id)])
            if title == "Check layout" {
                let receipt = try await api.write("create")
                #expect(receipt["status"] == .string("verified"))
            } else {
                await #expect(throws: ComponentAdapterError.unknown) { try await api.write("create") }
            }
            #expect(await replay.writes.first?["input"]?["teamId"] == .string(id))
            #expect(await replay.writes.count == 1)
        }
    }

    @Test func stateTransitionAndList() async throws {
        let choices = team("states",[.object(["id":.string(new),"name":.string("Done"),"archivedAt":.null])])
        let rows = team("issues",[item(true)])
        let ack = acknowledgement("issueUpdate","issue",id)
        let replay = LinearReplay([choices,team("issues",[item()]),ack,rows,rows])
        let input: [String:CJ] = ["field":.string("stateId"),"value":.string(new)]
        let receipt = try await api(replay,input).write("update")
        let refreshed = try await api(replay,["mode":.string("all")]).issues(blockers:false)
        #expect(receipt["status"] == .string("verified"))
        #expect(receipt["items"] == refreshed["items"])
        #expect(await replay.writes == [.object(["id":.string(id),"input":.object(["stateId":.string(new)])])])
        let stale = LinearReplay([team("states",[])])
        await #expect(throws: ComponentAdapterError.conflict) { try await api(stale,input).write("update") }
        #expect(await stale.writes.isEmpty)
    }

    @Test func concurrentAssignmentAndLostResponse() async throws {
        let changed = LinearReplay([team("issues",[item(assigned:true)])])
        let input: [String:CJ] = ["field":.string("priority"),"value":.string("2")]
        await #expect(throws: ComponentAdapterError.conflict) { try await api(changed,input).write("update") }
        #expect(await changed.writes.isEmpty)
        let lost = LinearReplay([team("issues",[item()])])
        await #expect(throws: ComponentAdapterError.unknown) { try await api(lost,input).write("update") }
        #expect(await lost.writes.count == 1)
    }

    @Test func commentReadback() async throws {
        let input: [String:CJ] = ["newId":.string(new),"body":.string("Any blockers?")]
        for (targetID, body) in [(id,"Any blockers?"),(state,"Any blockers?"),(id,"Something else")] {
            let response = CJ.object(["viewer":viewer,"comment":.object(["id":.string(new),
                "user":org,"issueId":.string(targetID),"issue":.object(["id":.string(id),"team":org]),
                "body":.string(body)])])
            let replay = LinearReplay([team("issues",[item()]),acknowledgement("commentCreate","comment",new),response])
            if targetID == id && body == "Any blockers?" {
                let receipt = try await api(replay,input).write("comment")
                #expect(receipt["status"] == .string("verified"))
            } else {
                await #expect(throws: ComponentAdapterError.unknown) { try await api(replay,input).write("comment") }
            }
            #expect(await replay.writes.count == 1)
        }
    }

    @Test func readOnlyAndMCPIsolation() throws {
        for route in EcoN07.routes where route.action != "read" {
            #expect(!route.scopes.isSubset(of:["read"]))
            #expect(!route.callers.contains("widget"))
        }
        let issue = CJ.object(["teamId":.string(id),"id":.string(new),"title":.string("Test"),
                               "identifier":.string("UI-2"),"description":.string("Private")])
        let result = CJ.object(["structuredContent":.object(["issues":.array([issue])])])
        let rows = try LinearMCP.project(result,team:id)["items"]?.arrayValue
        #expect(rows?.count == 1)
        #expect(rows?.first?["description"] == nil)
        #expect(throws: ComponentAdapterError.denied) { try LinearMCP.project(result,team:state) }
    }
}
