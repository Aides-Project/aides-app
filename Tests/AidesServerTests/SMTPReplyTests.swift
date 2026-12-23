#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

/// Both servers use isolated TLS peers. Only the network transport is substituted.
struct SMTPReplyTests {
    private static let archive = ProcessInfo.processInfo.environment["AIDES_TEST_REPLY_ARCHIVE"]

    @Test(arguments:["reply-service","drop-reply-service","upgrade-reply-service",
                     "sender-reply-service","inbox-reply-service","receive-reply-service","review-reply-service"])
    func pairedReply(_ scenario:String) async throws {
        try await IMAPTests().loopback { peer in
            try await MailComposeServiceTests().smtpLoopback { root,smtp in
                try await exercise(scenario,peer:peer,root:root,smtp:smtp)
            }
        }
    }

    private func fixture(_ incoming:String, _ outgoing:String) throws -> LocalImport {
        if let path = Self.archive { return try ComponentArchive.unpack(Data(contentsOf:URL(filePath:path))) }
        let entries = [incoming,outgoing]
        var files = [String:Data]()
        var manifest: [String:Any] = ["id":"demo","name":"Demo","schemaVersion":1,"minAidesVersion":"0.8.0","version":"1.0.0"]
        manifest["connectors"] = entries.map { ["id":$0,"name":$0,"entry":"connector/" + $0 + ".json"] }
        manifest["views"] = entries.map { ["id":$0,"name":$0,"entry":"views/" + $0 + ".json","requires":["connector:" + $0]] as [String:Any] }
        files["component.json"] = try JSONSerialization.data(withJSONObject:manifest)
        for entry in entries {
            let names = entry == incoming ? ["inbox","compose"] : ["identities","draft","send","reconcile","localdraft","localopen"]
            let routes = (IMAPService.routes + MailComposeService.routes).filter { $0.profile == entry && names.contains($0.operation) }
            let operations: [[String:Any]] = routes.map { route in
                ["id":route.operation,"name":route.operation,"effects":[route.action == "send" ? "create" : route.action,"outbound"],
                 "availability":["view"],"connection":entry,"input":["type":"object","additionalProperties":true],
                 "output":["type":"object","additionalProperties":true],"execution":["adapter":"host","version":1,
                 "capability":"service","action":route.action,"profile":["id":entry]]]
            }
            let connector: [String:Any] = ["connections":[["id":entry,"origin":try #require(MailComposeService.providers[entry])]],
                "operations":operations]
            files["connector/" + entry + ".json"] = try JSONSerialization.data(withJSONObject:connector)
            let view: [String:Any] = ["title":"Mail","dataSources":[["id":names[0],"operation":names[0]]],
                "actions":names.dropFirst().map { ["id":$0,"operation":$0] },"layout":[["type":"text","text":"Mail"]]]
            files["views/" + entry + ".json"] = try JSONSerialization.data(withJSONObject:view)
        }
        return LocalImport(source:"test",files:files)
    }

    private func exercise(_ scenario:String,peer:IMAPTests.Peer,root:URL,smtp:ServiceTransport) async throws {
        try peer.mode("reply")
        try Data(scenario.utf8).write(to:root.appending(path:"scenario"))
        let cloud = scenario.hasPrefix("upgrade"), dropped = scenario.hasPrefix("drop")
        let incoming = cloud ? "icloud" : "imap", outgoing = cloud ? "icloudsmtp" : "smtp"
        let address = cloud ? "sender@icloud.com" : "me@example.test"
        let archive = try fixture(incoming,outgoing)
        let delivery = ComponentDelivery(testHostHandler:{ source in
            var request = source
            request.testIncomingTransport = peer.transport
            return try await ServiceHost.execute(request,transport:request.profile == incoming ? peer.transport : smtp)
        })
        let host = try Host(environment:["AIDES_DATA_DIR":root.appending(path:"workspace").path])
        let service = try await AidesService(host:host)
        let owner = PairedDevice(name:"Host"), remote = PairedDevice(name:"Remote")
        let area = Area(name:"Mail",icon:.book,sortOrder:0)
        let registry = ComponentRegistry(workspace:host.directory)
        let installation = try await service.store.update { state in
            state.app.devices += [owner,remote]
            var profile = DeviceProfile(owner.id,alias:"Host",enabled:false)
            profile.verifiedHost = true
            state.devices = DeviceBoard()
            state.devices?.host = owner.id
            state.devices?.profiles = [profile]
            state.app.areas.append(area)
            try registry.install(archive,state:&state)
            let id = try #require(state.installed?.values.first?.installation)
            state.components.areaMembers = [area.id:[id.uuidString]]
            return id
        }
        let gateway = OperationGateway(registry:registry)
        func bind(_ entry:String,_ subject:String) async throws -> ComponentBinding {
            let read = entry == incoming
            let permissions = read ? ["mail.list","mail.body"] : ["mail.draft","mail.send"]
            let names = read ? ["inbox","compose"] : ["identities","draft","send","reconcile","localdraft","localopen"]
            var payload:[String:CJ] = ["action":.string("connect"),
                "revision":.int(await service.store.snapshot().contextRevision ?? 0),
                "hostCapabilities":HostCapability.advertisement,"installation":.id(installation),
                "entry":.string(entry),"origin":.string(try #require(MailComposeService.providers[entry])),
                "declaration":.string(entry),"name":.string("Same alias"),
                "method":.string("appPassword"),"secret":.string(read ? "fixture":"smtp-only"),
                "subject":.string(subject),"scopes":.array(permissions.map(CJ.string))]
            if !cloud { payload["endpoint"] = .string(read ? "imaps://origin.test:993" : "smtps://origin.test:465") }
            let link = try await gateway.manage(.object(payload),device:owner.id,service:service)
            let id = try link.identifier("connection")
            return try await service.store.update { state in
                try state.saveBinding(.object(["installation":.id(installation),"area":.id(area.id),
                    "kind":.string("connector"),"entry":.string(entry),"connection":.id(id),
                    "operations":.array(names.map(CJ.string))]),registry:registry)
                let source = try #require(state.bindings?.last)
                try state.saveBinding(.object(["installation":.id(installation),"area":.id(area.id),
                    "kind":.string("view"),"entry":.string(entry),"connector":.id(source.id)]),registry:registry)
                return try #require(state.bindings?.last)
            }
        }
        let inbox = try await bind(incoming,address)
        let sender = try await bind(outgoing,address)
        func call(_ page:ComponentBinding,_ op:String,_ input:[String:CJ] = [:],key:UUID = UUID(),
                  allow:Bool = true, device:UUID? = nil, controls:[String:CJ] = [:]) async throws -> CJ {
            let payload: [String:CJ] = ["action":.string(op == "approve" ? "approve":"invoke"),
                "hostCapabilities":HostCapability.advertisement,"binding":.id(page.id),"version":.int(page.version),
                "area":.id(area.id),"operation":.string(op),"approval":.id(key),"allow":.bool(allow),
                "requestID":.id(key),"presentationVersion":.int(4),"readOnly":.bool(["inbox","identities"].contains(op)),
                "input":.object(input)]
            return try await service.invokePage(.object(payload.merging(controls) { _,value in value }),
                                                device:device ?? remote.id,delivery:delivery)
        }
        func run(_ page:ComponentBinding,_ op:String,_ input:[String:CJ] = [:]) async throws -> CJ {
            let key = UUID()
            let response = try await call(page,op,input,key:key)
            if response["status"] == .string("waiting") {
                return try #require(try await call(page,"approve",key:key)["data"])
            }
            return try #require(response["data"])
        }
        func compose(_ page:ComponentBinding) async throws -> CJ {
            let list = try await run(page,"inbox",["unread":.bool(true)])
            let row = try #require(list["items"]?.list.first)
            return try await run(page,"compose",["id":try #require(row["id"]),"version":try #require(row["version"]),
                "mode":.string("replyAll"),"from":.string(address)])
        }
        let original = try await compose(inbox)
        #expect(original["to"] == .string("first@example.test"))
        #expect(original["cc"] == .string("second@example.test"))
        #expect(original["bcc"] == .string(""))
        let identities = try await run(sender,"identities")
        let identity = try #require(identities["items"]?.list.first?["identity"]?.stringValue)
        func source(_ page:ComponentBinding,_ value:CJ) throws -> CJ {
            .string(["imap1",page.id.uuidString,identity,try value.field("source")].joined(separator:"."))
        }
        let title = try #require(original["sourceTitle"])
        let fields = try #require(SMTPMessageTests.input(["from":.string(address),"source":try source(inbox,original),
            "sourceTitle":title]).objectValue)
        func changed(_ key:String,_ value:CJ) -> [String:CJ] { fields.merging([key:value]) { $1 } }
        if !cloud {
            let other = try await bind(incoming,"other@example.test")
            let otherMessage = try await compose(other)
            let swapped = try changed("source",source(other,otherMessage))
            await #expect(throws:(any Error).self) { try await call(sender,"draft",swapped) }
        }
        await #expect(throws:(any Error).self) { try await call(sender,"draft",fields,device:owner.id) }
        await #expect(throws:(any Error).self) { try await call(sender,"draft",changed("sourceTitle",.string("Forged"))) }
        await #expect(throws:(any Error).self) { try await call(sender,"draft",changed("attachments",.string("stale"))) }
        let before = peer.calls.count
        func stage() async throws -> [String:CJ] {
            let draft = try await run(sender,"draft",fields)
            return fields.merging(["id":try #require(draft["id"]),"version":try #require(draft["version"]),
                                   "identity":.string(identity)]) { $1 }
        }
        let saved = try await run(sender,"localdraft",fields.merging(["local":.string(""),"revision":.string("")]) { $1 })
        let reopened = try await run(sender,"localopen",["local":try #require(saved["local"]),
                                                        "revision":try #require(saved["revision"])])
        for (key,value) in fields { #expect(reopened[key] == value) }
        let letter = try await stage()
        let key = UUID()
        let forged: [String:CJ] = ["sendingPageID":.id(inbox.id),"pageGrant":.string("forged"),
            "hostGrant":.string("forged"),"reviewer":.id(owner.id),"approver":.id(owner.id),
            "serviceApprovers":.array([.id(owner.id)])]
        for (name,value) in forged {
            await #expect(throws:(any Error).self) { try await call(sender,"send",letter,key:key,controls:[name:value]) }
            let tampered = letter.merging([name:value]) { _,value in value }
            await #expect(throws:(any Error).self) { try await call(sender,"send",tampered,key:key) }
        }
        #expect(await service.store.snapshot().components.receipts[key] == nil)
        let waiting = try await call(sender,"send",letter,key:key)
        for (name,value) in forged {
            await #expect(throws:(any Error).self) { try await call(sender,"approve",key:key,controls:[name:value]) }
        }
        #expect(await service.store.snapshot().components.receipts[key]?["status"] == .string("waiting"))
        let summary = try waiting.field("summary")
        for marker in ["Original","first@example.test","second@example.test","blind@example.test","UIDVALIDITY 17","正文",
                       "SHA-256","<m@test.invalid>","Recheck IMAP","Same alias",address] {
            #expect(summary.contains(marker))
        }
        #expect(!summary.contains(identity))
        #expect(try await call(sender,"approve",key:key,allow:false)["status"] == .string("denied"))
        #expect(peer.calls.count == before)
        for name in ["body","to","version","identity","source"] {
            let tampered = letter.merging([name:CJ.string("other@example.test")]) { $1 }
            await #expect(throws:(any Error).self) { try await call(sender,"send",tampered) }
        }
        for mode in ["tampered","reset","google"] {
            let check = UUID()
            _ = try await call(sender,"send",letter,key:check)
            try peer.mode(mode)
            await #expect(throws:(any Error).self) { try await call(sender,"approve",key:check) }
        }
        let events = root.appending(path:"events")
        #expect(!FileManager.default.fileExists(atPath:events.path))
        try peer.mode("reply")
        let send = UUID()
        _ = try await call(sender,"send",letter,key:send)
        if dropped {
            await #expect(throws:(any Error).self) { try await call(sender,"approve",key:send) }
        } else if scenario == "review-reply-service" {
            // The reviewer can approve but cannot claim the origin's response.
            func decision(_ device:UUID, _ fields:[String:CJ]) async throws -> CJ {
                let common: [String:CJ] = ["action":.string("approve"),"approval":.id(send),
                    "binding":.id(sender.id),"version":.int(sender.version),"area":.id(area.id),
                    "hostCapabilities":HostCapability.advertisement,"presentationVersion":.int(4)]
                return try await service.invokePage(.object(common.merging(fields) { _,value in value }),
                                                    device:device,delivery:delivery)
            }
            await #expect(throws:(any Error).self) { try await decision(owner.id,["allow":.bool(true)]) }
            let details = try await decision(owner.id,["inspect":.bool(true)])
            #expect(details["originDevice"] == .id(remote.id) && details["executionDevice"] == .id(owner.id))
            let vote: [String:CJ] = ["allow":.bool(true),"reviewDigest":try #require(details["reviewDigest"])]
            let approved = try await decision(owner.id,vote)
            #expect(approved["status"] == .string("ok") && approved["data"] == nil)
            await #expect(throws:(any Error).self) { try await decision(owner.id,vote) }
            let pickup: [String:CJ] = ["pickup":.bool(true)]
            await #expect(throws:(any Error).self) { try await decision(owner.id,pickup) }
            #expect(try await decision(remote.id,pickup)["data"]?["status"] == .string("accepted"))
            #expect(try await decision(remote.id,pickup)["data"] == nil)
        } else {
            let sent = try await call(sender,"approve",key:send)
            #expect(sent["data"]?["status"] == .string("accepted"))
        }
        #expect(try await call(sender,"send",letter,key:send)["status"] == .string(dropped ? "unknown":"ok"))
        let receipt = try await run(sender,"reconcile",["operation":.id(send)])
        #expect(receipt["status"] == .string(dropped ? "unknown":"accepted"))
        #expect(receipt["recipients"] == .array([.int(250),.int(550),.int(251)]))
        let second = try await stage()
        await #expect(throws:(any Error).self) { try await run(sender,"send",second) }
        #expect(try await run(sender,"reconcile",["operation":.id(send)]) == receipt)
        let nextOriginal = try await compose(inbox)
        let next = try changed("source",source(inbox,nextOriginal))
        let draft = try await run(sender,"draft",next)
        let another = next.merging(["id":try #require(draft["id"]),"version":try #require(draft["version"]),
                                    "identity":.string(identity)]) { $1 }
        let pending = UUID()
        _ = try await call(sender,"send",another,key:pending)
        try await service.store.update { state in
            // Replacing either page or connector while keeping the same ID
            // must invalidate the reviewed send before any network activity.
            let replacement: UUID?
            switch scenario {
            case "sender-reply-service": replacement = sender.id
            case "inbox-reply-service": replacement = inbox.id
            case "review-reply-service": replacement = try state.pageConnector(sender).id
            case "receive-reply-service": replacement = try state.pageConnector(inbox).id
            default: replacement = nil
            }
            let id = try replacement ?? state.pageConnector(inbox).id
            let index = try #require(state.bindings?.firstIndex(where:{ $0.id == id }))
            if replacement != nil { state.bindings?[index].generation = UUID() }
            else { state.bindings?[index].enabled = false }
        }
        let count = peer.calls.count
        await #expect(throws:(any Error).self) { try await call(sender,"approve",key:pending) }
        #expect(peer.calls.count == count)
        let trace = try String(contentsOf:events,encoding:.utf8).split(separator:"\n")
        #expect(trace.filter { $0 == "data" }.count == 1)
        #expect(!trace.contains("invalid"))
        let restarted = try await AidesService(host:host)
        #expect(await restarted.store.snapshot().components.mail?.submissions[send]?.status == (dropped ? "unknown":"accepted"))
    }
}
#endif
