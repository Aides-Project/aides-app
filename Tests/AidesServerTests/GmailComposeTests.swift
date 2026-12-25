#if DEBUG
import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

extension GmailTests {
    func exerciseCompose(_ peer: Peer, host: AidesServer.Host, service: AidesService, page:ComponentBinding, device:UUID,
                         delivery: ComponentDelivery) async throws {
        var current = service
        func call(_ op:String,_ input:[String:CJ] = [:],key:UUID = UUID(),allow:Bool = true) async throws -> CJ {
            return try await current.invokePage(.object([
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
                    #expect(summary.contains("SEND · me@example.net"))
                    #expect(summary.contains("Bcc: private@example.net"))
                    #expect(summary.contains("Agenda.txt (10 bytes)"))
                    #expect(summary.contains("final body"))
                    #expect(summary.contains("Reply-To: reply@example.net"))
                }
                let state = await current.store.snapshot()
                let row = try #require(state.components.receipts[key])
                #expect(row["gmailView"] == .bool(true))
                #expect(row["payload"] == nil && row["summary"] == nil && row["review"] == nil)
                #expect(state.appleReview(row,id:key)["summary"] == response["summary"])
                let result = try await call("approve",key:key)
                let done = await current.store.snapshot()
                #expect(done.context.appleReviews[key] == nil)
                #expect(done.components.receipts[key]?["resultDigest"] == nil)
                return try #require(result["data"])
            }
            return try #require(response["data"])
        }
        func submissions() throws -> Int {
            try String(contentsOf:peer.root.appending(path:"calls"),encoding:.utf8)
                .split(separator:"\n").filter { $0.hasSuffix("/send") }.count
        }

        let identities = try await run("identities")
        let identity = try #require(identities["items"]?.list.first?["identity"])
        let row = try #require(try await run("inbox")["items"]?.list.first)
        let reply = try await run("compose",["mode":.string("replyAll"),"from":.string("me@example.net"),
            "id":try #require(row["id"]),"version":try #require(row["version"])])
        #expect(reply["cc"] == .string(""))
        #expect(reply["to"] == .string("reply@example.net"))
        #expect(reply["bcc"] == .string(""))
        #expect(reply["body"]?.text.contains("evil") == false)
        for mode in ["reply","forward"] {
            let template = try await run("compose",["mode":.string(mode),"from":.string("me@example.net"),
                "id":try #require(row["id"]),"version":try #require(row["version"])])
            #expect(template["to"] == .string(mode == "reply" ? "reply@example.net" : ""))
            #expect(template["subject"] == .string(mode == "reply" ? "Re: Agenda" : "Fwd: Agenda"))
            #expect(template["bcc"] == .string("") && template["attachments"] == .string(""))
            #expect(template["body"]?.text.contains("hidden@example.net") == false)
        }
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
        let disabled = OAuthCoordinator(providers:[],transport:peer.transport)
        await OAuthCoordinator.$current.withValue(disabled) {
            await #expect(throws:ComponentAdapterError.unavailable) { try await call("localdrafts") }
            await #expect(throws:ComponentAdapterError.unavailable) {
                try await call("filelist",["resource":.string("attachments")])
            }
        }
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
        // A host with no running chat must still retire a private View
        // approval on restart. Include a pre-upgrade row with inline text.
        let interrupted = UUID(), legacy = UUID(), inFlight = UUID()
        let waiting = try await call("send",send,key:interrupted)
        #expect(waiting["status"] == .string("waiting"))
        let persisted = try #require(try StateStore<ServerState>.readExisting(directory:host.directory))
        let ticket = try #require(persisted.components.receipts[interrupted])
        #expect(ticket["gmailView"] == .bool(true))
        #expect(ticket["payload"] == nil && ticket["review"] == nil && ticket["summary"] == nil)
        #expect(persisted.context.appleReviews.isEmpty)
        try await current.store.update { state in
            var old = try #require(ticket.objectValue)
            old["gmailView"] = nil
            old["summary"] = .string("legacy-private-preview")
            old["payload"] = .object(["input":.string("legacy-private-message")])
            state.components.receipts[legacy] = .object(old)
            old["status"] = .string("dispatching")
            state.components.receipts[inFlight] = .object(old)
        }
        current = try await AidesService(host:host)
        let recovered = await current.store.snapshot()
        for key in [interrupted,legacy] {
            #expect(recovered.components.receipts[key]?["status"] == .string("denied"))
            await #expect(throws:(any Error).self) { try await call("approve",key:key) }
        }
        #expect(recovered.components.receipts[inFlight]?["status"] == .string("unknown"))
        #expect(recovered.components.receipts[inFlight]?["digest"] == ticket["digest"])
        #expect(!String(decoding:try recovered.workspaceSnapshot(),as:UTF8.self).contains("legacy-private-"))
        #expect(try submissions() == 0)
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
        let privateRows = try JSONEncoder().encode(await current.store.snapshot().components.mail?.submissions)
        let journal = String(decoding:privateRows,as:UTF8.self)
        #expect(!journal.contains("@example.net") && !journal.contains("final body") && !journal.contains("Agenda.txt"))
        let localAgain = try await run("localopen",["local":try #require(local["local"]),"revision":try #require(local["revision"])])
        #expect(localAgain["bcc"] == fields["bcc"])
        let pending = UUID()
        _ = try await call("localdraft",fields.merging(["local":.string(""),"revision":.string("")]) { _,v in v },key:pending)
        let snapshot = await current.store.snapshot()
        let connection = try #require(snapshot.components.connections.keys.first)
        let account = try HostAccount.decode(#require(snapshot.components.connections[connection]))
        var untouched = try #require(snapshot.components.mail)
        let beforeOther = (untouched.drafts.count,untouched.remote.count,untouched.submissions.count)
        untouched.forgetGmail(UUID())
        #expect(untouched.drafts.count == beforeOther.0 && untouched.remote.count == beforeOther.1)
        #expect(untouched.submissions.count == beforeOther.2)
        var uninstall = snapshot
        uninstall.uninstallComponent(account.installation.uuidString)
        #expect(uninstall.components.mail?.drafts.isEmpty == true)
        #expect(uninstall.components.mail?.submissions.isEmpty == true)
        #expect(uninstall.components.receipts[pending]?["payload"] == nil)
        let receipt = try await OAuthCoordinator.current.disconnect(account,device:account.owner,service:current,
                                                                    revision:snapshot.contextRevision ?? 0)
        #expect(receipt["local"] == .string("disconnected") && receipt["provider"] == .string("accepted"))
        let cleaned = await current.store.snapshot()
        #expect(cleaned.components.mail?.drafts.isEmpty == true)
        #expect(cleaned.components.mail?.remote.isEmpty == true)
        #expect(cleaned.components.mail?.submissions.isEmpty == true)
        #expect(cleaned.components.receipts[pending]?["payload"] == nil)
        await #expect(throws:(any Error).self) { try await call("approve",key:pending) }
        #expect(try submissions() == 5)
    }

    @Test func canonicalDraftAndBoundedMIME() throws {
        var fields = Dictionary(uniqueKeysWithValues:MailCompose.keys.map { ($0,CJ.string("")) })
        fields["from"] = .string("me@example.net")
        fields["to"] = .string("other@example.net, copy@example.net")
        fields["subject"] = .string(String(repeating:"人工回复",count:16))
        fields["body"] = .string("One\nTwo\n三")
        let mail = try MailCompose(.object(fields))
        let bytes = try GmailMIME.generate(mail,files:[("资料.txt",Data("文件".utf8))],reply:nil)
        let mime = try GmailMIME(bytes)
        for key in ["from","to","subject","body"] { #expect(mime.fields[key] == fields[key]) }
        #expect(mime.files.first?.0 == "资料.txt" && mime.files.first?.1 == Data("文件".utf8))
        fields["subject"] = .string("Unsafe\r\nBcc: extra@example.net")
        #expect(throws:ComponentAdapterError.invalid) { try MailCompose(.object(fields)) }
        var item: CJ = .object(["mimeType":.string("text/plain"),"body":.object(["size":.int(0)])])
        for _ in 0...16 {
            item = .object(["mimeType":.string("multipart/mixed"),"headers":.array([]),
                            "parts":.array([item]),"body":.object(["size":.int(0)])])
        }
        #expect(throws:ComponentAdapterError.limit) { try GmailMail.parts(.object(["payload":item])) }
        #expect(throws:ComponentAdapterError.limit) { try GmailMail.decode("QUJDQUJD",limit:2) }
    }
}
#endif
