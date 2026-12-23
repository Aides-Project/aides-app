#if DEBUG
import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

/// Optional integration with the separately versioned Email archive. Only
/// replace the network transport with the test CA and TLS loopback peer.
struct IMAPArchiveTests {
    static let path = MailStatisticsTests.path ?? ProcessInfo.processInfo.environment["AIDES_TEST_IMAP_ARCHIVE"] ?? MailAttachmentTests.path

    @Test(.enabled(if:Self.path != nil),arguments:["imap","icloud","agent","revoke"])
    func isolatedArchive(_ mode:String) async throws {
        let path = try #require(Self.path)
        let archive = try ComponentArchive.unpack(Data(contentsOf:URL(filePath:path)))
        try await IMAPTests().loopback { peer in
            let delivery = ComponentDelivery(testHostHandler:{
                if $0.capability == "file" { return try await FileHost.execute($0) }
                if $0.capability == "sync" { return try await SyncHost.execute($0,transport:peer.transport) }
                return try await ServiceHost.execute($0,transport:peer.transport)
            })
            let host = try Host(environment:["AIDES_DATA_DIR":peer.root.appending(path:"workspace").path])
            let service = try await AidesService(host:host)
            let owner = PairedDevice(name:"Host"), remote = PairedDevice(name:"Remote")
            let area = Area(name:"Mail",icon:.book,sortOrder:0)
            let accountType = mode == "icloud" ? mode:"imap"
            let agent = ["agent","revoke"].contains(mode)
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
            let incoming = !agent && MailAttachmentTests.path != nil
            let statistics = !agent && MailStatisticsTests.path != nil
            let routes = (IMAPService.routes + (statistics ? MailStatisticsService.routes : []) + (incoming ? MailAttachmentService.routes : [])).filter { $0.profile == accountType }
            let gateway = OperationGateway(registry:registry)
            let permissions = Set(routes.flatMap(\.scopes)).union(agent ? ["mail.cloud"]:[])
            let initial = await service.store.snapshot()
            var registration:[String:CJ] = ["action":.string("connect"),"revision":.int(initial.contextRevision ?? 0),
                "hostCapabilities":HostCapability.advertisement,"installation":.id(installation),
                "entry":.string(accountType),"origin":.string(try #require(IMAPService.providers[accountType])),
                "declaration":.string(accountType),"name":.string("Hidden mailbox alias"),
                "method":.string("appPassword"),"secret":.string("fixture"),"subject":.string("user"),
                "scopes":.array(permissions.map(CJ.string))]
            if accountType == "imap" {
                let missing = registration
                await #expect(throws:(any Error).self) {
                    try await gateway.manage(.object(missing),device:owner.id,service:service)
                }
                registration["endpoint"] = .string("imaps://origin.test:993")
            }
            let linked = try await gateway.manage(.object(registration),device:owner.id,service:service)
            let id = try linked.identifier("connection")
            let (source,page) = try await service.store.update { state in
                var options:[String:CJ] = ["installation":.id(installation),"area":.id(area.id),
                    "kind":.string("connector"),"entry":.string(accountType),"eligible":.bool(agent),
                    "connection":.id(id),"operations":.array(routes.map { .string($0.operation) })]
                if incoming { try MailAttachmentTests.output(&options,registry:registry,root:peer.root) }
                try state.saveBinding(.object(options),registry:registry)
                let source = try #require(state.bindings?.last)
                try state.saveBinding(.object(["installation":.id(installation),"area":.id(area.id),
                    "kind":.string("view"),"entry":.string(accountType),"connector":.id(source.id)]),registry:registry)
                return (source,try #require(state.bindings?.last))
            }
            let account = try HostAccount.decode(#require(await service.store.snapshot().components.connections[id]))
            if agent {
                try peer.mode("agent")
                return try await FastmailTests().verifyMailBoundary(service,registry:registry,source:source,
                    device:remote.id,account:account,delivery:delivery,revoke:mode == "revoke")
            }
            func call(_ op:String,_ input:[String:CJ] = [:],key:UUID = UUID(),allow:Bool = true) async throws -> CJ {
                try await service.invokePage(.object(["action":.string(op == "approve" ? "approve":"invoke"),
                    "hostCapabilities":HostCapability.advertisement,"binding":.id(page.id),"version":.int(page.version),
                    "area":.id(area.id),"operation":.string(op),"approval":.id(key),"allow":.bool(allow),
                    "requestID":.id(key),"presentationVersion":.int(4),"readOnly":.bool(["folders","inbox"].contains(op)),
                    "input":.object(input)]),device:remote.id,delivery:delivery)
            }
            let folders = try await call("folders")
            #expect(folders["data"]?["items"]?.list.count == 5)
            let inbox = try await call("inbox",["unread":.bool(true)])
            let row = try #require(inbox["data"]?["items"]?.list.first)
            let star:[String:CJ] = ["id":try #require(row["id"]),"version":try #require(row["version"]),"change":.string("star")]
            for allow in [false,true] {
                let request = UUID()
                #expect(try await call("change",star,key:request)["status"] == .string("waiting"))
                let result = try await call("approve",key:request,allow:allow)
                if allow { #expect(result["data"]?["starred"] == .bool(true)) }
                #expect(peer.calls.filter { $0 == "STORE" }.count == (allow ? 1:0))
            }
            _ = try await gateway.manage(.object([
                "action":.string("automate"),"revision":.int(await service.store.snapshot().contextRevision ?? 0),
                "hostCapabilities":HostCapability.advertisement,"binding":.id(source.id),"name":.string("Inbox"),
                "operation":.string("refresh"),"network":.bool(true),"budget":.int(10),
                "trigger":.string("schedule"),"schedule":.string("14:00"),
                "input":.object([:]),"timeZone":.string("UTC")]),device:remote.id,service:service)
            let rule = try #require(await service.store.snapshot().components.rules.keys.first)
            let model = ModelGateway(host:host,store:service.store,chatGPT:service.chatGPT,
                                     localModels:service.localModels,client:ModelClient())
            _ = try await service.triggerAutomation(.object(["action":.string("runRule"),
                "requestID":.id(UUID()),"rule":.id(rule)]),device:remote.id)
            try await service.automationTick(gateway:model,now:.now,delivery:delivery)
            let state = await service.store.snapshot()
            let result = try state.automation(#require(state.components.rules[rule]))
            #expect(result.status == .completed && result.result?["unread"] == .int(2))
            let widget = try await service.store.update { state in
                try state.saveBinding(.object(["installation":.id(installation),"area":.id(area.id),
                    "kind":.string("widget"),"entry":.string(accountType),"connector":.id(source.id)]),registry:registry)
                return try #require(state.bindings?.last)
            }
            let before = peer.calls.count
            let snapshot = try await service.invokePage(.object(["action":.string("invoke"),"area":.id(area.id),
                "binding":.id(widget.id),"version":.int(widget.version),"operation":.string("snapshot"),"requestID":.id(UUID()),
                "hostCapabilities":HostCapability.advertisement,"presentationVersion":.int(4),"readOnly":.bool(true),
                "input":.object([:])]),device:remote.id,delivery:delivery)
            #expect(snapshot["data"]?["unread"] == .int(2))
            if statistics {
                try await MailStatisticsTests.checkWidgets(service,registry:registry,source:source,
                    device:remote.id,otherDevice:owner.id,delivery:delivery,rule:rule,stale:false,partial:false)
            }
            #expect(before == peer.calls.count)
            if incoming {
                try peer.mode("attachment")
                let selected = try #require(try await call("inbox")["data"]?["items"]?.list.first)
                try await MailAttachmentTests.exercise(service,page:page,device:remote.id,delivery:delivery,
                    root:peer.root,row:selected,name:"agenda.txt",value:"SECRET",
                    swap:{ try peer.mode("changed") },restore:{ try peer.mode("attachment") })
            }
            let previousCount = peer.calls.count
            _ = try await gateway.manage(.object(["action":.string("rotateAccount"),"connection":.id(id),
                "hostCapabilities":HostCapability.advertisement,
                "revision":.int(await service.store.snapshot().contextRevision ?? 0),
                "secret":.string("next"),"scopes":.array([.string("mail.list")])]),device:owner.id,service:service)
            let rotated = try HostAccount.decode(#require(await service.store.snapshot().components.connections[id]))
            #expect(rotated.generation != account.generation)
            #expect(throws:ComponentAdapterError.unavailable) { try HostAccountVault(host:host).read(account) }
            #expect(await service.store.snapshot().components.sync?[rule] == nil)
            await #expect(throws:(any Error).self) { try await call("inbox") }
            #expect(peer.calls.count == previousCount)
            _ = try await gateway.manage(.object(["action":.string("disconnect"),"connection":.id(id),
                "revision":.int(await service.store.snapshot().contextRevision ?? 0)]),device:owner.id,service:service)
            let reopened = try await AidesService(host:host)
            #expect(await reopened.store.snapshot().components.connections[id] == nil)
            #expect(throws:ComponentAdapterError.unavailable) { try HostAccountVault(host:host).read(rotated) }
        }
    }
}
#endif
