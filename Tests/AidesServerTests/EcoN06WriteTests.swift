import AidesCore
import Foundation
import Testing
@testable import AidesServer

private actor TodoistSim {
    typealias F = TodoistFixture
    let old: CJ
    let saved: CJ
    let mode: String
    var bodies = [CJ]()
    var posts = [[String]]()

    init(_ old: CJ, _ saved: CJ, mode: String) {
        self.old = old
        self.saved = saved
        self.mode = mode
    }

    func request(_ path: [String], _ query: [URLQueryItem], _ body: CJ?) throws -> CJ {
        if path == ["user"] { return F.user }
        if path == ["projects","a"] { return F.project("a") }
        if path == ["projects","b"] { return F.project("b", role:mode == "readonly" ? "READ_ONLY" : "ADMIN") }
        if let body {
            bodies.append(body)
            posts.append(path)
            if mode == "lost" { throw ComponentAdapterError.unknown }
            if path == ["comments"] { return .object(["id":.string("note")]) }
            return saved
        }
        if mode == "revoked" && !bodies.isEmpty { throw ComponentAdapterError.denied }
        if path == ["comments"] {
            #expect(query.contains(.init(name:"task_id",value:"t")))
            return .object(["results":.array([.object([
                "id":.string("note"), "content":.string("review"), "posted_uid":.string("42"), "is_deleted":.bool(false)
            ])]), "next_cursor":.null])
        }
        guard path == ["tasks","t"] else { throw ComponentAdapterError.invalid }
        return bodies.isEmpty ? old : saved
    }
}

struct EcoN06WriteTests {
    typealias F = TodoistFixture
    private func prepare(_ op: String, old: CJ = F.task(), saved: CJ = F.task(),
                         fields: [String:String] = [:], mode: String = "") throws -> (TodoistAPI,TodoistSim) {
        let sim = TodoistSim(old,saved,mode:mode)
        let read = try F.api("tasks") { _,_,_ in .null }
        var args = fields
        if op == "create" {
            args["projectVersion"] = try read.stamp(F.project("a"))
        } else {
            args["id"] = "t"
            args["version"] = try read.stamp(old)
            args["previous"] = "Paper"
        }
        let api = try F.api(op,input:args,generation:mode == "newAccount" ? UUID() : F.generation) {
            try await sim.request($0,$1,$2)
        }
        return (api,sim)
    }

    @Test func taskCreateAndEdit() async throws {
        let (create,sim) = try prepare("create",fields:[
            "title":"Paper","priority":"P1","schedule":"time","due":"2025-01-01T08:00:00+08:00","labels":"lab"])
        #expect(try await create.write()["status"] == .string("verified"))
        #expect(await sim.posts == [["tasks"]])
        #expect(await sim.bodies == [.object(["project_id":.string("a"),"content":.string("Paper"),"priority":.int(4),
                                              "due_datetime":.string("2025-01-01T00:00:00Z"),"labels":.array([.string("lab")])])])
        let (edit,changes) = try prepare("edit",fields:["priority":"P1"])
        _ = try await edit.write()
        #expect(await changes.bodies == [.object(["priority":.int(4)])])
        let (invalid,noop) = try prepare("edit",fields:["schedule":"day","due":"2025-02-29"])
        await #expect(throws: ComponentAdapterError.invalid) { try await invalid.write() }
        #expect(await noop.posts.isEmpty)
    }

    @Test func projectRoleGenerationAndLostAcknowledgement() async throws {
        let fields = ["destination":"b"]
        let (api,sim) = try prepare("move",saved:F.task(project:"b"),fields:fields)
        #expect(try await api.write()["resource"] == .string("b"))
        #expect(await sim.bodies == [.object(["project_id":.string("b")])])
        for mode in ["readonly","newAccount","lost","revoked"] {
            let (api,sim) = try prepare("move",saved:F.task(project:"b"),fields:fields,mode:mode)
            await #expect(throws: ComponentAdapterError.self) { try await api.write() }
            #expect(await sim.posts.count == (["lost","revoked"].contains(mode) ? 1 : 0))
        }
    }

    @Test func completedRecurringAndReopened() async throws {
        let old = F.task(recurring:true)
        let next = F.task(due:"2025-01-02T00:00:00Z",recurring:true)
        let (advance,sim) = try prepare("close",old:old,saved:next)
        let saved = try await advance.write()
        #expect(saved["items"]?.list.first?["due"] == .string("2025-01-02T00:00:00Z"))
        #expect(await sim.posts == [["tasks","t","close"]])
        let (stale,_) = try prepare("close",old:old,saved:old)
        await #expect(throws: ComponentAdapterError.unknown) { try await stale.write() }
        let (reopen,reopenSim) = try prepare("reopen",old:F.task(done:true))
        _ = try await reopen.write()
        #expect(await reopenSim.posts == [["tasks","t","reopen"]])
    }

    @Test func verifyCommentInSameThread() async throws {
        let (comment,sim) = try prepare("comment",fields:["message":"review"])
        let saved = try await comment.write()
        #expect(saved["items"]?.list.first?["comment"] == .string("note"))
        #expect(await sim.bodies == [.object(["task_id":.string("t"),"content":.string("review")])])
    }
}
