#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct IMAPAttachmentTests {
    @Test func isolateParts() async throws {
        try await IMAPTests().loopback { peer in
            try peer.mode("attachment")
            let service = try await MailPeer(peer.client(scopes:["mail.list","mail.body","mail.attachment"]).session)
            let list = try await service.call("inbox")
            let row = try #require(list["items"]?.list.first)
            let pin:[String:CJ] = ["id":try #require(row["id"]),"version":try #require(row["version"])]
            let read = try await service.call("open",pin)
            let projection = String(decoding:try JSONEncoder().encode(read),as:UTF8.self)
            #expect(projection.contains("Hello") && !projection.contains("SECRET") && !projection.contains("agenda.txt"))

            // Gateway-facing H1 routes belong to the shared attachment adapter.
            // Verify these trusted provider callbacks independently.
            func session(_ token:CJ? = nil) async throws -> ServiceSession {
                let op = token == nil ? "attachments":"attachmentpreview"
                let base = service.base
                var fields = pin
                fields["attachment"] = token
                let route = ServiceRoute(profile:"imap",operation:op,action:"read",origin:"https://imap.invalid",
                    endpoint:.specialized,methods:["appPassword"],scopes:["mail.attachment"],callers:["view"],
                    inputs:Set(fields.keys),requiresResource:false)
                let execution:CJ = .object(["adapter":.string("host"),"version":.int(1),"capability":.string("service"),
                    "action":.string("read"),"profile":.object(["id":.string("imap")])])
                let definition:CJ = .object(["id":.string(op),"execution":execution,"connection":.string("imap"),
                    "availability":.array([.string("view")]),"effects":.array([.string("read"),.string("outbound")])])
                let request = HostRequest(input:.object(fields),operation:definition,execution:execution,settings:base.settings,
                    action:"read",capability:"service",caller:"view",profile:"imap",binding:base.binding,
                    device:base.device,id:UUID(),target:base.target,directory:nil,host:base.host,store:base.store,selector:nil,
                    localModel:nil,conditional:nil,check:base.check,credential:{ nil })
                return try await route.authorize(request,transport:peer.transport)
            }
            let rows = try await IMAPService.attachmentRows(session())
            let token = try #require(rows["items"]?.list.first?["attachment"])
            let copy = try await IMAPService.attachmentBytes(session(token))
            #expect(copy.name == "agenda.txt" && copy.data == Data("SECRET".utf8))
            try peer.mode("changed")
            await #expect(throws:ComponentAdapterError.conflict) {
                try await IMAPService.attachmentBytes(session(token))
            }
        }
    }
}
#endif
