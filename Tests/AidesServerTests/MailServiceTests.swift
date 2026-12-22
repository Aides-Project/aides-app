#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct MailPeer {
    let base:HostRequest
    let transport:ServiceTransport

    init(_ session:ServiceSession) {
        base = session.request
        transport = session.transport
    }

    func request(_ op:String,_ input:[String:CJ],caller:String = "view",id:UUID = UUID()) throws -> HostRequest {
        let route = try #require(ServiceHost.adapters.flatMap { $0.routes }.first {
            $0.profile == base.profile && $0.operation == op
        })
        let execution:CJ = .object(["adapter":.string("host"),"version":.int(1),"capability":.string("service"),
            "action":.string(route.action),"profile":.object(["id":.string(route.profile)])])
        let effects = route.action == "send" ? "create":route.action
        let operation:CJ = .object(["id":.string(op),"execution":execution,"connection":.string(route.profile),
            "availability":.array([.string(caller)]),"effects":.array([.string(effects),.string("outbound")]),
            "output":.object(["properties":.object(["contentPreview":.object(["type":.string("object")])])])])
        return HostRequest(input:.object(input),operation:operation,execution:execution,settings:base.settings,
            action:route.action,capability:"service",caller:caller,profile:route.profile,binding:base.binding,
            device:base.device,id:id,target:base.target,directory:nil,host:base.host,store:base.store,selector:nil,
            localModel:nil,conditional:nil,check:base.check,credential:{ nil })
    }

    func call(_ op:String,_ input:[String:CJ] = [:],caller:String = "view",id:UUID = UUID()) async throws -> CJ {
        let value = try request(op,input,caller:caller,id:id)
        if value.action != "read" {
            try await base.store.update { $0.components.receipts[id] = .object(["status":.string("dispatching")]) }
        }
        return try await ServiceHost.execute(value,transport:transport)
    }
}

struct MailServiceTests {
    @Test func trustedIMAPRoutes() async throws {
        try await IMAPTests().loopback { peer in
            let scopes:Set<String> = ["mail.list","mail.body","mail.organize","mail.trash","mail.agent"]
            let first = try await MailPeer(peer.client(scopes:scopes).session)
            let second = try await MailPeer(peer.client(scopes:scopes,profile:"icloud",endpoint:nil).session)
            let list = try await first.call("folders")
            #expect(list["items"]?.list.count == 5)
            let sent = try await second.call("inbox")
            #expect(sent["items"]?.list.count == 3)
            let inbox = try await first.call("inbox",["unread":.bool(true)])
            let row = try #require(inbox["items"]?.list.first)
            let pin:[String:CJ] = ["id":try #require(row["id"]),"version":try #require(row["version"])]
            #expect(try await first.call("thread",pin)["items"]?.list.count == 1)
            #expect(try await first.call("open",pin)["contentPreview"] != nil)
            let count = peer.calls.count
            await #expect(throws:ComponentAdapterError.denied) { try await second.call("open",pin) }
            await #expect(throws:ComponentAdapterError.denied) { try await first.call("find",["unread":.bool(true)],caller:"agent") }
            #expect(peer.calls.count == count)
            try peer.mode("reset")
            await #expect(throws:ComponentAdapterError.conflict) { try await first.call("open",pin) }
            try peer.mode("normal")
            let archive = try await first.call("change",pin.merging(["change":.string("archive")]) { $1 })
            #expect(archive["status"] == .string("verified") && archive["id"] != pin["id"])
            #expect(peer.calls.filter { $0 == "MOVE" }.count == 1)
            try await first.base.store.update { $0.components.connections = [:] }
            await #expect(throws:ComponentAdapterError.denied) { try await first.call("inbox") }
            #expect(try await second.call("folders")["status"] == .string("ok"))
        }
    }
}
#endif
