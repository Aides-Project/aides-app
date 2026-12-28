import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct AutomationAuthorizationTests {
    struct Fixture {
        let root: URL
        let service: AidesService
        let host = PairedDevice(name:"Studio")
        let creator = PairedDevice(name:"Laptop")
        let manager = PairedDevice(name:"Other")
        let binding: ComponentBinding
        let dataset: UUID
        let workspace: UUID

        init(clockScript: Bool = false) async throws {
            root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
            let server = try AidesServer.Host(environment:["AIDES_DATA_DIR":root.appending(path:"workspace").path,
                "AIDES_MODEL_CACHE_DIR":root.appending(path:"models").path])
            service = try await AidesService(host:server)
            let manifest = #"""
            {"id":"fixture","name":"Fixture","schemaVersion":1,"minAidesVersion":"0.8.0","version":"1.0.0",
             "connectors":[{"id":"items","name":"Items","entry":"connector/items.json"}]}
            """#
            let child = clockScript ? #"""
              {"id":"page","name":"Page","availability":["script"],"effects":["read"],
               "input":{"type":"object"},"output":{"type":"object"},
               "execution":{"adapter":"storage","action":"list","collection":"records"}},
              """# : ""
            let execution = clockScript
                ? #"{"adapter":"javascript","script":"connector/scripts/clock.js","reads":["page"]}"#
                : #"{"adapter":"storage","action":"list","collection":"records"}"#
            let definition = #"""
            {"datasets":[{"id":"items","name":"Items","version":1,"collections":[{"id":"records",
             "schema":{"type":"object","properties":{"id":{"type":"string"},"version":{"type":"integer"},
             "date":{"type":"string"},"title":{"type":"string"}}}}]}],
             "operations":[\#(child){"id":"list","name":"List","availability":["automation"],"effects":["read"],
             "input":{"type":"object"},"output":{"type":"object"},
             "execution":\#(execution)}],
             "notices":[{"id":"due","slot":"items","collection":"records","dateField":"date","titleField":"title"}]}
            """#
            var package = ["component.json":Data(manifest.utf8),"connector/items.json":Data(definition.utf8)]
            if clockScript {
                package["connector/scripts/clock.js"] = Data("""
                function main(input, sdk) {
                    sdk.operations.read("page", {});
                    return {day: sdk.context.today, zone: sdk.context.timeZone, instant: sdk.context.now,
                            profile: 'preferredName' in sdk.context || 'scheduleZoneRevision' in sdk.context};
                }
                """.utf8)
            }
            let files = package
            let registry = ComponentRegistry(workspace:server.directory)
            (binding,dataset,workspace) = try await service.store.update { [host,creator,manager] state in
                let area = Area(name:"Test",icon:.book,sortOrder:0)
                state.app.areas.append(area)
                state.app.devices += [host,creator,manager]
                var profile = DeviceProfile(host.id,alias:"Host",enabled:false)
                profile.verifiedHost = true
                state.devices = DeviceBoard()
                state.devices?.host = host.id
                state.devices?.profiles = [profile]
                try registry.install(LocalImport(source:"test",files:files),state:&state)
                let key = try #require(state.installed?.keys.first)
                let dataset = try #require(try state.editDataset(.object(["action":.string("createDataset"),
                    "installation":.string(key),"area":.id(area.id),"entry":.string("items"),
                    "name":.string("Synthetic")]),in:registry)["dataset"]?.uuid)
                state.components.datasets[dataset]?.records["records"] = [.object(["id":.string("one"),"version":.int(1),
                    "title":.string("Only on target"),"date":.string("2040-01-02")])]
                try state.saveBinding(.object(["installation":.string(key),"area":.id(area.id),"kind":.string("connector"),
                    "entry":.string("items"),"operations":.array(clockScript ? [.string("list"), .string("page")] : [.string("list")]),"dataset":.id(dataset)]),registry:registry)
                return (try #require(state.bindings?.last),dataset,try #require(state.workspaceID))
            }
        }

        var request: [String:CJ] {
            ["action":.string("automate"),"name":.string("Test"),"binding":.id(binding.id),"operation":.string("list"),
             "timeZone":.string("UTC"),"trigger":.string("external"),"budget":.int(8),"input":.object([:]),
             "expectedHost":.id(host.id),"workspaceID":.id(workspace)]
        }

        var record: [String:CJ] {
            request.merging(["trigger":.string("record"),"target":.id(manager.id),"notice":.string("due"),
                             "time":.string("09:00"),"preview":.bool(true)]) { _,new in new }
        }

        func dispose() { try? FileManager.default.removeItem(at:root) }
    }

    @Test func peerManagementPinsHostAndKeepsResultsPrivate() async throws {
        let f = try await Fixture()
        defer { f.dispose() }
        var state = await f.service.store.snapshot()
        for key in ["target","workspaceID","executor","expectedHost","creator","approvedBy"] {
            var forged = f.request
            forged[key] = .id(UUID())
            #expect(throws:(any Error).self) { try state.editAutomation(.object(forged),device:f.creator.id) }
        }
        #expect(throws:(any Error).self) { try state.editAutomation(.object(f.request),device:UUID()) }
        try state.editAutomation(.object(f.request),device:f.creator.id)
        let id = try #require(state.components.rules.keys.first)
        let pause = CJ.object(["action":.string("pauseRule"),"rule":.id(id),"enabled":.bool(false),"ruleVersion":.int(1)])
        try state.editAutomation(pause,device:f.manager.id)
        #expect(throws:(any Error).self) { try state.editAutomation(pause,device:f.host.id) }
        let resume = CJ.object(["action":.string("pauseRule"),"rule":.id(id),"enabled":.bool(true),"ruleVersion":.int(2)])
        #expect(throws:(any Error).self) { try state.editAutomation(resume,device:UUID()) }
        try state.editAutomation(resume,device:f.manager.id)
        let rule = try state.automation(#require(state.components.rules[id]))
        #expect(rule.device == f.creator.id && rule.approvedBy == f.manager.id && rule.executionDevice == f.host.id)
        let event = CJ.object(["action":.string("event"),"rule":.id(id),"eventID":.string("one")])
        #expect(throws:(any Error).self) { try state.enqueueAutomation(event,device:f.host.id,now:.now) }
        let run = CJ.object(["action":.string("runRule"),"rule":.id(id),"requestID":.id(UUID()),"ruleVersion":.int(3)])
        #expect(try state.enqueueAutomation(run,device:f.manager.id,now:.now)["status"] == .string("queued"))
        #expect(try state.enqueueAutomation(run,device:f.host.id,now:.now)["status"] == .string("duplicate"))
        let claimed = try #require(try state.claimAutomation(id,now:.now))
        #expect(claimed.events.first?.requestedBy == f.manager.id)
        try state.finishAutomation(id,event:#require(claimed.current),result:.string("Private"))
        let raw = try #require(state.components.rules[id])
        #expect(state.automationProjection(raw,device:f.creator.id)?["result"] == .string("Private"))
        #expect(state.automationProjection(raw,device:f.manager.id)?["result"] == nil)
        #expect(state.automationProjection(raw,device:f.host.id)?["result"] == nil)
        var changed = state
        changed.devices?.host = f.manager.id
        #expect(throws:(any Error).self) { try rule.validate(changed) }
        try state.editAutomation(.object(["action":.string("removeRule"),"rule":.id(id)]),device:f.host.id)
        #expect(state.components.rules.isEmpty)
    }

    @Test func onlyTargetMayClaimAndRevocationOrPermissionLossFencesDelivery() async throws {
        let f = try await Fixture()
        defer { f.dispose() }
        var state = await f.service.store.snapshot()
        try state.editAutomation(.object(f.record),device:f.creator.id)
        let id = try #require(state.components.rules.keys.first)
        let due = try #require(NoticePlan.date(day:"2040-01-02",time:"09:00",zone:"UTC"))
        try state.advanceNotices(id,now:due)
        func poll(_ permission:String, _ action:String = "notices") -> CJ {
            .object(["workspace":.id(f.workspace),"action":.string(action),"permission":.string(permission)])
        }
        for other in [f.host.id, f.creator.id] {
            let items = try state.notices(poll("authorized"),device:other,now:due)
            #expect(items["items"]?.list.isEmpty == true && items["subscribed"] == .bool(false))
        }
        let target = f.manager.id
        #expect(try state.notices(poll("denied"),device:target,now:due)["items"]?.list.isEmpty == true)
        _ = try state.notices(poll("denied","noticePermission"),device:target,now:due)
        _ = try state.notices(poll("authorized","noticePermission"),device:f.creator.id,now:due)
        let raw = try #require(state.components.rules[id])
        let projection = try #require(state.automationProjection(raw,device:f.host.id))
        #expect(projection["target"] == .id(target) && projection["permission"] == .string("denied"))
        #expect(projection["notification"] == nil && projection["result"] == nil)
        var offline = state
        try offline.advanceNotices(id,now:due+3600)
        #expect(try offline.notices(poll("authorized"),device:target,now:due+3600)["items"]?.list.isEmpty == true)
        let items = try #require(try state.notices(poll("authorized"),device:target,now:due+1)["items"]?.list)
        #expect(items.count == 1 && items.first?["title"] == .string("Only on target"))
        #expect(try state.notices(poll("authorized"),device:target,now:due+1)["items"]?.list.isEmpty == true)
        let confirm = CJ.object(["action":.string("notices"),"workspace":.id(f.workspace),"permission":.string("authorized"),
                                 "confirm":try #require(items.first?["event"])])
        #expect(try state.notices(confirm,device:target,now:due+2)["confirmed"] == .bool(true))
        for device in [target, f.creator.id, f.host.id] {
            var revoked = state
            revoked.retireSyncs(device:device)
            #expect(try revoked.notices(confirm,device:target,now:due+2)["confirmed"] == nil)
            #expect(revoked.components.rules[id]?["enabled"] == .bool(false))
        }
    }

    @Test func simultaneousManualRequestsHaveOneClaimAndRevokedRequesterCannotPublish() async throws {
        let f = try await Fixture()
        defer { f.dispose() }
        let id = try await f.service.store.update { state in
            try state.editAutomation(.object(f.request),device:f.creator.id)
            return try #require(state.components.rules.keys.first)
        }
        let request = CJ.object(["action":.string("runRule"),"rule":.id(id),"requestID":.id(UUID())])
        async let left = f.service.triggerAutomation(request,device:f.manager.id)
        async let right = f.service.triggerAutomation(request,device:f.manager.id)
        let statuses = try await [left,right].compactMap { $0["status"]?.text }
        #expect(Set(statuses) == ["queued","duplicate"])
        let event = try await f.service.store.update { state in try #require(try state.claimAutomation(id,now:.now)?.current) }
        _ = try await f.service.revoke(f.manager.id)
        try await f.service.store.update { state in try state.finishAutomation(id,event:event,result:.string("late")) }
        let state = await f.service.store.snapshot()
        #expect(state.components.rules[id]?["enabled"] == .bool(true))
        #expect(state.components.rules[id]?["result"] == nil && state.components.rules[id]?["current"] == nil)
        await #expect(throws:(any Error).self) { try await f.service.triggerAutomation(request,device:f.manager.id) }
    }

    @Test func gatewayPersistsExactlyOneCrossDeviceClaimAndRespectsCancellation() async throws {
        let f = try await Fixture()
        defer { f.dispose() }
        let gateway = OperationGateway(registry:ComponentRegistry(workspace:f.service.host.directory))
        let revision = try await gateway.manage(.object(["action":.string("revision")]),device:f.creator.id,service:f.service)
        #expect(revision["remoteNotifications"] == .bool(true))
        // Place a real-clock UTC slot in the current minute. A synthetic
        // authorization window begins two minutes earlier.
        let date = Date.now
        var calendar = Calendar(identifier:.gregorian)
        calendar.timeZone = TimeZone.gmt
        let components = calendar.dateComponents([.year,.month,.day,.hour,.minute],from:date)
        let day = String(format:"%04d-%02d-%02d",components.year ?? 0,components.month ?? 0,components.day ?? 0)
        var body = f.record
        body["time"] = .string(String(format:"%02d:%02d",components.hour ?? 0,components.minute ?? 0))
        body["hostCapabilities"] = HostCapability.advertisement
        body["revision"] = revision["revision"]
        _ = try await gateway.manage(.object(body),device:f.creator.id,service:f.service)
        let id = try await f.service.store.update { state in
            let id = try #require(state.components.rules.keys.first)
            let now = Int(date.timeIntervalSince1970)
            var rule = try state.automation(#require(state.components.rules[id]))
            rule.notification?.since = now-120
            state.components.rules[id] = try .encoding(rule)
            state.components.datasets[f.dataset]?.records["records"] = [.object(["id":.string("one"),"version":.int(1),
                "title":.string("Only on target"),"date":.string(day)])]
            try state.advanceNotices(id,now:now)
            return id
        }
        let permission = CJ.object(["action":.string("noticePermission"),"workspace":.id(f.workspace),"permission":.string("denied")])
        _ = try await gateway.manage(permission,device:f.manager.id,service:f.service)
        let poll = CJ.object(["action":.string("notices"),"workspace":.id(f.workspace),"permission":.string("authorized")])
        async let left = gateway.manage(poll,device:f.manager.id,service:f.service)
        async let right = gateway.manage(poll,device:f.manager.id,service:f.service)
        let items = try await [left,right].flatMap { $0["items"]?.list ?? [] }
        #expect(items.count == 1)
        let event = try #require(items.first?["event"])
        let confirm = CJ.object(["action":.string("notices"),"workspace":.id(f.workspace),
                                 "permission":.string("authorized"),"confirm":event])
        #expect(try await gateway.manage(confirm,device:f.manager.id,service:f.service)["confirmed"] == .bool(true))
        #expect(try await gateway.manage(confirm,device:f.creator.id,service:f.service)["confirmed"] == nil)
        let state = await f.service.store.snapshot()
        let pause = CJ.object(["action":.string("pauseRule"),"rule":.id(id),"enabled":.bool(false),
                               "revision":.int(state.contextRevision ?? 0),"workspaceID":.id(f.workspace)])
        _ = try await gateway.manage(pause,device:f.host.id,service:f.service)
        #expect(try await gateway.manage(confirm,device:f.manager.id,service:f.service)["confirmed"] == nil)
    }

    @Test func legacyNoticeRetainsItsOriginalRecipientAndGrantLock() async throws {
        let f = try await Fixture()
        defer { f.dispose() }
        var state = await f.service.store.snapshot()
        var body = f.record
        body["target"] = .id(f.creator.id)
        try state.editAutomation(.object(body),device:f.creator.id)
        let id = try #require(state.components.rules.keys.first)
        var raw = try #require(state.components.rules[id]?.objectValue)
        for key in ["executor","recipient","approvedBy","editedBy"] { raw[key] = nil }
        raw["lock"] = .string(try state.automationLock(binding:f.binding,operation:"list",input:.object([:]),
            device:f.creator.id,model:nil,executor:nil,recipient:nil))
        state.components.rules[id] = .object(raw)
        let legacy = try state.automation(.object(raw))
        try legacy.validate(state)
        #expect(legacy.notificationDevice == f.creator.id)
        let due = try #require(NoticePlan.date(day:"2040-01-02",time:"09:00",zone:"UTC"))
        try state.advanceNotices(id,now:due)
        let poll = CJ.object(["action":.string("notices"),"workspace":.id(f.workspace)])
        #expect(try state.notices(poll,device:f.manager.id,now:due)["items"]?.list.isEmpty == true)
        #expect(try state.notices(poll,device:f.creator.id,now:due)["items"]?.list.count == 1)
    }
}
