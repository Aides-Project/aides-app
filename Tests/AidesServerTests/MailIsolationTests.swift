#if DEBUG
import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

/// One real package, one workspace, two synthetic IMAP accounts with the
/// same folder, UIDVALIDITY and UIDs. Observe the boundary at the gateway.
struct MailIsolationTests {
    struct Inbox {
        let account: HostAccount
        let source: ComponentBinding
        let view: ComponentBinding
        let widget: ComponentBinding
        let rule: UUID
    }

    struct Lab {
        let service: AidesService
        let registry: ComponentRegistry
        let installation: UUID
        let owner: UUID
        let remote: UUID
        let peer: IMAPTests.Peer
        var gateway: OperationGateway { OperationGateway(registry:registry) }

        func connect(area: Area, second: Bool) async throws -> Inbox {
            let initial = await service.store.snapshot()
            let scopes = ["mail.list","mail.sync","mail.draft","mail.pending"] + (second ? []:["mail.today"])
            let linked = try await gateway.manage(.object(["action":.string("connect"),
                "revision":.int(initial.contextRevision ?? 0),"hostCapabilities":HostCapability.advertisement,
                "installation":.id(installation),"entry":.string("imap"),"origin":.string("https://imap.invalid"),
                "declaration":.string("imap"),"name":.string("Same alias"),"method":.string("appPassword"),
                "secret":.string(second ? "fixture2":"fixture"),"subject":.string(second ? "second":"user"),
                "endpoint":.string("imaps://origin.test:993"),"scopes":.array(scopes.map(CJ.string))]),
                device:owner,service:service)
            let id = try linked.identifier("connection")
            let (source,view,widget) = try await service.store.update { state in
                // The first principal has today but its binding omits it.
                // The second binding requests today but lacks account scope.
                let names = ["inbox","thread","refresh","snapshot","pending","localdraft","localopen","localdrafts"]
                    + (second ? ["today"]:[])
                try state.saveBinding(.object(["installation":.id(installation),"area":.id(area.id),
                    "kind":.string("connector"),"entry":.string("imap"),"connection":.id(id),
                    "operations":.array(names.map(CJ.string))]),registry:registry)
                let source = try #require(state.bindings?.last)
                try state.saveBinding(.object(["installation":.id(installation),"area":.id(area.id),
                    "kind":.string("view"),"entry":.string("imap"),"connector":.id(source.id)]),registry:registry)
                let view = try #require(state.bindings?.last)
                try state.saveBinding(.object(["installation":.id(installation),"area":.id(area.id),
                    "kind":.string("widget"),"entry":.string("imap-pending"),"connector":.id(source.id)]),registry:registry)
                return (source,view,try #require(state.bindings?.last))
            }
            _ = try await gateway.manage(.object(["action":.string("automate"),
                "revision":.int(await service.store.snapshot().contextRevision ?? 0),
                "hostCapabilities":HostCapability.advertisement,"binding":.id(source.id),"name":.string("Inbox"),
                "operation":.string("refresh"),"network":.bool(true),"budget":.int(10),"trigger":.string("schedule"),
                "schedule":.string("14:00"),"input":.object([:]),"timeZone":.string("Australia/Sydney")]),
                device:remote,service:service)
            let state = await service.store.snapshot()
            return try Inbox(account:HostAccount.decode(#require(state.components.connections[id])),source:source,
                             view:view,widget:widget,rule:#require(state.components.rules.first { $0.value["binding"]?.uuid == source.id }?.key))
        }

        func invoke(_ page: ComponentBinding, _ op: String, _ input: [String:CJ] = [:]) async throws -> CJ {
            let delivery = ComponentDelivery(testHostHandler:{ try await ServiceHost.execute($0,transport:peer.transport) })
            let key = UUID()
            func call(_ action: String) async throws -> CJ {
                try await service.invokePage(.object(["action":.string(action),"hostCapabilities":HostCapability.advertisement,
                    "binding":.id(page.id),"version":.int(page.version),"area":.id(page.area),"operation":.string(op),
                    "approval":.id(key),"allow":.bool(true),"requestID":.id(key),"presentationVersion":.int(4),
                    "readOnly":.bool(["pending","today","inbox","localdrafts"].contains(op)),"input":.object(input)]),
                    device:remote,delivery:delivery)
            }
            let reply = try await call("invoke")
            let response = reply["status"] == .string("waiting") ? try await call("approve"):reply
            return try #require(response["data"])
        }

        func checkPrivateDraft(_ page: ComponentBinding) async throws {
            let key = UUID()
            let fields = SMTPMessageTests.input(["local":.string(""),"revision":.string(""),
                "to":.string("chosen@example.test"),"body":.string("Private draft preview")])
            func call(_ action: String, _ actor: UUID, _ extra: [String:CJ]) async throws -> CJ {
                let base: [String:CJ] = ["action":.string(action),"hostCapabilities":HostCapability.advertisement,
                    "binding":.id(page.id),"version":.int(page.version),"area":.id(page.area),
                    "presentationVersion":.int(4)]
                return try await service.invokePage(.object(base.merging(extra) { $1 }),device:actor)
            }
            let pending = try await call("invoke",remote,["requestID":.id(key),"operation":.string("localdraft"),
                "input":fields,"readOnly":.bool(false)])
            try #require(pending["status"] == .string("waiting"))
            let waiting = await service.store.snapshot()
            let row = try #require(waiting.components.receipts[key])
            #expect(row["payload"] == nil && row["summary"] == nil && row["review"] == nil)
            let encoded = String(decoding:try JSONEncoder().encode(waiting),as:UTF8.self)
            #expect(!encoded.contains("chosen@example.test") && !encoded.contains("Private draft preview"))
            let other = try waiting.componentPending(area:page.area, device:owner)
            #expect(other["items"]?.list.first?["status"] == .string("waiting"))
            #expect(other["items"]?.list.first?["summary"] == nil)
            let review = try await call("approve",owner,["approval":.id(key),"inspect":.bool(true)])
            #expect(review["summary"]?.text.contains("chosen@example.test") == true)
            let digest = try #require(review["reviewDigest"])
            for restart in [false,true] {
                var copy = waiting
                if restart { copy.recoverChatQueue() } else { copy.pruneAppleReviews(expiring:key) }
                #expect(copy.components.receipts[key]?["status"] == .string("denied"))
                #expect(copy.context.appleReviews[key] == nil)
                #expect(try copy.componentPending(area:page.area,device:remote)["items"] == .array([]))
            }
            let rejected = try await call("approve",owner,["approval":.id(key),"reviewDigest":digest,"allow":.bool(false)])
            #expect(rejected["status"] == .string("denied"))
            let final = await service.store.snapshot()
            #expect(final.context.appleReviews[key] == nil && (final.components.mail?.drafts.count ?? 0) == 0)
            await #expect(throws:(any Error).self) {
                try await call("approve",remote,["approval":.id(key),"allow":.bool(true)])
            }
        }

        func refresh(_ inbox: Inbox, at time: Date = .now, disconnect: Bool = false) async throws -> AutomationRule {
            _ = try await service.triggerAutomation(.object(["action":.string("runRule"),
                "requestID":.id(UUID()),"rule":.id(inbox.rule)]),device:remote)
            let model = ModelGateway(host:service.host,store:service.store,chatGPT:service.chatGPT,
                                     localModels:service.localModels,client:ModelClient())
            let delivery = ComponentDelivery(testHostHandler:{ request in
                let result = try await SyncHost.execute(request,transport:peer.transport)
                if disconnect {
                    let current = await service.store.snapshot()
                    #expect(try current.components.checkpoint(inbox.rule)?.draft?.complete == true)
                    let receipt = try await gateway.manage(.object(["action":.string("disconnect"),
                        "connection":.id(inbox.account.id),"revision":.int(current.contextRevision ?? 0)]),
                        device:owner,service:service)
                    #expect(receipt == .object(["local":.string("disconnected"),"provider":.string("notRequested")]))
                }
                return result
            })
            try await service.automationTick(gateway:model,now:time,delivery:delivery)
            let final = await service.store.snapshot()
            return try final.automation(#require(final.components.rules[inbox.rule]))
        }

        func pause(_ inbox: Inbox, enabled: Bool) async throws {
            _ = try await gateway.manage(.object(["action":.string("pauseRule"),"rule":.id(inbox.rule),
                "enabled":.bool(enabled),"revision":.int(await service.store.snapshot().contextRevision ?? 0)]),
                device:remote,service:service)
        }
    }

    @Test(.enabled(if:MailStatisticsTests.path != nil)) func offlineReopenAndRevoke() async throws {
        let path = try #require(MailStatisticsTests.path)
        let archive = try ComponentArchive.unpack(Data(contentsOf:URL(filePath:path)))
        try await IMAPTests().loopback { peer in
            let host = try Host(environment:["AIDES_DATA_DIR":peer.root.appending(path:"workspace").path])
            let service = try await AidesService(host:host)
            let owner = PairedDevice(name:"Host"), remote = PairedDevice(name:"Remote")
            let a = Area(name:"First",icon:.book,sortOrder:0), b = Area(name:"Second",icon:.book,sortOrder:1)
            let registry = ComponentRegistry(workspace:host.directory)
            let installation = try await service.store.update { state in
                state.app.devices += [owner,remote]
                var profile = DeviceProfile(owner.id,alias:"Host")
                profile.verifiedHost = true
                state.devices = DeviceBoard()
                state.devices?.host = owner.id
                state.devices?.profiles = [profile]
                state.app.areas += [a,b]
                try registry.install(archive,state:&state)
                let id = try #require(state.installed?.values.first?.installation)
                state.components.areaMembers = [a.id:[id.uuidString],b.id:[id.uuidString]]
                return id
            }
            let lab = Lab(service:service,registry:registry,installation:installation,owner:owner.id,remote:remote.id,peer:peer)
            let first = try await lab.connect(area:a,second:false)
            try await lab.checkPrivateDraft(first.view)
            let second = try await lab.connect(area:b,second:true)
            #expect(try await lab.invoke(first.widget,"pending") == .object(["status":.string("empty")]))
            #expect(peer.calls.isEmpty)
            for inbox in [first,second] {
                let rule = try await lab.refresh(inbox)
                #expect(rule.status == .completed && rule.modelCalls == 0)
                let rows = try await service.store.snapshot().components.checkpoint(inbox.rule)?.committed?.rows
                #expect(Set(rows?.keys.map { $0 } ?? []) == ["mail.pending","inbox"])
                let ungranted = try await service.store.update { state in
                    try state.saveBinding(.object(["installation":.id(installation),"area":.id(inbox.source.area),
                        "kind":.string("widget"),"entry":.string("imap-today"),
                        "connector":.id(inbox.source.id)]),registry:registry)
                    return try #require(state.bindings?.last)
                }
                await #expect(throws:(any Error).self) { try await lab.invoke(ungranted,"today") }
            }
            #expect(try await lab.invoke(first.widget,"pending")["count"] == .int(1))
            #expect(try await lab.invoke(second.widget,"pending")["count"] == .int(0))
            let row = try #require(try await lab.invoke(first.view,"inbox")["items"]?.list.first)
            let before = peer.calls.count
            let pin = ["id":try #require(row["id"]),"version":try #require(row["version"])]
            await #expect(throws:(any Error).self) { try await lab.invoke(second.view,"thread",pin) }
            #expect(peer.calls.count == before)

            try peer.mode("stat-partial")
            _ = try await lab.refresh(first)
            let previous = try await lab.invoke(first.widget,"pending")
            #expect(previous["status"] == .string("partial") && previous["stale"] == .bool(false))
            try peer.mode("stat-drop")
            let broken = try await lab.refresh(first)
            #expect(broken.syncIssue != nil)
            let offline = peer.calls.count
            let stale = try await lab.invoke(first.widget,"pending")
            #expect(stale["updated"] == previous["updated"] && stale["stale"] == .bool(true))
            let fields = try #require(SMTPMessageTests.input(["local":.string(""),"revision":.string("")]).objectValue)
            let saved = try await lab.invoke(first.view,"localdraft",fields)
            let local = ["local":try #require(saved["local"]),"revision":try #require(saved["revision"])]
            let restarted = try await AidesService(host:host)
            let resumed = Lab(service:restarted,registry:registry,installation:installation,owner:owner.id,remote:remote.id,peer:peer)
            #expect(try await resumed.invoke(first.widget,"pending") == stale)
            #expect(try await resumed.invoke(first.view,"localopen",local)["body"] == fields["body"])
            await #expect(throws:(any Error).self) { try await resumed.invoke(second.view,"localopen",local) }
            let edit = fields.merging(local) { _,new in new }
            _ = try await resumed.invoke(first.view,"localdraft",edit)
            await #expect(throws:(any Error).self) { try await resumed.invoke(first.view,"localopen",local) }
            #expect(peer.calls.count == offline)

            try peer.mode("normal")
            let retry = try #require(broken.retryAfter)
            let recovered = try await resumed.refresh(first,at:Date(timeIntervalSince1970:Double(retry + 1)))
            #expect(recovered.status == .completed && recovered.syncIssue == nil)
            #expect(try await resumed.invoke(first.widget,"pending")["status"] == .string("ok"))
            try await resumed.pause(first,enabled:false)
            #expect(try await resumed.invoke(first.widget,"pending") == .object(["status":.string("empty")]))
            try await resumed.pause(first,enabled:true)
            let revoked = try await resumed.refresh(first,disconnect:true)
            #expect(revoked.status == .revoked && revoked.result == nil && revoked.current == nil)
            #expect(await restarted.store.snapshot().components.sync?[first.rule] == nil)
            #expect(throws:ComponentAdapterError.unavailable) { _ = try HostAccountVault(host:host).read(first.account) }
            await #expect(throws:(any Error).self) { try await resumed.invoke(first.widget,"pending") }
            #expect(try await resumed.refresh(second).status == .completed)
            #expect(try await resumed.invoke(second.widget,"pending")["count"] == .int(0))
            #expect(try await resumed.invoke(second.view,"inbox")["items"]?.list.count == 3)
            try peer.mode("stat-refuse")
            let refused = try await resumed.refresh(second)
            #expect(refused.status == .revoked && !refused.enabled && refused.result == nil)
            #expect(await restarted.store.snapshot().components.sync?[second.rule] == nil)
            #expect(try await resumed.invoke(second.widget,"pending") == .object(["status":.string("empty")]))
            await #expect(throws:(any Error).self) { try await resumed.refresh(second) }
            #expect(!peer.calls.contains("APPEND") && !peer.calls.contains("STORE"))
        }
    }
}
#endif
