import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

private actor ForecastSource {
    var calls = 0
    let statuses:[Int]
    init(_ statuses:[Int]) { self.statuses = statuses }
    func reply(_ request:URLRequest) throws -> (Data,HTTPURLResponse) {
        let url = try #require(request.url)
        #expect(url.host == "api.open-meteo.com" && request.httpMethod == "GET")
        #expect(request.value(forHTTPHeaderField:"Authorization") == nil)
        #expect(url.query?.contains("latitude=-37") == true && url.query?.contains("longitude=145") == true)
        let status = statuses[min(calls,statuses.count-1)]
        calls += 1
        if status == 304 { #expect(request.value(forHTTPHeaderField:"If-None-Match") == "\"v1\"") }
        let response = try #require(HTTPURLResponse(url:url,statusCode:status,httpVersion:nil,headerFields:["ETag":"\"v1\""]))
        let body = #"{"current":{"temperature_2m":18.2,"precipitation":0,"wind_speed_10m":5,"time":"2034-05-08T13:00"},"current_units":{"temperature_2m":"°C"},"daily":{"temperature_2m_min":[9,8,7],"temperature_2m_max":[19,20,21],"time":["2034-05-08","2034-05-09","2034-05-10"]},"private":"omit me"}"#
        return (status == 200 ? Data(body.utf8) : Data(),response)
    }
}

struct ScheduledComponentTests {
    private static var folder:String? { ProcessInfo.processInfo.environment["AIDES_SCHEDULE_ARCHIVES"] }
    private struct Sandbox {
        let service:AidesService
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        let device = PairedDevice(name:"One")
        let peer = PairedDevice(name:"Two")
        let area = Area(name:"Synthetic",icon:.book,sortOrder:0)
        let binding:ComponentBinding
        let page:ComponentBinding
        let dataset:UUID?
        init(_ name:String) async throws {
            let folder = try #require(ScheduledComponentTests.folder)
            let archive = try ComponentArchive.unpack(Data(contentsOf:URL(fileURLWithPath:folder+"/"+name+"-1.0.0.zip")))
            let host = try AidesServer.Host(environment:["AIDES_DATA_DIR":root.appending(path:"workspace").path,
                "AIDES_MODEL_CACHE_DIR":root.appending(path:"models").path])
            service = try await AidesService(host:host)
            let registry = ComponentRegistry(workspace:host.directory)
            (binding,page,dataset) = try await service.store.update { [area,device,peer] state in
                state.app.devices += [device,peer]
                state.app.areas.append(area)
                try registry.install(archive,state:&state)
                let key = try #require(state.installed?.keys.first)
                let weather = name == "weather"
                let entry = weather ? "forecast" : name
                var settings:[String:CJ] = ["installation":.string(key),"area":.id(area.id),"kind":.string("connector"),
                    "entry":.string(entry),"operations":.array([.string(weather ? "forecast" : "list")])]
                if weather {
                    settings["configuration"] = .object(["latitude":.int(-37),"longitude":.int(145),"temperature_unit":.string("celsius")])
                } else {
                    settings["dataset"] = try state.editDataset(.object(["action":.string("createDataset"),"installation":.string(key),
                        "area":.id(area.id),"entry":.string(entry),"name":.string("Study")]),in:registry)["dataset"]
                }
                try state.saveBinding(.object(settings),registry:registry)
                let grant = try #require(state.bindings?.last)
                try state.saveBinding(.object(["installation":.string(key),"area":.id(area.id),"kind":.string("view"),
                    "entry":.string(name),"connector":.id(grant.id)]),registry:registry)
                return (grant,try #require(state.bindings?.last),settings["dataset"]?.uuid)
            }
        }
        func dispose() { try? FileManager.default.removeItem(at:root) }
        func request(_ op:String,_ trigger:String) -> [String:CJ] {
            ["action":.string("automate"),"name":.string("Synthetic"),"binding":.id(binding.id),"operation":.string(op),
             "timeZone":.string("Australia/Melbourne"),"trigger":.string(trigger),"budget":.int(8),"input":.object([:])]
        }
    }

    @Test func widgetReadsStayWithinPublishedOrLocalData() throws {
        func operation(_ adapter: String, _ capability: String = "", _ action: String = "",
                       _ effects: [String] = ["read"], cached: Bool = false) -> CJ {
            .object(["effects": .array(effects.map(CJ.string)), "execution": .object([
                "adapter": .string(adapter), "capability": .string(capability),
                "action": .string(action), "refresh": .bool(cached)
            ])])
        }
        try WidgetReads.requireLocalProjection(operation("storage"), child: true)
        try WidgetReads.requireLocalProjection(operation("javascript"), child: false)
        try WidgetReads.requireLocalProjection(operation("host", "service", "read"), child: false)
        try WidgetReads.requireLocalProjection(operation("http", cached: true), child: false)
        for op in [operation("http"), operation("host", "sync", "read"),
                   operation("host", "service", "write"), operation("storage", "", "", ["read", "write"]),
                   operation("javascript", "", "", ["read", "outbound"]),
                   operation("host", "model", "read"), operation("unknown")] {
            #expect(throws: ComponentAdapterError.denied) { try WidgetReads.requireLocalProjection(op, child: false) }
        }
        for op in [operation("javascript"), operation("http", cached: true), operation("host", "service", "read")] {
            #expect(throws: ComponentAdapterError.denied) { try WidgetReads.requireLocalProjection(op, child: true) }
        }
    }

    @Test func strictClockAndBoundaries() throws {
        #expect(NoticePlan.date(day:"2026-10-04",time:"02:30",zone:"Australia/Melbourne") == nil)
        #expect(NoticePlan.date(day:"2026-04-05",time:"02:30",zone:"Australia/Melbourne") ==
            Int(try Date("2026-04-04T15:30:00Z",strategy:.iso8601).timeIntervalSince1970))
        #expect(NoticePlan.date(day:"2026-02-30",time:"08:00",zone:"UTC") == nil)
        let e:CJ = .object(["resourceFields":.array(["region","project","branch"].map(CJ.string)),
                             "pagination":.array([.string("offset")])])
        let scope = BoundService(e,legacy:false)
        #expect(try BoundService.resolve(e,selector:"one/two/three",config:.object([:]),legacy:false)["branch"]?.text == "three")
        #expect(throws:ComponentAdapterError.denied) { try BoundService.resolve(e,selector:"one/two",config:.object([:]),legacy:false) }
        #expect(scope.permits(.object(["offset":.int(5)]),from:.object([:])))
        #expect(!scope.permits(.object(["page":.int(5)]),from:.object([:])))
    }

    @Test(.enabled(if: folder != nil)) func recordRoutingAndRecovery() async throws {
        let f = try await Sandbox("reminders")
        defer { f.dispose() }
        var state = await f.service.store.snapshot()
        var p = f.request("list","record")
        p["target"] = .id(f.device.id)
        p["time"] = .string("09:00")
        p["notice"] = .string("due")
        var invalid = p
        invalid["target"] = .id(UUID())
        #expect(throws:(any Error).self) { try state.editAutomation(.object(invalid),device:f.peer.id) }
        var remote = state
        try remote.editAutomation(.object(p),device:f.peer.id)
        let remoteID = try #require(remote.components.rules.keys.first)
        let remoteRule = try remote.automation(#require(remote.components.rules[remoteID]))
        #expect(remoteRule.device == f.peer.id && remoteRule.notificationDevice == f.device.id)
        try state.editAutomation(.object(p),device:f.device.id)
        #expect(throws:(any Error).self) { try state.editAutomation(.object(p),device:f.device.id) }
        let id = try #require(state.components.rules.keys.first)
        let data = try #require(f.dataset)
        let workspace = try #require(state.workspaceID)
        let time = try #require(NoticePlan.date(day:"2040-01-02",time:"09:00",zone:"Australia/Melbourne"))
        func record(_ id:String, _ hour:String, _ version:Int = 1, _ status:String = "pending") -> CJ {
            .object(["id":.string(id),"version":.int(version),"date":.string("2040-01-02"),"time":.string(hour),
                "zone":.string("Australia/Melbourne"),"title":.string("Private title"),"status":.string(status)])
        }
        state.components.datasets[data]?.records["reminders"] = [record("1","09:00"),record("2","09:00"),record("3","10:00"),record("4","09:00",1,"cancelled")]
        try state.advanceNotices(id,now:time-1)
        #expect(state.components.rules[id]?["spent"] == .int(0))
        try state.advanceNotices(id,now:time)
        let poll = CJ.object(["action":.string("notices"),"workspace":.id(workspace)])
        var edited = state
        var raw = try #require(edited.components.rules[id]?.objectValue)
        raw["budget"] = .int(2)
        let plan = try edited.automation(.object(raw))
        let first = try #require(plan.notification?.items.first { $0.record == "1" })
        edited.components.rules[id] = try .encoding(plan)
        var updated = try #require(record("1","09:00",2).objectValue)
        updated["title"] = .string("Revised title")
        edited.components.datasets[data]?.records["reminders"] = [.object(updated),record("2","09:00")]
        edited.components.datasets[data]?.revision += 1
        try edited.advanceNotices(id,now:time+1)
        let queue = try edited.automation(#require(edited.components.rules[id]))
        let replacement = try #require(queue.notification?.items.first { $0.record == "1" })
        #expect(queue.spent == 2 && replacement.version == 2 && replacement.id != first.id)
        #expect(try edited.notices(poll,device:f.device.id,now:time+1)["items"]?.list.count == 2)
        edited.components.datasets[data]?.records["reminders"] = [record("1","09:00",3),record("2","09:00")]
        edited.components.datasets[data]?.revision += 1
        try edited.advanceNotices(id,now:time+2)
        #expect(try edited.notices(poll,device:f.device.id,now:time+2)["items"]?.list.count == 0)
        #expect(try state.notices(poll,device:f.peer.id,now:time)["items"]?.list.count == 0)
        let response = try state.notices(poll,device:f.device.id,now:time)
        let items = try #require(response["items"]?.list)
        try #require(items.count == 2)
        #expect(items.allSatisfy { $0["title"] == .string("") })
        let persisted = try JSONEncoder().encode(state.components)
        state.components = try JSONDecoder().decode(ComponentWorkspace.self,from:persisted)
        try state.recoverAutomations()
        #expect(try state.notices(poll,device:f.device.id,now:time)["items"]?.list.count == 0)
        var click:[String:CJ] = ["action":.string("openNotice"),"event":try #require(items[0]["event"]),"workspace":.id(workspace)]
        let selection = try state.notices(.object(click),device:f.device.id,now:time)
        #expect(selection["view"] == .id(f.page.id))
        #expect(selection["operation"] == .string("list") && selection["recordVersion"] == .int(1))
        #expect(throws:(any Error).self) { try state.notices(.object(click),device:f.peer.id,now:time) }
        _ = try state.notices(.object(["action":.string("noticeReceipt"),"workspace":.id(workspace),"event":try #require(items[1]["event"]),
            "status":.string("denied")]),device:f.device.id,now:time)
        state.components.datasets[data]?.records["reminders"] = [record("1","11:00",2),record("2","09:00",2,"done"),record("3","10:00")]
        state.components.datasets[data]?.revision += 1
        try state.advanceNotices(id,now:time+1)
        #expect(throws:(any Error).self) { try state.notices(.object(click),device:f.device.id,now:time+1) }
        try state.advanceNotices(id,now:time+7210)
        let events = try #require(state.components.rules[id]?["notification"]?["items"]?.list)
        #expect(events.contains { $0["status"] == .string("missed") })
        let changed = try state.notices(poll,device:f.device.id,now:time+7210)
        #expect(changed["items"]?.list.count == 1)
        click["event"] = changed["items"]?.list.first?["event"]
        try state.editAutomation(.object(["action":.string("pauseRule"),"rule":.id(id),"enabled":.bool(false)]),device:f.device.id)
        #expect(throws:(any Error).self) { try state.notices(.object(click),device:f.device.id,now:time+7210) }
        state.uninstallComponent(f.binding.component)
        #expect(state.components.datasets[data] != nil)
        #expect(try state.notices(poll,device:f.device.id,now:time+7210)["items"]?.list.count == 0)
    }

    @Test(.enabled(if: folder != nil)) func concurrentWidgetReadersCannotJoinAPrivateCacheFlight() async throws {
        let f = try await Sandbox("weather")
        defer { f.dispose() }
        let registry = ComponentRegistry(workspace: f.service.host.directory)
        let (widget, id) = try await f.service.store.update { state in
            try state.saveBinding(.object(["installation":.string(f.binding.component), "area":.id(f.area.id),
                "kind":.string("widget"), "entry":.string("current"), "connector":.id(f.binding.id)]), registry:registry)
            let widget = try #require(state.bindings?.last)
            var p = f.request("forecast", "schedule")
            p["schedule"] = .string("08:00")
            p["network"] = .bool(true)
            try state.editAutomation(.object(p), device:f.device.id)
            return (widget, try #require(state.components.rules.keys.first))
        }
        let mock = ForecastSource([200])
        let io = ComponentDelivery(transport:{ try await mock.reply($0) })
        let service = f.service
        let gateway = ModelGateway(host:service.host,store:service.store,chatGPT:service.chatGPT,
                                   localModels:service.localModels,client:ModelClient())
        _ = try await service.triggerAutomation(.object(["action":.string("runRule"), "rule":.id(id),
            "requestID":.id(UUID())]), device:f.peer.id)
        try await service.automationTick(gateway:gateway,delivery:io)
        @Sendable func read(_ device: UUID, from widget: ComponentBinding) async throws -> CJ {
            let response = try await service.invokePage(.object(["action":.string("invoke"), "binding":.id(widget.id),
                "version":.int(widget.version), "area":.id(widget.area), "operation":.string("forecast"),
                "readOnly":.bool(true), "input":.object([:]), "presentationVersion":.int(4),
                "requestID":.id(UUID()), "hostCapabilities":HostCapability.advertisement]), device:device, delivery:io)
            return try #require(response["data"])
        }
        async let shared = read(f.device.id, from: widget)
        async let peer = read(f.peer.id, from: widget)
        let (first, second) = try await (shared, peer)
        #expect(first == second && first["cacheState"] == .string("cached"))
        #expect(await mock.calls == 1)

        // Simulate a pre-upgrade cache. The other reader has its own ordinary
        // View grant to fetch a fresh forecast, never the private cached value.
        try await service.store.update { state in
            var fields = try #require(state.components.rules[id]?.objectValue)
            fields["workspaceResultPin"] = nil
            var result = try #require(fields["result"]?.objectValue)
            result["temp"] = .number(-25)
            fields["result"] = .object(result)
            state.components.rules[id] = .object(fields)
        }
        async let original = read(f.device.id, from: widget)
        await #expect(throws: (any Error).self) { try await read(f.peer.id, from: widget) }
        let cached = try await original
        #expect(cached["temp"] == .number(-25) && cached["cacheState"] == .string("cached"))
        #expect(await mock.calls == 1)
        let live = try await read(f.peer.id, from: f.page)
        #expect(live["temp"] == .number(18.2) && live["cacheState"] == .string("live"))
        #expect(await mock.calls == 2)
    }

    @Test(.enabled(if: folder != nil)) func fixedReadCacheAndBudget() async throws {
        let f = try await Sandbox("weather")
        defer { f.dispose() }
        let id = try await f.service.store.update { state in
            var p = f.request("forecast","schedule")
            p["schedule"] = .string("08:00")
            #expect(throws:(any Error).self) { try state.editAutomation(.object(p),device:f.device.id) }
            p["network"] = .bool(true)
            try state.editAutomation(.object(p),device:f.device.id)
            return try #require(state.components.rules.keys.first)
        }
        let mock = ForecastSource([503,200,304,429,401])
        let service = f.service
        let gateway = ModelGateway(host:service.host,store:service.store,chatGPT:service.chatGPT,localModels:service.localModels,client:ModelClient())
        let start = try #require(await service.store.snapshot().components.rules[id]?["next"]?.intValue)
        let io = ComponentDelivery(transport:{ try await mock.reply($0) })
        for (i,expected) in ["completed","completed","failed","revoked"].enumerated() {
            let date = Date(timeIntervalSince1970:Double(start+i*86400+1))
            try await service.automationTick(gateway:gateway,now:date,delivery:io)
            let state = await service.store.snapshot()
            let rule = try #require(state.components.rules[id])
            try #require(rule["status"]?.text == expected)
            #expect(rule["modelCalls"] == .int(0))
            let cache = state.networkCache(for:f.binding,operation:"forecast",input:.object([:]),device:f.device.id,now:date)
            #expect(state.networkCache(for:f.binding,operation:"forecast",input:.object([:]),device:f.peer.id,now:date) == cache)
            #expect(state.networkCache(for:f.binding,operation:"forecast",input:.object([:]),device:UUID(),now:date) == nil)
            #expect(state.networkCache(for:f.binding,operation:"forecast",input:.object(["resource":.string("other")]),
                                       device:f.peer.id,now:date) == nil)
            #expect(state.networkCache(for:f.binding,operation:"other",input:.object([:]),device:f.peer.id,now:date) == nil)
            var changed = f.binding
            changed.version += 1
            #expect(state.networkCache(for:changed,operation:"forecast",input:.object([:]),device:f.peer.id,now:date) == nil)
            #expect(cache?["private"] == nil)
            if expected == "revoked" { #expect(cache == nil) }
            else {
                #expect(cache?["temp"] == .number(18.2))
                #expect(cache?["cacheState"]?.text == (expected == "failed" ? "stale" : "cached"))
            }
            // Restore the original subscriber-only fixture. A conditional 304 must
            // never upgrade previously private bytes into a workspace result.
            var legacy = state
            var fields = try #require(rule.objectValue)
            fields["workspaceResultPin"] = nil
            legacy.components.rules[id] = .object(fields)
            #expect(legacy.networkCache(for:f.binding,operation:"forecast",input:.object([:]),device:f.peer.id) == nil)
            #expect(legacy.networkCache(for:f.binding,operation:"forecast",input:.object([:]),device:f.device.id,now:date) == cache)
            if i == 0 {
                let next = date.addingTimeInterval(86400)
                let event = try #require(try legacy.claimAutomation(id,now:next)?.current)
                try legacy.finishAutomation(id,event:event,result:rule["result"],now:next)
                #expect(legacy.networkCache(for:f.binding,operation:"forecast",input:.object([:]),device:f.peer.id) == nil)
                #expect(state.networkCache(for:f.binding,operation:"forecast",input:.object([:]),device:f.peer.id,
                                           now:next.addingTimeInterval(3601))?["cacheState"] == .string("stale"))
            }
            let count = await mock.calls
            try await service.automationTick(gateway:gateway,now:date,delivery:io)
            #expect(await mock.calls == count)
        }
        #expect(await mock.calls == 5)
    }
}
