#if DEBUG
import AidesCore
import Foundation
import Testing
import Vapor
@testable import AidesServer

private struct MonitorFixture: Sendable {
    let service: AidesService
    let owner = PairedDevice(name:"Same name")
    let peer = PairedDevice(name:"Same name")
    let grant = UUID()
    let page: ComponentBinding
    let widget: ComponentBinding
    let selector: SystemSelection
    let connector: ComponentBinding

    init(_ root: URL, remote:Bool = false, cloud:Bool = false) async throws {
        let host = try Host(environment:["AIDES_DATA_DIR":root.path])
        service = try await AidesService(host:host, cloudCatalog:{ _,_ in [.init(id:"gpt-test",name:"Fixture")] })
        let manifest = #"""
        {"id":"demo","name":"Demo","schemaVersion":1,"minAidesVersion":"0.8.0","version":"1.0.0",
         "connectors":[{"id":"source","name":"Source","entry":"connector/source.json"}],
         "views":[{"id":"panel","name":"Panel","entry":"views/panel.json","requires":["connector:source"]}],
         "widgets":[{"id":"small","name":"Small","entry":"widgets/small.json","requires":["connector:source"]}]}
        """#
        let spec = #"""
        {"resources":[{"id":"startup","type":"device"}],"operations":[
          {"id":"sample","name":"Sample","effects":["read"],"availability":["view","widget","agent"],
           "resources":["startup"],"input":{"type":"object","additionalProperties":true},
           "output":{"type":"object","additionalProperties":true},
           "execution":{"adapter":"host","capability":"system","action":"sample","version":1}}]}
        """#
        let panel = #"""
        {"title":"Panel","dataSources":[{"id":"stats","operation":"sample"}],"layout":[{"type":"text","text":"Panel"}]}
        """#
        let archive = LocalImport(source:"test",files:["component.json":Data(manifest.utf8),
            "connector/source.json":Data(spec.utf8),"views/panel.json":Data(panel.utf8),"widgets/small.json":Data(panel.utf8)])
        let registry = ComponentRegistry(workspace:host.directory)
        selector = SystemSelection(device:remote ? peer.id : owner.id,grant:grant,cloud:cloud)
        (connector,page,widget) = try await service.store.update { [owner,peer,selector] state in
            state.app.devices += [owner,peer]
            var board = DeviceBoard()
            board.host = owner.id
            board.profiles = [owner,peer].map {
                var profile = DeviceProfile($0.id, alias:"SECRET",
                    samplingID:$0.id == selector.device ? selector.grant : UUID())
                profile.verifiedHost = $0.id == owner.id
                return profile
            }
            state.devices = board
            let area = Area(name:"Area",icon:.book,sortOrder:0)
            state.app.areas.append(area)
            try registry.install(archive,state:&state)
            let id = try #require(state.installed?.keys.first)
            try state.saveBinding(.object(["installation":.string(id),"area":.id(area.id),"kind":.string("connector"),
                "entry":.string("source"),"eligible":.bool(cloud),"operations":.array([.string("sample")]),
                "resources":.array([.string(selector.selector)])]),registry:registry)
            let connector = try #require(state.bindings?.last)
            func bind(_ kind:String, _ entry:String) throws -> ComponentBinding {
                try state.saveBinding(.object(["installation":.string(id),"area":.id(area.id),"kind":.string(kind),
                    "entry":.string(entry),"connector":.id(connector.id)]),registry:registry)
                return try #require(state.bindings?.last)
            }
            let view = try bind("view","panel")
            return (connector,view,try bind("widget","small"))
        }
    }

    static func sample(collecting: Bool = false, age: TimeInterval = 0) throws -> SystemSample {
        let cpu = collecting ? #""cpuStatus":"collecting""# : #""cpuStatus":"ready","cpuPercent":25,"windowMs":5000"#
        let timestamp = Date.now.addingTimeInterval(-age).ISO8601Format()
        return try AppJSON.decoder().decode(SystemSample.self, from: Data("""
        {"timestamp":"\(timestamp)",\(cpu),"pressure":"normal","volumeUsedBytes":42,"volumeAvailableBytes":99}
        """.utf8))
    }

    func call(_ input:CJ = .object([:]), small:Bool = false, sender:UUID? = nil, collecting: Bool = false,
              readOnly:Bool = true, delivery:ComponentDelivery = .init()) async throws -> CJ {
        let page = small ? widget : self.page
        let sample = try Self.sample(collecting: collecting, age: collecting ? 2 : 0)
        let response = try await SystemSamplingHost.$testSample.withValue(sample) {
            try await service.invokePage(.object(["action":.string("invoke"),
                "hostCapabilities":HostCapability.advertisement,"binding":.id(page.id),"version":.int(page.version),
                "area":.id(page.area),"operation":.string("sample"),"requestID":.id(UUID()),"readOnly":.bool(readOnly),
                "input":input]),device:sender ?? peer.id,delivery:delivery)
        }
        return try #require(response["data"])
    }
}

// Exercise the real gateway with synthetic aggregates on both the host and the paired target.
@Suite(.serialized)
struct SystemSamplingHostTests {
    @Test func widgetReceivesOnlyNewSamplesFromItsOwnSession() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let fixture = try await MonitorFixture(root)
        let id = fixture.widget.id.uuidString
        let before = try await fixture.service.bootstrap(deviceID: fixture.peer.id)
        let other = try await fixture.service.bootstrap(deviceID: fixture.owner.id)
        #expect(try await fixture.call(small: true)["items"] == .array([]))
        let first = try await fixture.call(collecting: true)
        let page = try await fixture.service.changes(after: before.cursor, deviceID: fixture.peer.id, timeout: .zero)
        let disclosure = try await fixture.service.changes(after: other.cursor, deviceID: fixture.owner.id, timeout: .zero)
        #expect(page.components?.sources[id]?.content != before.components?.sources[id]?.content)
        #expect(disclosure.components?.sources[id] == other.components?.sources[id])
        let read = try await fixture.call(small: true)
        #expect(read["items"] == first["items"])
        let quiet = try await fixture.service.changes(after: page.cursor, deviceID: fixture.peer.id, timeout: .zero)
        #expect(quiet.components == nil)
        let next = try await fixture.call()
        let newer = try await fixture.service.changes(after: quiet.cursor, deviceID: fixture.peer.id, timeout: .zero)
        #expect(newer.components?.sources[id]?.content != page.components?.sources[id]?.content)
        let second = try await fixture.call(small: true, collecting: true)
        #expect(second["items"]?.list.count == 1)
        #expect(second["items"]?.list.first == next["items"]?.list.first)
        let expired = try MonitorFixture.sample(age: 16)
        try await fixture.service.store.update { state in
            let key = try WidgetSnapshotKey(fixture.connector, reader: fixture.peer.id,
                                            resource: fixture.selector.selector, state: state)
            state.publishWidget(.system(expired), for: key)
        }
        // A new widget has the same empty projection as one already on screen.
        // The supplied local test sampler would otherwise contain a fresh row.
        #expect(try await fixture.call(small: true)["items"] == .array([]))
    }

    @Test func gatewayOnlyExposesAggregateRowsAndIsolatesHistory() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await MonitorFixture(root)
        let first = try await f.call(collecting:true)
        let row = try #require(first["items"]?.list.first)
        #expect(row["cpuStatus"] == .string("collecting"))
        #expect(row["device"] == .string("host"))
        #expect(row["volumeAvailableBytes"] == .int(99))
        let bytes = try JSONEncoder().encode(first)
        let text = String(decoding:bytes,as:UTF8.self)
        for value in [f.owner.id.uuidString,f.peer.id.uuidString,f.grant.uuidString,"SECRET","Same name","/System","process"] {
            #expect(!text.contains(value))
        }
        let second = try await f.call()
        #expect(second["items"]?.list.count == 2)
        #expect(second["items"]?.list.first?["cpuStatus"] == .string("ready"))
        #expect(try await f.call(small:true)["items"]?.list.count == 1)
        #expect(try await f.call(sender:f.owner.id)["items"]?.list.count == 1)
        try await f.service.store.update { state in
            state.components.widgetLayout = [f.widget.id:.object(["hidden":.bool(true)])]
        }
        await #expect(throws:ComponentAdapterError.denied) { try await f.call(small:true) }
    }

    @Test func noImplicitTargetNoArbitraryVolumeNoCloudWithoutConsent() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await MonitorFixture(root)
        let state = await f.service.store.snapshot()
        let settings = try #require(state.components.settings[f.connector.id])
        #expect(throws:ComponentAdapterError.denied) {
            try SystemSamplingHost.selection(settings,state:state,cloud:true)
        }
        #expect(throws:ComponentAdapterError.denied) {
            try SystemSamplingHost.selection(settings,state:state,target:f.peer.id)
        }
        let cloud = SystemSelection(device:f.owner.id,grant:f.grant,cloud:true)
        #expect(try SystemSamplingHost.selection(.object(["resources":.array([.string(cloud.selector)])]),
            state:state,cloud:true,target:f.owner.id) == cloud)
        var ambiguous = state
        ambiguous.devices?.profiles.append(DeviceProfile(f.owner.id, alias: "Duplicate", samplingID: f.grant))
        #expect(throws:ComponentAdapterError.denied) {
            try SystemSamplingHost.selection(settings, state:ambiguous)
        }
        await #expect(throws:ComponentAdapterError.denied) { try await f.call(.object(["path":.string("/")])) }
        await #expect(throws:ComponentAdapterError.denied) { try await f.call(.object(["device":.id(f.peer.id)])) }
        await #expect(throws:ComponentAdapterError.denied) { try await f.call(readOnly:false) }
        try await f.service.store.update { $0.devices?.profiles[0].lastSeen = .distantPast }
        await #expect(throws:ComponentAdapterError.unavailable) { try await f.call() }
        try await f.service.store.update { $0.devices?.profiles[0].samplingID = UUID() }
        await #expect(throws:ComponentAdapterError.denied) { try await f.call() }
    }
}
#endif

#if DEBUG
private extension MonitorFixture {
    func poll(_ device:UUID, delivery:SystemDelivery? = nil) async throws -> SystemProbe? {
        let workspace = try #require(await service.store.snapshot().workspaceID)
        var call = DeviceCall(.poll, workspace:workspace)
        call.systemDelivery = delivery
        let request = try AppJSON.decoder().decode(DeviceCall.self, from:AppJSON.encoder().encode(call))
        let response = try await service.deviceCall(request,device:device)
        return try AppJSON.decoder().decode(DeviceReply.self, from:AppJSON.encoder().encode(response)).systemProbe
    }

    func claim() async throws -> SystemProbe {
        for _ in 0..<80 {
            if let probe = try await poll(peer.id) { return probe }
            try await Task.sleep(for:.milliseconds(25))
        }
        throw ComponentAdapterError.unavailable
    }
}

extension SystemSamplingHostTests {
    @Test func pairedTargetOnlyGetsOneDemandDrivenTicketAndNoReplay() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await MonitorFixture(root,remote:true)
        #expect(try await f.poll(f.peer.id) == nil)
        let result = Task { try await f.call(sender:f.owner.id) }
        defer { result.cancel() }
        let probe = try await f.claim()
        #expect(probe.grant == f.grant && probe.tickets.count == 1)
        #expect(try await f.poll(f.owner.id) == nil)
        #expect(try await f.poll(f.peer.id) == nil)
        let sample = try MonitorFixture.sample()
        let delivery = SystemDelivery(probe:probe,sample:sample)
        await #expect { try await f.poll(f.owner.id,delivery:delivery) } throws: {
            ($0 as? Abort)?.status == .forbidden
        }
        let fake = SystemDelivery(probe:SystemProbe(grant:f.grant,tickets:[UUID()]),sample:sample)
        await #expect { try await f.poll(f.peer.id,delivery:fake) } throws: {
            ($0 as? Abort)?.status == .forbidden
        }
        let stale = SystemDelivery(probe:probe, sample:try MonitorFixture.sample(age:60))
        let duplicate = SystemProbe(grant:f.grant, tickets:probe.tickets + probe.tickets)
        let wrongIdentity = SystemProbe(grant:UUID(), tickets:probe.tickets)
        for invalid in [stale, SystemDelivery(probe:duplicate,sample:sample),
                        SystemDelivery(probe:wrongIdentity,sample:sample)] {
            await #expect { try await f.poll(f.peer.id, delivery:invalid) } throws: {
                ($0 as? Abort)?.status == .forbidden
            }
        }
        var elsewhere = DeviceCall(.poll, workspace:UUID())
        elsewhere.systemDelivery = delivery
        await #expect { try await f.service.deviceCall(elsewhere, device:f.peer.id) } throws: {
            ($0 as? Abort)?.status == .forbidden
        }
        #expect(try await f.poll(f.peer.id,delivery:delivery) == nil)
        let row = try #require(try await result.value["items"]?.list.first)
        #expect(row["device"] == .string("paired"))
        #expect(row["timestamp"] == .string(sample.timestamp.ISO8601Format()))
        await #expect { try await f.poll(f.peer.id,delivery:delivery) } throws: {
            ($0 as? Abort)?.status == .forbidden
        }
        #expect(try await f.poll(f.peer.id) == nil)
    }

    @Test func cancellingAndRevokingBeforeAndAfterDispatchStopsSampling() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await MonitorFixture(root,remote:true)
        let abandoned = Task { try await f.call() }
        try await Task.sleep(for:.milliseconds(100))
        abandoned.cancel()
        await #expect(throws:CancellationError.self) { try await abandoned.value }
        #expect(try await f.poll(f.peer.id) == nil)
        let active = Task { try await f.call() }
        defer { active.cancel() }
        let probe = try await f.claim()
        try await f.service.store.update { state in state.components.settings[f.connector.id] = nil }
        let sample = try MonitorFixture.sample()
        await #expect {
            try await f.poll(f.peer.id,delivery:SystemDelivery(probe:probe,sample:sample))
        } throws: { ($0 as? Abort)?.status == .forbidden }
        await #expect(throws:(any Error).self) { try await active.value }
        #expect(try await f.poll(f.peer.id) == nil)
    }

    @Test func noResponseNeverFallsBackToHost() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await MonitorFixture(root,remote:true)
        await #expect(throws:ComponentAdapterError.unavailable) { try await f.call(sender:f.owner.id) }
        #expect(try await f.poll(f.peer.id) == nil)
    }
}
#endif

#if DEBUG
extension SystemSamplingHostTests {
    @Test(arguments:["host","pairedCollecting","local","cloud","wrongTarget","missingConsent"])
    func chatGatewayRespectsUserSelectedDeviceAndCloudGrant(mode:String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let cloud = mode == "cloud" || mode == "missingConsent"
        let f = try await MonitorFixture(root, remote:mode != "host", cloud:mode == "cloud")
        let service = f.service
        let model: ModelProfile
        var consent: TurnSelection?
        if cloud {
            let saved = try await service.saveCloudKey(.init(apiKey:"fixture-key",replace:false),
                                                       method:.openAIKey,deviceID:f.owner.id)
            let id = try #require(saved.cloudConnections?.first?.id)
            let enabled = try await service.enableCloudConnection(id,deviceID:f.owner.id)
            model = try #require(enabled.chatModels.first)
            var selection = TurnSelection(revision:await service.store.snapshot().contextRevision ?? 0)
            selection.modelID = model.id
            selection.connectionID = id
            selection.credentialRevision = enabled.cloudConnection(for:model)?.credentialRevision
            selection.lookup = true
            if mode == "cloud" { selection.approved = [f.connector.id] }
            consent = selection
        } else {
            model = ModelProfile(name:"Local",kind:.mock,endpoint:"",model:"context-fixture")
        }
        let chat = Chat(title:"Status",role:.task,areaID:f.connector.area)
        try await service.store.update { state in
            if !cloud { state.app.models = [model] }
            state.app.chats = [chat]
            state.revise()
        }
        let input = NewMessage(text:"Check CPU and memory",modelID:model.id,approveCloud:cloud,
            cloudPreferenceRevision:nil,computerObservation:nil,attachments:nil,toolkitResourceID:nil,
            toolkitMailAccountID:nil,selection:consent,targetDevice:mode == "wrongTarget" ? f.owner.id : f.selector.device)
        _ = try await service.message(in:chat.id,input:input,deviceID:f.owner.id)
        let claim = try #require(try await service.store.claimQueuedReply())
        let pin = try #require(await service.store.snapshot().context.requests[claim.run.id])
        let gateway = OperationGateway(registry:ComponentRegistry(workspace:service.host.directory))
        let collecting = mode == "host" || mode == "pairedCollecting"
        let sample = try MonitorFixture.sample(collecting: collecting)
        let result = Task {
            try await SystemSamplingHost.$testSample.withValue(sample) {
                try await gateway.invokeAgent(store:service.store, request:pin, binding:f.connector,
                                              operation:"sample", input:.object([:]))
            }
        }
        defer { result.cancel() }
        if mode == "wrongTarget" || mode == "missingConsent" {
            await #expect(throws:(any Error).self) { try await result.value }
            #expect(try await f.poll(f.peer.id) == nil)
            return
        }
        var delivered: SystemDelivery?
        if mode != "host" {
            let probe = try await f.claim()
            #expect(probe.grant == f.grant && probe.tickets.count == 1)
            delivered = SystemDelivery(probe:probe,sample:sample)
            #expect(try await f.poll(f.peer.id,delivery:delivered) == nil)
        }
        // Exactly one delivery must finish the chat, even on a cold CPU sample.
        let data = try await result.value
        let row = try #require(data["items"]?.list.first)
        #expect(row["device"] == .string(mode == "host" ? "host" : "paired"))
        if collecting {
            #expect(row["cpuStatus"] == .string("collecting"))
            #expect(row["cpuPercent"] == nil && row["windowMs"] == nil)
        } else {
            #expect(row["cpuStatus"] == .string("ready") && row["cpuPercent"] == .int(25))
        }
        if let delivered {
            #expect(row["timestamp"] == .string(delivered.sample.timestamp.ISO8601Format()))
            await #expect { try await f.poll(f.peer.id,delivery:delivered) } throws: {
                ($0 as? Abort)?.status == .forbidden
            }
        }
        #expect(try await f.poll(f.peer.id) == nil)
        #expect(data["items"]?.list.count == 1)
        let encoded = String(decoding:try JSONEncoder().encode(data),as:UTF8.self)
        #expect(!encoded.contains("SECRET") && !encoded.contains(f.peer.id.uuidString) && !encoded.contains(f.owner.id.uuidString))
        #expect(!encoded.contains(f.grant.uuidString))
    }
}
#endif

#if DEBUG
extension SystemSamplingHostTests {
    @Test func unpairedTargetAndSameNameReplacementCannotUsePreviousTicketsOrBinding() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await MonitorFixture(root, remote: true)
        let workspace = try #require(await f.service.store.snapshot().workspaceID)
        var register = DeviceCall(.register, workspace: workspace)
        register.profile = .init(f.peer.id, alias: "Peer", samplingID: UUID())
        let initial = try await f.service.deviceCall(register, device: f.peer.id)
        #expect(initial.board.profiles.first(where: { $0.id == f.peer.id })?.samplingID == f.grant)
        #expect(initial.systemProbe == nil)
        #expect(try await f.poll(f.peer.id) == nil)
        let read = Task { try await f.call(sender: f.owner.id) }
        defer { read.cancel() }
        let probe = try await f.claim()
        _ = try await f.service.revoke(f.peer.id, deviceID: f.owner.id)
        let delivery = SystemDelivery(probe: probe, sample: try MonitorFixture.sample())
        await #expect {
            try await f.poll(f.peer.id, delivery: delivery)
        } throws: { ($0 as? Abort)?.status == .unauthorized }
        let invite = try await f.service.createInvite(deviceID: f.owner.id)
        let replacement = try await f.service.pair(code: invite.code, name: "Same name").deviceID
        register.profile = .init(replacement, alias: "Peer", samplingID: f.grant)
        let newBoard = try await f.service.deviceCall(register, device: replacement).board
        let profile = try #require(newBoard.profiles.first(where: { $0.id == replacement }))
        #expect(profile.online && profile.samplingID != f.grant)
        await #expect {
            try await f.poll(replacement, delivery: delivery)
        } throws: { ($0 as? Abort)?.status == .forbidden }
        let forged = SystemProbe(grant: profile.samplingID, tickets: probe.tickets)
        await #expect {
            try await f.poll(replacement, delivery: SystemDelivery(probe: forged, sample: delivery.sample))
        } throws: { ($0 as? Abort)?.status == .forbidden }
        #expect(try await f.poll(replacement) == nil)
        await #expect(throws: (any Error).self) { try await f.call(sender: f.owner.id) }
        read.cancel()
        await #expect(throws: (any Error).self) { try await read.value }
    }
}
#endif
