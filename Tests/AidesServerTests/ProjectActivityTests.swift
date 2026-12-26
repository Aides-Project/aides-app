#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ProjectActivityTests {
    @Test(arguments: [false,true])
    func discoverReviewAndCollectInOriginalProject(reverse: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let project = UUID(), sibling = UUID()
        // Intentionally the same page and names in both projects. A live
        // binding is necessary, but cannot identify the original project.
        let f = try await AppleHostFixture(root, projects:[project,sibling])
        try await f.register()
        let origin = reverse ? f.origin.id : f.host.id
        let actor = reverse ? f.executor.id : f.origin.id
        let gateway = OperationGateway(registry:ComponentRegistry(workspace:f.service.host.directory))
        func feed(_ action:String, _ scope:CJ?) async throws -> CJ {
            var fields: [String:CJ] = ["area":.id(f.page.area),"action":.string(action)]
            fields["project"] = scope
            return try await gateway.manage(.object(fields),device:actor,service:f.service)
        }
        let scope = CJ.id(project)
        #expect(try await feed("catalog",scope)["projectActivity"] == .bool(true))
        await #expect(throws:(any Error).self) { try await f.send("create",device:origin) }
        #expect(try await f.send("create",fields:["project":scope],device:origin)["status"] == .string("waiting"))
        for action in ["activity","receipts"] {
            #expect(try await feed(action,nil)["items"] == .array([]))
            #expect(try await feed(action,.id(sibling))["items"] == .array([]))
            await #expect(throws:(any Error).self) { try await feed(action,.id(UUID())) }
            await #expect(throws:(any Error).self) { try await feed(action,.null) }
        }
        let activity = try await feed("activity",scope)
        let item = try #require(activity["items"]?.list.first)
        #expect(item["needsReview"] == .bool(true) && item["summary"] == .string("create"))
        #expect(item["project"] == scope && item["originDevice"] == .id(origin))
        #expect(item["review"] == .null && item["reviewDigest"] == nil)
        #expect(!String(decoding:try JSONEncoder().encode(activity),as:UTF8.self).contains("Private test input"))
        let id = try item.identifier("id")
        let waiting = await f.service.store.snapshot()
        let expired = try waiting.projectedReceipts(area:f.page.area,device:actor,project:project,
                                                    now:Date.now.addingTimeInterval(301))
        #expect(expired["items"] == .array([]))
        await #expect(throws:(any Error).self) {
            try await f.send("approve",id:id,fields:["project":.id(sibling),"inspect":.bool(true)],device:actor)
        }
        let inspect = try await f.send("approve",id:id,fields:["project":scope,"inspect":.bool(true)],device:actor)
        #expect(inspect["summary"]?.text.contains("Private test input") == true)
        let proof = try #require(inspect["reviewDigest"])
        let allow: [String:CJ] = ["project":scope,"allow":.bool(true),"reviewDigest":proof]
        await #expect(throws:(any Error).self) { try await f.send("approve",id:id,fields:allow,device:origin) }
        let approval = Task { try await f.send("approve",id:id,fields:allow,device:actor) }
        defer { approval.cancel() }
        let lease = try await f.claim()
        let execution = try #require(lease.invocation)
        #expect(execution.project == project && execution.approver == actor)
        #expect(execution.origin == origin && execution.target == f.executor.id)
        let output = CJ.object(["ok":.bool(true)])
        _ = try await f.receive(.complete,ticket:lease,result:AppleResult(value:output))
        #expect(try await approval.value == .object(["status":.string("ok")]))
        #expect(try await feed("activity",scope)["recent"]?.list.first?["id"] == .id(id))
        #expect(try await feed("activity",nil)["recent"] == .array([]))
        #expect(try await feed("activity",.id(sibling))["recent"] == .array([]))
        let pickup: [String:CJ] = ["project":scope,"pickup":.bool(true)]
        await #expect(throws:(any Error).self) { try await f.send("approve",id:id,fields:pickup,device:actor) }
        #expect(try await f.send("approve",id:id,fields:pickup,device:origin)["data"] == output)
        #expect(try await f.send("approve",id:id,fields:pickup,device:origin)["data"] == nil)
        #expect(try await f.receive(.poll).ticket == nil)
    }

    @Test func competingReviewsAndRevokedSource() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let project = UUID(), scope = CJ.id(project)
        let f = try await AppleHostFixture(root,projects:[project])
        try await f.register()
        func review(_ id:UUID, _ actor:UUID) async throws -> CJ {
            let reply = try await f.send("approve",id:id,fields:["inspect":.bool(true),"project":scope],device:actor)
            return try #require(reply["reviewDigest"])
        }
        @Sendable func deny(_ id:UUID, _ actor:UUID, _ digest:CJ) async -> CJ? {
            try? await f.send("approve",id:id,fields:["project":scope,"allow":.bool(false),
                "reviewDigest":digest],device:actor)
        }
        let id = UUID()
        _ = try await f.send("create",id:id,fields:["project":scope])
        let a = try await review(id,f.host.id)
        let b = try await review(id,f.executor.id)
        async let first = deny(id,f.host.id,a)
        async let next = deny(id,f.executor.id,b)
        let results = await [first,next]
        #expect(results.compactMap { $0?["status"] } == [.string("denied")])
        let fresh = UUID()
        _ = try await f.send("create",id:fresh,fields:["project":scope])
        let proof = try await review(fresh,f.host.id)
        let approval = Task { try await f.send("approve",id:fresh,
            fields:["project":scope,"allow":.bool(true),"reviewDigest":proof],device:f.host.id) }
        defer { approval.cancel() }
        let lease = try await f.claim(started:false)
        try await f.service.store.update { $0.components.settings[f.binding.id] = nil }
        await #expect(throws:(any Error).self) { try await f.receive(.check,ticket:lease) }
        #expect(try await approval.value["status"] != .string("ok"))
        let final = await f.service.store.snapshot()
        #expect(try final.projectedReceipts(area:f.page.area,device:f.host.id,project:project)["items"] == .array([]))
        #expect(try await f.receive(.poll).ticket == nil)
    }
}
#endif
