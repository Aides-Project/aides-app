#if DEBUG
import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

extension FastmailTests {
    func exerciseCompose(_ peer: Peer, host: AidesServer.Host, service: AidesService, page:ComponentBinding, device:UUID,
                         delivery: ComponentDelivery) async throws {
        var current = service
        func call(_ op:String,_ input:[String:CJ] = [:],key:UUID = UUID(),allow:Bool = true) async throws -> CJ {
            try await current.invokePage(.object([
                "action":.string(op == "approve" ? "approve" : "invoke"),"approval":.id(key),"allow":.bool(allow),
                "binding":.id(page.id),"area":.id(page.area),"version":.int(page.version),
                "hostCapabilities":HostCapability.advertisement,"presentationVersion":.int(4),
                "readOnly":.bool(["identities","filelist","inbox","localdrafts"].contains(op)),
                "operation":.string(op),"input":.object(input),"requestID":.id(key)
            ]),device:device,delivery:delivery)
        }
        func run(_ op:String,_ input:[String:CJ] = [:],key:UUID = UUID()) async throws -> CJ {
            let response = try await call(op,input,key:key)
            if response["status"] == .string("waiting") {
                if op == "send" {
                    let summary = try response.field("summary")
                    let sender = try CJ.object(input).field("from")
                    #expect(summary.contains("SEND · " + sender))
                    #expect(summary.contains("Bcc: private@example.net"))
                    #expect(summary.contains("Agenda.txt (10 bytes)"))
                    #expect(summary.contains("final body"))
                    #expect(summary.contains("Reply-To: reply@example.net"))
                }
                return try #require(try await call("approve",key:key)["data"])
            }
            return try #require(response["data"])
        }
        func submissions() throws -> Int {
            try String(contentsOf:peer.root.appending(path:"calls"),encoding:.utf8)
                .split(separator:"\n").filter { $0 == "EmailSubmission/set" }.count
        }

        let identities = try await run("identities")
        let senders = try #require(identities["items"]?.list)
        #expect(senders.compactMap { $0["from"]?.stringValue } == ["me@example.net", "support@example.net"])
        let identity = try #require(senders.first?["identity"])
        let alias = try #require(senders.last?["identity"])
        #expect(identity != alias)
        let row = try #require(try await run("inbox")["items"]?.list.first)
        let reply = try await run("compose",["mode":.string("replyAll"),"from":.string("me@example.net"),
            "id":try #require(row["id"]),"version":try #require(row["version"])])
        #expect(reply["cc"] == .string("friend@example.net"))
        #expect(reply["to"] == .string("reply@example.net"))
        #expect(reply["bcc"] == .string(""))
        #expect(reply["body"]?.text.contains("evil") == false)
        var fields = try #require(reply.objectValue)
        fields.removeValue(forKey:"status")
        fields["body"] = .string("final body")
        fields["bcc"] = .string("private@example.net")
        let before = try Data(contentsOf:peer.root.appending(path:"calls"))
        let local = try await run("localdraft",fields.merging(["local":.string(""),"revision":.string("")]) { _,v in v })
        let list = try await run("localdrafts")
        #expect(list["items"]?.list.first?["local"] == local["local"])
        let saved = try await run("localopen",["local":try #require(local["local"]),"revision":try #require(local["revision"])])
        #expect(saved["body"] == fields["body"])
        #expect(saved["bcc"] == fields["bcc"])
        #expect(try Data(contentsOf:peer.root.appending(path:"calls")) == before)

        let file = try #require(try await run("filelist",["resource":.string("attachments")])["items"]?.list.first)
        var request: [String:CJ] = ["resource":.string("attachments"),"handle":try #require(file["handle"])]
        let inspected = try await run("fileinspect",request)
        request["name"] = inspected["name"]
        request["digest"] = inspected["digest"]
        let attached = try await run("attach",request)
        fields["attachments"] = attached["attachment"]
        let draftID = UUID()
        let draft = try await run("draft",fields,key:draftID)
        #expect(draft["status"] == .string("verified"))
        #expect(try submissions() == 0)
        let reopened = try await run("reopen",["id":try #require(draft["id"]),"version":try #require(draft["version"])])
        #expect(reopened["body"] == fields["body"])
        func sendInput(_ item:CJ) throws -> [String:CJ] {
            var input = try #require(item.objectValue)
            input.removeValue(forKey:"status")
            input["identity"] = identity
            return input
        }
        let send = try sendInput(reopened)
        await #expect(throws:(any Error).self) { try await call("send",send,key:draftID) }
        let denied = UUID()
        _ = try await call("send",send,key:denied)
        #expect(try await call("approve",key:denied,allow:false)["status"] == .string("denied"))
        let changed = send.merging(["body":CJ.string("final body, edited")]) { _,v in v }
        await #expect(throws:ComponentAdapterError.conflict) { try await run("send",changed) }
        for scenario in ["body","identity","file","origin"] {
            let pending = UUID()
            _ = try await call("send",send,key:pending)
            try peer.scenario("compose-" + scenario)
            await #expect(throws:ComponentAdapterError.conflict) { try await call("approve",key:pending) }
            try peer.scenario("compose")
        }
        #expect(try submissions() == 0)
        try peer.scenario("compose-rejected")
        #expect(try await run("send",send)["status"] == .string("rejected"))
        try peer.scenario("compose")
        let result = try await run("send",send)
        #expect(result["status"] == .string("verified") && result["filed"] == .bool(true))
        #expect(try submissions() == 2)

        let other = try sendInput(try await run("draft",fields))
        try peer.scenario("compose-unfiled")
        let partial = try await run("send",other)
        #expect(partial["status"] == .string("accepted") && partial["filed"] == .bool(false))
        await #expect(throws:ComponentAdapterError.conflict) { try await run("send",other) }
        #expect(try submissions() == 3)
        for scenario in ["unknown","lost"] {
            let next = try sendInput(try await run("draft",fields))
            let operation = UUID()
            try peer.scenario("compose-" + scenario)
            await #expect(throws:ComponentAdapterError.unknown) { try await run("send",next,key:operation) }
            let count = try submissions()
            #expect(try await call("send",next,key:operation)["status"] == .string("unknown"))
            try peer.scenario("compose")
            current = try await AidesService(host:host)
            #expect(try await call("send",next,key:operation)["status"] == .string("unknown"))
            let receipt = try await run("reconcile",["operation":.id(operation)])
            #expect(receipt["status"] == .string(scenario == "unknown" ? "unknown" : "verified"))
            await #expect(throws:ComponentAdapterError.conflict) { try await run("send",next) }
            #expect(try submissions() == count)
        }
        #expect(try submissions() == 5)
        let delayed = try sendInput(try await run("draft",fields))
        try peer.scenario("compose-future")
        let scheduled = try await run("send",delayed)
        #expect(scheduled["filed"] == .bool(true))
        #expect(scheduled["status"] == .string("accepted"))
        current = try await AidesService(host:host)
        #expect(try await run("reconcile")["status"] == .string("accepted"))
        #expect(try submissions() == 6)
        // The same mailbox can offer multiple From identities. A main
        // address pin must never authorize a draft from the alias.
        var aliasFields = fields
        aliasFields["from"] = .string("support@example.net")
        try peer.scenario("compose")
        var aliasSend = try sendInput(try await run("draft", aliasFields))
        await #expect(throws:ComponentAdapterError.conflict) { try await run("send",aliasSend) }
        aliasSend["identity"] = alias
        let pending = UUID()
        _ = try await call("send",aliasSend,key:pending)
        try peer.scenario("compose-removed")
        await #expect(throws:ComponentAdapterError.conflict) { try await call("approve",key:pending) }
        #expect(try submissions() == 6)
        try peer.scenario("compose")
        let aliasResult = try await run("send",aliasSend)
        #expect(aliasResult["status"] == .string("verified") && aliasResult["filed"] == .bool(true))
        #expect(try submissions() == 7)
        let privateRows = try JSONEncoder().encode(await current.store.snapshot().components.mail?.submissions)
        let journal = String(decoding:privateRows,as:UTF8.self)
        #expect(!journal.contains("@example.net") && !journal.contains("final body") && !journal.contains("Agenda.txt"))
        let localAgain = try await run("localopen",["local":try #require(local["local"]),"revision":try #require(local["revision"])])
        #expect(localAgain["bcc"] == fields["bcc"])
    }
}
#endif
