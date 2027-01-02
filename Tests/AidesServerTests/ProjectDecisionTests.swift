#if DEBUG
import AidesCore
import Foundation
import Testing
import Vapor
@testable import AidesServer

struct ProjectDecisionTests {
    @Test func authenticatedPageConfirmationStaysReadOnly() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await AppleHostFixture(root)
        try await f.register()
        let origin = try await f.service.pair(code: f.service.host.createInvite(), name: "Twin")
        let reviewer = try await f.service.pair(code: f.service.host.createInvite(), name: "Twin")
        let app = try await Application.make(.testing)
        do {
            configureRoutes(app, service: f.service)
            func post(_ action: String, _ peer: PairingResult, _ fields: [String:CJ] = [:],
                      expecting status: HTTPResponseStatus = .ok) async throws -> CJ {
                var data = fields
                data["action"] = .string(action)
                data["area"] = .id(f.page.area)
                let reply = try await WorkspaceSessionTests.send(app, .POST, "/api/v1/components/manage",
                    token: peer.token, body: AppJSON.encoder().encode(data))
                try #require(reply.status == status)
                guard status == .ok else { return .null }
                return try JSONDecoder().decode(CJ.self, from: #require(reply.body.data))
            }
            let request = try await f.send("create", device: origin.deviceID)
            let id = try request.identifier("approval")
            let scope: [String:CJ] = ["workspaceID": .id(f.workspace)]
            let key: [String:CJ] = ["workspaceID": .id(f.workspace), "approval": .id(id),
                                   "binding": .id(f.page.id), "version": .int(f.page.version)]
            for action in ["activity", "receipts"] {
                _ = try await post(action, reviewer, expecting: .conflict)
            }
            let warnings = try await post("componentPending", reviewer, scope)
            #expect(warnings["items"]?.list.first?["binding"] == .id(f.page.id))
            #expect(warnings["items"]?.list.first?["id"] == nil)
            _ = try await post("pageStatus", origin, key, expecting: .conflict)
            var inspect = key
            inspect["hostCapabilities"] = HostCapability.advertisement
            inspect["inspect"] = .bool(true)
            let review = try await post("approve", reviewer, inspect)
            #expect(review["review"] == request["review"])
            var deny = inspect
            deny["inspect"] = nil
            deny["allow"] = .bool(false)
            deny["reviewDigest"] = .string(try review.field("reviewDigest"))
            let result = try await post("approve", reviewer, deny)
            #expect(result == .object(["status": .string("denied")]))
            let before = await f.service.store.snapshot()
            #expect(try await post("pageStatus", origin, key) == result)
            #expect(try await post("pageStatus", reviewer, key) == result)
            #expect(try await post("componentPending", reviewer, scope) == .object(["items": .array([])]))
            let after = await f.service.store.snapshot()
            #expect(before.app.revision == after.app.revision && before.components.receipts == after.components.receipts)
            #expect(try await f.receive(.poll).ticket == nil)
            _ = try await f.service.revoke(origin.deviceID, deviceID: reviewer.deviceID)
            _ = try await post("pageStatus", origin, key, expecting: .unauthorized)
            _ = try await post("pageStatus", reviewer, key, expecting: .conflict)
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    @Test(arguments: [false,true])
    func reviewAndCollectInOriginalProject(reverse: Bool) async throws {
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
        func manage(_ action: String, _ scope: CJ?, fields: [String:CJ] = [:], device: UUID? = nil) async throws -> CJ {
            var data: [String:CJ] = ["area":.id(f.page.area),"action":.string(action)]
            data["project"] = scope
            if action == "pageStatus" || action == "componentPending" { data["workspaceID"] = .id(f.workspace) }
            data.merge(fields) { _, replacement in replacement }
            return try await gateway.manage(.object(data),device:device ?? actor,service:f.service)
        }
        let scope = CJ.id(project)
        let catalog = try await manage("catalog", scope)
        #expect(catalog["activity"] == nil && catalog["projectActivity"] == nil)
        await #expect(throws:(any Error).self) { try await f.send("create",device:origin) }
        let created = try await f.send("create",fields:["project":scope],device:origin)
        #expect(created["status"] == .string("waiting"))
        let id = try created.identifier("approval")
        let key: [String:CJ] = ["binding":.id(f.page.id),"version":.int(f.page.version),"approval":.id(id)]
        let waiting = await f.service.store.snapshot()
        for action in ["activity","receipts"] {
            await #expect(throws:(any Error).self) { try await manage(action, nil) }
            await #expect(throws:(any Error).self) { try await manage(action, scope) }
        }
        #expect(try await manage("componentPending",nil)["items"] == .array([]))
        #expect(try await manage("componentPending",.id(sibling))["items"] == .array([]))
        await #expect(throws:(any Error).self) { try await manage("componentPending",.id(UUID())) }
        await #expect(throws:(any Error).self) { try await manage("componentPending",.null) }
        await #expect(throws:(any Error).self) {
            try await manage("componentPending",scope,fields:["workspaceID":.id(UUID())])
        }
        let pending = try await manage("componentPending",scope)
        let time = try #require(waiting.components.receipts[id]?["timestamp"]?.intValue)
        #expect(pending == .object(["items":.array([.object(["status":.string("waiting"),"project":scope,
            "area":.id(f.page.area),"binding":.id(f.page.id),"version":.int(f.page.version),"expires":.int(time + 300)])])]))
        let expired = try waiting.componentPending(area:f.page.area,device:actor,project:project,
                                                    now:Date.now.addingTimeInterval(301))
        #expect(expired["items"] == .array([]))
        await #expect(throws:(any Error).self) { try await manage("pageStatus",scope,fields:key,device:origin) }
        let after = await f.service.store.snapshot()
        #expect(waiting.contextRevision == after.contextRevision && waiting.app.revision == after.app.revision)
        #expect(waiting.components.receipts == after.components.receipts)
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
        #expect(try await manage("componentPending",scope)["items"] == .array([]))
        let confirmed = CJ.object(["status":.string("ok")])
        #expect(try await manage("pageStatus",scope,fields:key,device:origin) == confirmed)
        #expect(try await manage("pageStatus",scope,fields:key) == confirmed)
        let witness = reverse ? f.host.id : f.executor.id
        await #expect(throws:(any Error).self) { try await manage("pageStatus",scope,fields:key,device:witness) }
        await #expect(throws:(any Error).self) { try await manage("pageStatus",nil,fields:key) }
        await #expect(throws:(any Error).self) { try await manage("pageStatus",.id(sibling),fields:key) }
        let invalid: [String:CJ] = ["workspaceID":.id(UUID()), "area":.id(UUID()), "binding":.id(UUID()),
                                 "version":.int(f.page.version + 1), "approval":.id(UUID()), "pickup":.bool(true)]
        for (field, value) in invalid {
            var replaced = key
            replaced[field] = value
            await #expect(throws:(any Error).self) { try await manage("pageStatus",scope,fields:replaced) }
        }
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
        #expect(try final.componentPending(area:f.page.area,device:f.host.id,project:project)["items"] == .array([]))
        #expect(try await f.receive(.poll).ticket == nil)
    }
}
#endif
