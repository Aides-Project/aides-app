#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct SMTPClientTests {
    @Test func restrictedEndpoint() throws {
        func endpoint(_ url:String, sender:String = "me@example.test", cloud:Bool = false,
                      method:String = "appPassword") throws -> ServiceEndpoint {
            let profile = cloud ? "icloudsmtp" : "smtp"
            let account = try HostAccount.decode(.object(["id":.id(UUID()), "generation":.id(UUID()),
                "workspace":.id(UUID()), "owner":.id(UUID()), "installation":.id(UUID()),
                "entry":.string(profile), "declaration":.string(profile),
                "origin":.string(cloud ? "https://smtp.mail.me.com" : "https://smtp.invalid"),
                "endpoint":.string(url), "name":.string("Test"), "subject":.string(sender), "method":.string(method),
                "privateNetwork":.bool(false), "permissions":.array([.string("mail.send")])]))
            return try SMTPClient.endpoint(account)
        }
        let target = try endpoint("smtp+starttls://origin.test:587")
        #expect(target.scheme == "smtp+starttls" && target.port == 587)
        for url in ["smtp://origin.test:25", "smtps://origin.test", "imaps://origin.test:993",
                    "smtps://smtp.gmail.com:465", "smtps://smtp-relay.google.com:465",
                    "smtps://smtp.mail.me.com:465", "smtps://127.0.0.1:465", "smtps://user@origin.test:465"] {
            #expect(throws:(any Error).self) { try endpoint(url) }
        }
        let url = "smtps://origin.test:465"
        #expect(throws:(any Error).self) { try endpoint(url,sender:"me@gmail.com") }
        #expect(throws:(any Error).self) { try endpoint(url,method:"token") }
        #expect(throws:(any Error).self) { try endpoint(url,sender:"me@icloud.com",cloud:true) }
        #expect(throws:(any Error).self) { try endpoint(url,sender:"me") }
    }

    @Test func submissionAndRecovery() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:root) }
        let server = Process(), pipe = Pipe()
        let script = URL(filePath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path:"Fixtures/Transport/smtp.py")
        server.executableURL = URL(filePath:"/usr/bin/python3")
        server.arguments = ["-I",script.path]
        server.currentDirectoryURL = root
        server.standardOutput = pipe
        try server.run()
        defer { stopLoopbackServer(server) }
        let line = String(decoding:pipe.fileHandleForReading.availableData,as:UTF8.self)
        let port = try #require(Int(line.trimmingCharacters(in:.whitespacesAndNewlines)))
        let anchor = try Data(contentsOf:root.appending(path:"ca.der"))
        let transport = ServiceTransport(loopbackTestAnchor:anchor,port:port)

        for name in ["ok","drop","negative","wrong","malformed","all","deny","mismatch",
                     "revoked","replaced","upgrade","upgrade-no","upgrade-stale"] {
            try Data(name.utf8).write(to:root.appending(path:"scenario"))
            let host = try Host(environment:["AIDES_DATA_DIR":root.appending(path:name).path])
            let service = try await AidesService(host:host)
            let cloud = name.hasPrefix("upgrade")
            let binding = try await setup(service,host:host,cloud:cloud,mismatch:name == "mismatch")
            let sender = cloud ? "sender@icloud.com" : "me@example.test"
            let approved = SMTPMessageTests.input(["from":.string(sender),"attachments":.string("id")])
            let mail = try MailCompose(approved,sending:true)
            let data = Data(0..<120)
            let pin = MailAttachment(blob:"hidden",name:"好.txt",size:data.count,digest:ComponentAdapterHost.digest(data))
            let files = [SMTPAttachment(token:"id",pin:pin,data:data)]
            let operation = UUID()
            let session = try await prepare(service,host:host,binding:binding,transport:transport,id:operation,input:approved,
                                            gate:root.appending(path:name + ".stop"))
            switch name {
            case "deny","mismatch","upgrade-no","upgrade-stale":
                await #expect(throws:(any Error).self) {
                    try await SMTPClient.submit(session,mail:mail,files:files,key:"draft")
                }
                #expect(!session.possibleMutation)
            case "wrong","malformed","drop","revoked","replaced":
                await #expect(throws:ComponentAdapterError.unknown) {
                    try await SMTPClient.submit(session,mail:mail,files:files,key:"draft")
                }
            default:
                let receipt = try await SMTPClient.submit(session,mail:mail,files:files,key:"draft")
                #expect(receipt.recipients == (name == "all" ? [450,450,450] : [250,550,251]))
                #expect(receipt.status == (["ok","upgrade"].contains(name) ? .accepted : .rejected))
                #expect(receipt.code == (name == "all" ? nil : name == "negative" ? 554 : 250))
            }
            let restarted = try await AidesService(host:host)
            let saved = try #require(await restarted.store.snapshot().components.mail?.submissions[operation])
            let receipt = try #require(SMTPReceipt.read(saved))
            let encoded = String(decoding:try JSONEncoder().encode(saved),as:UTF8.self)
            for hidden in ["example.test","icloud.com","smtp-only","好.txt","邮件"] { #expect(!encoded.contains(hidden)) }
            if ["wrong","malformed","drop","revoked","replaced"].contains(name) {
                #expect(receipt.status == .unknown && receipt.recipients == [250,550,251])
            }
            if ["drop","ok"].contains(name) {
                let retry = try await prepare(restarted,host:host,binding:binding,transport:transport,id:UUID(),input:approved)
                await #expect(throws:ComponentAdapterError.conflict) {
                    try await SMTPClient.submit(retry,mail:mail,files:files,key:"draft")
                }
            }
        }
        let events = try String(contentsOf:root.appending(path:"events"),encoding:.utf8).split(separator:"\n")
        #expect(!events.contains("invalid"))
        #expect(events.filter { $0 == "connection" }.count == 13)
        #expect(events.filter { $0 == "auth" }.count == 10)
        #expect(events.filter { $0 == "mail" }.count == 9)
        #expect(events.filter { $0 == "data" }.count == 6)
    }

    // Use real installation, account vault, binding and persisted workspace.
    // Simulate only the M7 draft and the gateway's already-approved dispatch.
    func setup(_ service:AidesService, host:AidesServer.Host, cloud:Bool, mismatch:Bool) async throws -> ComponentBinding {
        let owner = PairedDevice(name:"Host"), area = Area(name:"Area",icon:.book,sortOrder:0)
        let profile = cloud ? "icloudsmtp" : "smtp"
        let origin = cloud ? "https://smtp.mail.me.com" : "https://smtp.invalid"
        let manifest = #"""
        {"id":"demo","name":"Demo","schemaVersion":1,"minAidesVersion":"0.8.0","version":"1.0.0",
         "connectors":[{"id":"\#(profile)","name":"Source","entry":"connector/source.json"}]}
        """#
        let body = #"""
        {"connections":[{"id":"\#(profile)","origin":"\#(origin)"}],"operations":[
            {"id":"send","name":"Send","effects":["create","outbound"],"availability":["view"],
             "connection":"\#(profile)","input":{"type":"object","additionalProperties":true},
             "output":{"type":"object","additionalProperties":true},
             "execution":{"adapter":"host","capability":"service","action":"send","version":1,"profile":{"id":"\#(profile)"}}}]}
        """#
        let archive = LocalImport(source:"test",files:["component.json":Data(manifest.utf8),
            "connector/source.json":Data(body.utf8)])
        let registry = ComponentRegistry(workspace:host.directory)
        let installation = try await service.store.update { state in
            state.app.devices.append(owner)
            var device = DeviceProfile(owner.id,alias:"Host",enabled:false)
            device.verifiedHost = true
            state.devices = DeviceBoard()
            state.devices?.host = owner.id
            state.devices?.profiles = [device]
            state.app.areas.append(area)
            try registry.install(archive,state:&state)
            let id = try #require(state.installed?.values.first?.installation)
            state.components.areaMembers = [area.id:[id.uuidString]]
            return id
        }
        var fields: [String:CJ] = ["action":.string("connect"),"installation":.id(installation),
            "entry":.string(profile),"origin":.string(origin),"declaration":.string(profile),"name":.string("Test"),
            "method":.string("appPassword"),"subject":.string(cloud ? "sender@icloud.com" : "me@example.test"),
            "scopes":.array([.string("mail.send"),.string("mail.attachment"),.string("mail.draft")]),"secret":.string("smtp-only"),
            "hostCapabilities":HostCapability.advertisement,"revision":.int(await service.store.snapshot().contextRevision ?? 0)]
        if !cloud { fields["endpoint"] = .string(mismatch ? "smtps://other.test:465" : "smtps://origin.test:465") }
        let result = try await OperationGateway(registry:registry).manage(.object(fields),device:owner.id,service:service)
        let id = try result.identifier("connection")
        return try await service.store.update { state in
            try state.saveBinding(.object(["installation":.id(installation),"area":.id(area.id),"kind":.string("connector"),
                "entry":.string(profile),"connection":.id(id),"operations":.array([.string("send")])]),registry:registry)
            return try #require(state.bindings?.last)
        }
    }

    func prepare(_ service:AidesService, host:AidesServer.Host, binding:ComponentBinding, transport:ServiceTransport,
                         id:UUID, input:CJ, gate:URL? = nil) async throws -> ServiceSession {
        let state = await service.store.snapshot()
        let owner = try #require(state.devices?.host)
        let op = try #require(state.installed?[binding.component]?.definition(binding)?["operations"]?.list.first)
        let settings = try #require(state.components.settings[binding.id])
        let request = HostRequest(input:input,operation:op,execution:try #require(op["execution"]),settings:settings,
            action:"send",capability:"service",caller:"view",profile:binding.entry,binding:binding,device:owner,
            id:id,target:owner,directory:nil,host:host,store:service.store,selector:nil,localModel:nil,conditional:nil,
            check:{
                try Task.checkCancellation()
                if let gate, FileManager.default.fileExists(atPath:gate.path) {
                    if gate.lastPathComponent == "revoked.stop" { throw ComponentAdapterError.denied }
                    try await service.store.update { state in
                        state.components.mail?.remote["draft"] = nil
                    }
                }
            },credential:{ nil })
        let route = ServiceRoute(profile:binding.entry,operation:"send",action:"send",
            origin:binding.entry == "smtp" ? "https://smtp.invalid" : "https://smtp.mail.me.com",
            endpoint:.specialized,methods:["appPassword"],scopes:["mail.send","mail.attachment"],
            callers:["view"],inputs:MailCompose.keys,requiresResource:false)
        let session = try await route.authorize(request,transport:transport)
        let scope = try MailStorage.scope(session)
        try await service.store.update { state in
            var storage = state.components.mail ?? MailStorage()
            storage.remote["draft"] = .init(scope:scope,origin:nil,digest:"synthetic")
            state.components.mail = storage
            state.components.receipts[id] = .object(["status":.string("dispatching")])
        }
        return session
    }
}
#endif
