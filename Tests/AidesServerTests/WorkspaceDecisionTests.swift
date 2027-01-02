#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct WorkspaceDecisionTests {
    @Test func modelReviewAndReceiptAreScopedToTheirRoles() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await ModelHostTests.Fixture(root)
        let model = ModelProfile(name:"Demo",kind:.mock,endpoint:"",model:"translation-fixture")
        try await f.service.store.update { $0.app.models.append(model) }
        let gateway = OperationGateway(registry:ComponentRegistry(workspace:f.service.host.directory))
        let input: [String:CJ] = ["model":.id(model.id),"destination":.string("local"),
            "glossary":.array([.object(["source":.string("Welcome"),"target":.string("欢迎")])])]
        func act(_ id:UUID, _ actor:UUID, _ fields:[String:CJ]) async throws -> CJ {
            let args:[String:CJ] = ["action":.string("approve"),"binding":.id(f.page.id),"area":.id(f.page.area),
                "version":.int(f.page.version),"approval":.id(id),"hostCapabilities":HostCapability.advertisement]
            return try await gateway.manage(.object(args.merging(fields){ _,v in v }),device:actor,service:f.service)
        }
        let id = UUID(), origin = f.device.id, peer = f.other.id
        let question = try await f.call(id,changes:input)
        #expect(question["pickup"] == .bool(true))
        let explicit: [String:CJ] = ["inspect":.bool(true)]
        let pickup: [String:CJ] = ["pickup":.bool(true)]
        let state = await f.service.store.snapshot()
        let shared = try state.componentPending(area:f.page.area,device:peer)
        let item = try #require(shared["items"]?.list.first)
        #expect(item["status"] == .string("waiting") && item["binding"] == .id(f.page.id))
        #expect(item["originDevice"] == nil && item["id"] == nil && item["summary"] == nil)
        #expect(!String(decoding:try JSONEncoder().encode(shared),as:UTF8.self).contains("Welcome"))
        #expect(try await act(id,origin,pickup)["status"] == .string("waiting"))
        await #expect(throws:(any Error).self) { try await act(id,UUID(),explicit) }
        await #expect(throws:(any Error).self) { try await act(id,peer,["workspaceID":.id(UUID()),"inspect":.bool(true)]) }
        await #expect(throws:(any Error).self) { try await act(id,peer,["allow":.bool(true)]) }
        let inspection = try await act(id,peer,explicit)
        #expect(inspection["review"] == question["review"])
        let digest = try #require(inspection["reviewDigest"])
        let allow:[String:CJ] = ["allow":.bool(true),"reviewDigest":digest]
        await #expect(throws:(any Error).self) { try await act(id,origin,allow) }
        await #expect(throws:(any Error).self) { try await act(id,peer,["allow":.bool(true),"pickup":.bool(true)]) }
        let response = try await act(id,peer,allow)
        #expect(response["status"] == .string("ok") && response["data"] == nil)
        await #expect(throws:(any Error).self) { try await act(id,peer,allow) }
        await #expect(throws:(any Error).self) { try await act(id,peer,pickup) }
        let complete = await f.service.store.snapshot()
        #expect(complete.app.metrics.requests == 1)
        #expect(complete.components.receipts[id]?["device"]?.uuid == origin)
        #expect(complete.components.receipts[id]?["approver"]?.uuid == peer)
        #expect(complete.context.pageResults[id] != nil)
        let disk = String(decoding:try complete.workspaceSnapshot(),as:UTF8.self)
        #expect(!disk.contains("欢迎") && !disk.contains("Welcome"))
        let result = try await act(id,origin,pickup)
        #expect(result["data"]?["items"]?.list.first?["text"] == .string("欢迎 {{person}}"))
        #expect(try await act(id,origin,pickup)["data"] == nil)
        #expect(await f.service.store.snapshot().app.metrics.requests == 1)
        let second = UUID()
        _ = try await f.call(second,changes:input)
        await #expect(throws:(any Error).self) { try await act(second,peer,allow) }
        let review = try await act(second,peer,explicit)
        let deny:[String:CJ] = ["allow":.bool(false),"reviewDigest":try #require(review["reviewDigest"])]
        #expect(try await act(second,peer,deny)["status"] == .string("denied"))
        await #expect(throws:(any Error).self) { try await act(second,origin,["allow":.bool(true)]) }
        #expect(try await act(second,origin,pickup)["status"] == .string("denied"))
        let third = UUID()
        _ = try await f.call(third,changes:input)
        let reviewed = try await act(third,peer,explicit)
        let accept:[String:CJ] = ["allow":.bool(true),"reviewDigest":try #require(reviewed["reviewDigest"])]
        try await f.service.store.update { state in
            state.app.devices.removeAll { $0.id == origin }
            state.revokePendingDecisions(by:origin)
            state.revise()
        }
        await #expect(throws:(any Error).self) { try await act(third,peer,accept) }
        let revoked = await f.service.store.snapshot()
        #expect(revoked.context.modelApprovals.isEmpty && revoked.app.metrics.requests == 1)
    }
}
#endif
