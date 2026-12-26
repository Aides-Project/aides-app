import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupS06aTransportTests {
    func decode(_ status: Int, _ body: String) throws -> CJ {
        try LarkRegion.decode(.init(status:status,headers:["content-type":"application/json","retry-after":"75"],
                                    body:Data(body.utf8)))
    }

    @Test func statusAndProviderCode() throws {
        #expect(try decode(200,#"{"code":0,"data":{}}"#) == .object([:]))
        #expect(throws: ComponentAdapterError.invalid) { try decode(200,#"{"code":1,"code":0,"data":{}}"#) }
        #expect(throws: ComponentAdapterError.invalid) { try decode(200,#"{"code":0.0,"data":{}}"#) }
        #expect(throws: ComponentAdapterError.denied) { try decode(200,#"{"code":99991672,"data":{}}"#) }
        #expect(throws: ComponentAdapterError.denied) { try decode(403,"") }
        #expect(throws: ComponentAdapterError.conflict) { try decode(400,#"{"code":1770021}"#) }
        #expect(throws: LarkRetry(seconds:75)) { try decode(429,"") }
        #expect(throws: LarkRetry(seconds:75)) { try decode(503,"") }
    }

    @Test func backoffAndRecovery() async throws {
        let gate = LarkGate(), generation = UUID(), now = ContinuousClock.now
        await gate.delay(generation,seconds:75,now:now)
        await #expect(throws: LarkRetry(seconds:70)) { try await gate.check(generation,now:now + .seconds(5)) }
        try await gate.check(UUID(),now:now)
        try await gate.check(generation,now:now + .seconds(75))
        let unexpected: LarkAPI.Tables = { _,_ in throw ComponentAdapterError.invalid }
        let limited = try FeishuFixture.api("search") { _,_,_ in throw LarkRetry(seconds:75) }
        let failure = try await limited.read(tables:unexpected)
        #expect(failure["status"] == .string("rateLimited") && failure["retryAfter"] == .int(75))
        for error in [ServiceTransportError.timeout,.connection] {
            let offline = try FeishuFixture.api("search") { _,_,_ in throw error }
            #expect(try await offline.read(tables:unexpected)["status"] == .string("offline"))
        }
        let online = try FeishuFixture.api("search") { _,path,_ in
            if path.last == "user_info" { return .object(["open_id":.string("ou_123"),"tenant_key":.string("tenant")]) }
            return FeishuFixture.files([])
        }
        #expect(try await online.read(tables:unexpected)["status"] == .string("empty"))
    }
}
