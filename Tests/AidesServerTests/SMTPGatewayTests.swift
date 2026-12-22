#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct SMTPGatewayTests {
    private func fixture(_ routes:[ServiceRoute]) throws -> LocalImport {
        if let path = ProcessInfo.processInfo.environment["AIDES_TEST_SMTP_ARCHIVE"] {
            return try ComponentArchive.unpack(Data(contentsOf:URL(filePath:path)))
        }
        let manifest = #"""
        {"id":"demo","name":"Demo","schemaVersion":1,"minAidesVersion":"0.8.0","version":"1.0.0",
         "connectors":[{"id":"smtp","name":"Source","entry":"connector/source.json"}],
         "views":[{"id":"smtp","name":"Panel","entry":"views/panel.json","requires":["connector:smtp"]}]}
        """#
        var operations = routes.map { route in
            let method = route.action == "send" ? "create":route.action
            let resource = route.operation == "attach" ? #""resources":["attachments"],"# : ""
            return #"""
            {\#(resource)"id":"\#(route.operation)","name":"Test","effects":["\#(method)","outbound"],"availability":["view"],
             "connection":"smtp","input":{"type":"object","additionalProperties":true},"output":{"type":"object","additionalProperties":true},
             "execution":{"adapter":"host","capability":"service","action":"\#(route.action)","version":1,"profile":{"id":"smtp"}}}
            """#
        }
        for (id,action) in [("filelist","list"),("fileinspect","read")] {
            operations.append(#"""
            {"id":"\#(id)","name":"File","resources":["attachments"],"effects":["read"],"availability":["view"],
             "input":{"type":"object","additionalProperties":true},"output":{"type":"object","additionalProperties":true},
             "execution":{"adapter":"host","version":1,"capability":"file","action":"\#(action)"}}
            """#)
        }
        let connector = #"""
        {"resources":[{"id":"attachments","type":"directory"}],
         "connections":[{"id":"smtp","origin":"https://smtp.invalid"}],"operations":[\#(operations.joined(separator:","))]}
        """#
        let view = #"""
        {"title":"Panel","dataSources":[{"id":"identities","operation":"identities"},{"id":"filelist","operation":"filelist"}],
         "actions":[{"id":"draft","operation":"draft"},{"id":"send","operation":"send"},{"id":"fileinspect","operation":"fileinspect"},
         {"id":"attach","operation":"attach"},{"id":"reconcile","operation":"reconcile"}],"layout":[{"type":"text","text":"Mail"}]}
        """#
        return LocalImport(source:"test",files:["component.json":Data(manifest.utf8),
            "connector/source.json":Data(connector.utf8),"views/panel.json":Data(view.utf8)])
    }

    @Test func approvalAndFilePin() async throws {
        try await MailComposeServiceTests().smtpLoopback { root,transport in
            try Data("ok".utf8).write(to:root.appending(path:"scenario"))
            let delivery = ComponentDelivery(testHostHandler:{
                if $0.capability == "file" { return try await FileHost.execute($0) }
                return try await ServiceHost.execute($0,transport:transport)
            })
            let host = try Host(environment:["AIDES_DATA_DIR":root.appending(path:"workspace").path])
            let service = try await AidesService(host:host)
            let owner = PairedDevice(name:"Host"), remote = PairedDevice(name:"Remote")
            let area = Area(name:"Mail",icon:.book,sortOrder:0)
            let registry = ComponentRegistry(workspace:host.directory)
            let routes = MailComposeService.routes.filter { $0.profile == "smtp" && !$0.operation.hasPrefix("local") }
            let archive = try fixture(routes)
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
            let permissions = Set(routes.flatMap(\.scopes))
            let linked = try await gateway.manage(.object(["action":.string("connect"),
                "revision":.int(await service.store.snapshot().contextRevision ?? 0),
                "hostCapabilities":HostCapability.advertisement,"installation":.id(installation),
                "entry":.string("smtp"),"origin":.string("https://smtp.invalid"),"endpoint":.string("smtps://origin.test:465"),
                "declaration":.string("smtp"),"name":.string("Test sender"),
                "method":.string("appPassword"),"secret":.string("smtp-only"),"subject":.string("me@example.test"),
                "scopes":.array(permissions.map(CJ.string))]),device:owner.id,service:service)
            let id = try linked.identifier("connection")
            let folder = root.appending(path:"selected")
            let file = folder.appending(path:"好.txt")
            try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
            try Data(0..<120).write(to:file)
            let page = try await service.store.update { state in
                let names = routes.map(\.operation) + ["filelist","fileinspect"]
                let grant = ComponentFileGrant(pin:try ComponentFilePin.choose(folder,directory:true),actions:["list","read"],
                    resource:"attachments",installation:installation.uuidString,area:area.id,entry:"smtp",binding:nil)
                let token = UUID()
                try JSONEncoder().encode(grant).write(to:registry.data.appending(path:token.uuidString + ".file-grant"))
                try state.saveBinding(.object(["installation":.id(installation),"area":.id(area.id),
                    "kind":.string("connector"),"entry":.string("smtp"),"resources":.array([.string("attachments")]),
                    "fileTokens":.object(["source":.id(token)]),"connection":.id(id),"operations":.array(names.map(CJ.string))]),
                    registry:registry)
                let source = try #require(state.bindings?.last)
                try state.saveBinding(.object(["installation":.id(installation),"area":.id(area.id),
                    "kind":.string("view"),"entry":.string("smtp"),"connector":.id(source.id)]),registry:registry)
                return try #require(state.bindings?.last)
            }
            func call(_ op:String,_ input:[String:CJ] = [:],key:UUID = UUID(),allow:Bool = true) async throws -> CJ {
                try await service.invokePage(.object(["action":.string(op == "approve" ? "approve":"invoke"),
                    "hostCapabilities":HostCapability.advertisement,"binding":.id(page.id),"version":.int(page.version),
                    "area":.id(area.id),"operation":.string(op),"approval":.id(key),"allow":.bool(allow),
                    "requestID":.id(key),"presentationVersion":.int(4),"readOnly":.bool(["identities","filelist"].contains(op)),
                    "input":.object(input)]),device:remote.id,delivery:delivery)
            }
            func run(_ op:String,_ input:[String:CJ] = [:]) async throws -> CJ {
                let key = UUID()
                let value = try await call(op,input,key:key)
                if value["status"] == .string("waiting") {
                    return try #require(try await call("approve",key:key)["data"])
                }
                return try #require(value["data"])
            }
            let identities = try await run("identities")
            func stage() async throws -> [String:CJ] {
                let items = try await run("filelist",["resource":.string("attachments")])
                var args:[String:CJ] = ["resource":.string("attachments"),"handle":try #require(items["items"]?.list.first?["handle"])]
                let inspected = try await run("fileinspect",args)
                args["name"] = inspected["name"]
                args["digest"] = inspected["digest"]
                let pin = try await run("attach",args)
                let upload = try #require(pin["attachment"])
                let fields = try #require(SMTPMessageTests.input(["attachments":upload]).objectValue)
                let draft = try await run("draft",fields)
                return fields.merging(["id":try #require(draft["id"]),"version":try #require(draft["version"]),
                    "identity":try #require(identities["items"]?.list.first?["identity"])]) { $1 }
            }
            let letter = try await stage()
            let key = UUID()
            let waiting = try await call("send",letter,key:key)
            #expect(waiting["status"] == .string("waiting"))
            let review = try waiting.field("summary")
            for marker in ["好.txt","blind@example.test","正文","reply@example.test","me@example.test"] {
                #expect(review.contains(marker))
            }
            #expect(try await call("approve",key:key,allow:false)["status"] == .string("denied"))
            try Data(1...120).write(to:file)
            await #expect(throws:(any Error).self) { try await run("send",letter) }
            let events = root.appending(path:"events")
            #expect(!FileManager.default.fileExists(atPath:events.path))
            try Data(0..<120).write(to:file)
            let saved = try await stage()
            let result = try await run("send",saved)
            #expect(result["status"] == .string("accepted") && result["filed"] == .bool(false))
            let receipt = try await run("reconcile")
            #expect(receipt == result)
            let trace = try String(contentsOf:events,encoding:.utf8).split(separator:"\n")
            #expect(trace.filter { $0 == "data" }.count == 1)
        }
    }
}
#endif
