#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct AccountPauseRuntimeTests {
    @Test func pauseInterruptsOnlyTheMatchingLiveRead() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await AccountFixture(root)
        let grant = try await f.connect(), peer = try await f.connect()
        let (_, page) = try await f.bind(grant, in:f.area)
        let (_, peerPage) = try await f.bind(peer, in:f.area)
        let id = try #require(await f.service.store.snapshot().accounts.links[grant.id]?.account)
        let (events, signal) = AsyncStream<UUID>.makeStream()
        let (resume, release) = AsyncStream<Void>.makeStream()
        defer { signal.finish(); release.finish() }
        let transport = ComponentDelivery(testHostHandler: { request in
            let current = try await request.account()
            signal.yield(current.id)
            if current.id == peer.id {
                for await _ in resume { break }
                try Task.checkCancellation()
            } else {
                try await Task.sleep(for:.seconds(6))
                Issue.record("The paused request was never cancelled")
            }
            return .object(["ok":.bool(true)])
        })
        let inFlight = Task { try await f.call(page, "list", using:transport) }
        let unaffected = Task { try await f.call(peerPage, "list", using:transport) }
        let timeout = Task { try await Task.sleep(for:.seconds(8)); signal.finish() }
        defer { timeout.cancel(); inFlight.cancel(); unaffected.cancel() }
        var started = Set<UUID>()
        for await value in events {
            started.insert(value)
            if started.count == 2 { break }
        }
        try #require(started == [grant.id,peer.id])
        _ = try await f.manage("pauseAccount",["account":.id(id),"workspaceID":.id(grant.workspace),"paused":.bool(true)])
        release.finish()
        await #expect(throws: (any Error).self) { try await inFlight.value }
        #expect(try await unaffected.value["status"] == .string("ok"))
    }

    @Test func legacyPickerFloorOnlyFencesThePausedConnection() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await AccountFixture(root)
        let primary = try await f.connect(), other = try await f.connect()
        let (a, _) = try await f.bind(primary, in:f.area)
        let (b, _) = try await f.bind(other, in:f.area)
        let registry = ComponentRegistry(workspace: f.service.host.directory)
        try LocalImport.makeDirectory(registry.data)
        let key = UUID()
        try Data("synthetic".utf8).write(to:registry.data.appending(path:key.uuidString + ".directory"))
        func validate(_ state:ServerState, _ binding:ComponentBinding) throws {
            var snapshot = state
            let raw = try #require(snapshot.components.settings[binding.id])
            _ = try snapshot.consumeResource(key,role:"directory",device:f.owner.id,binding:binding,raw:raw,registry:registry)
        }
        let before = await f.service.store.snapshot()
        try validate(before,a)
        let owner = try #require(before.accounts.links[primary.id]?.account)
        for paused in [true,false] {
            _ = try await f.manage("pauseAccount",["account":.id(owner),"connection":.id(primary.id),
                                                   "workspaceID":.id(primary.workspace),"paused":.bool(paused)])
            let latest = await f.service.store.snapshot()
            #expect(throws: (any Error).self) { try validate(latest,a) }
            try validate(latest,b)
        }
    }

    @Test func pauseDuringAnAuthorizedReadDropsLateResponsesEvenAfterImmediateResume() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await AccountFixture(root)
        let grant = try await f.connect()
        let (_, page) = try await f.bind(grant, in: f.area)
        let initial = await f.service.store.snapshot()
        let account = try #require(initial.accounts.links[grant.id]?.account)
        let delivery = ComponentDelivery(testHostHandler: { request in
            let principal = try await request.account()
            _ = try await request.accountSecret(principal, requiring: ["list"])
            let original = try #require(request.accountLease)
            for paused in [true, false] {
                // Management is an independent device request, not a child
                // operation of the in-flight read being cancelled.
                _ = try await Task {
                    try await f.manage("pauseAccount", ["account":.id(account), "workspaceID":.id(grant.workspace),
                        "paused":.bool(paused), "connection":.id(grant.id)], as: f.remote.id)
                }.value
                let current = await request.store.snapshot()
                #expect(current.accounts.links[grant.id]?.generation != original)
                #expect(throws: ComponentAdapterError.denied) { try request.checkConnectionLease(in: current) }
                await #expect(throws: (any Error).self) { try await request.check() }
            }
            return .object(["ok":.bool(true)])
        })
        await #expect(throws: (any Error).self) { try await f.call(page, "list", using: delivery) }
        let latest = await f.service.store.snapshot()
        #expect(try latest.connectionLease(grant.id) != initial.connectionLease(grant.id))
        #expect(try await f.call(latest.activeBinding(page.id))["status"] == .string("ok"))
    }

    @Test func suspendStopsPendingInFlightAndCacheWithoutReplayingAfterRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await AccountFixture(root)
        let account = try await f.connect()
        let (grant, page) = try await f.bind(account, in: f.area)
        let unaffected = try await f.connect()
        let (peer, _) = try await f.bind(unaffected, in: f.area)
        let owner = try #require(await f.service.store.snapshot().accounts.links[account.id]?.account)
        let approval = UUID(), dispatch = UUID(), unrelated = UUID()
        _ = try await f.manage("automate", ["binding":.id(grant.id),"name":.string("Test"),"operation":.string("refresh"),
            "budget":.int(8),"network":.bool(true),"trigger":.string("schedule"),"schedule":.string("14:45"),
            "input":.object([:]),"timeZone":.string("UTC")], as: f.remote.id)
        let oldEvent = UUID()
        let (id, inFlight) = try await f.service.store.update { state in
            let key = try #require(state.components.rules.keys.first)
            var rule = try state.automation(#require(state.components.rules[key]))
            rule.result = .object(["cache":.string("private")])
            rule.lastRefresh = 123
            rule.next = 0
            try rule.enqueue(key:"manual-" + oldEvent.uuidString, now:0)
            try rule.enqueue(key:"pending", now:1)
            let claimed = try rule.claim(in: state, at: .now)
            let event = try #require(claimed)
            rule.next = 0
            state.components.rules[key] = try .encoding(rule)
            var checkpoint = SyncCheckpoint(lock: rule.lock, queryVersion:"1", mode:.snapshot, selector:nil)
            try checkpoint.accept(.page([.upsert("row",.string("committed"))], next:nil, baseline:"prior"))
            try checkpoint.publish()
            try checkpoint.accept(.page([.upsert("partial",.string("not published"))],next:"next",baseline:nil))
            try state.components.saveCheckpoint(checkpoint, for:key)
            state.components.receipts[approval] = .object(["binding":.id(grant.id),"page":.id(page.id),"status":.string("waiting"),
                                                           "payload":.object([:]), "approved":.bool(true), "summary":.string("private")])
            state.components.receipts[dispatch] = .object(["binding":.id(grant.id), "status":.string("dispatching"),
                "digest":.string("commitment"), "evidence":.string("private")])
            state.context.pageResults[dispatch] = .init(data:.string("private"), device:f.remote.id, expires:.distantFuture)
            state.components.receipts[unrelated] = .object(["binding":.id(peer.id),"status":.string("waiting")])
            return (key,event)
        }
        let command: [String:CJ] = ["workspaceID":.id(account.workspace),"account":.id(owner),"paused":.bool(true)]
        _ = try await f.manage("pauseAccount", command, as: f.remote.id)
        let suspended = await f.service.store.snapshot()
        #expect(suspended.components.receipts[approval]?["status"] == .string("denied"))
        #expect(suspended.components.receipts[approval]?["payload"] == nil && suspended.components.receipts[approval]?["approved"] == nil)
        #expect(suspended.components.receipts[dispatch]?["status"] == .string("unknown"))
        #expect(suspended.components.receipts[dispatch]?["digest"] == .string("commitment"))
        #expect(suspended.components.receipts[dispatch]?["evidence"] == nil && suspended.context.pageResults[dispatch] == nil)
        #expect(suspended.components.receipts[unrelated]?["status"] == .string("waiting"))
        let raw = try #require(suspended.components.rules[id])
        let rule = try suspended.automation(raw)
        #expect(rule.enabled && rule.current == nil && rule.pending.isEmpty && rule.events.count == 2)
        #expect(rule.spent == 1 && !rule.due(in:suspended,now:Int.max))
        #expect(try suspended.components.checkpoint(id)?.draft == nil)
        #expect(try suspended.components.checkpoint(id)?.committed?.rows["row"] == .string("committed"))
        #expect(suspended.automationProjection(raw,device:f.remote.id)?["status"] == .string("paused"))
        #expect(suspended.automationProjection(raw,device:f.remote.id)?["result"] == nil)
        #expect(suspended.networkCache(for:grant,operation:"refresh",input:.object([:]),device:f.remote.id) == nil)
        let queued = CJ.object(["action":.string("runRule"),"rule":.id(id),"requestID":.id(oldEvent)])
        await #expect(throws: (any Error).self) { try await f.service.triggerAutomation(queued,device:f.remote.id) }
        _ = try await f.manage("pauseAccount", command.merging(["paused":.bool(false)]) { _,new in new })
        let reopened = try await AidesService(host:f.service.host)
        let active = await reopened.store.snapshot()
        let resumed = try active.automation(#require(active.components.rules[id]))
        try resumed.validate(active)
        #expect(resumed.pending.isEmpty && resumed.current == nil && resumed.spent == 1)
        #expect((resumed.next ?? 0) > Int(Date.now.timeIntervalSince1970))
        #expect(try await reopened.triggerAutomation(queued,device:f.remote.id)["status"] == .string("duplicate"))
        try await reopened.store.update { state in
            try state.finishAutomation(id, event:inFlight, result:.object(["cache":.string("late")]))
            let next = try state.claimAutomation(id, now:.now)
            #expect(next == nil)
        }
        let latest = await reopened.store.snapshot()
        #expect(latest.components.rules[id]?["result"]?["cache"] == .string("private"))
        #expect(latest.components.receipts[dispatch]?["status"] == .string("unknown"))
        #expect(latest.components.receipts[approval]?["status"] == .string("denied"))
    }

    @Test func oldAPIKeyCannotBeUsedOrRotatedDuringPause() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await AccountFixture(root)
        let component = try await HTTPAccountTests().install(f)
        let id = UUID()
        let row = CJ.object(["installation":.id(component),"entry":.string("web"),"id":.id(id),
                             "origin":.string("https://example.org"),"name":.string("Legacy")])
        try f.service.host.saveAPIKey("original", for:id)
        try await f.service.store.update { state in
            state.components.connections[id] = row
            state.components.areaMembers?[f.area.id,default:[]].append(component.uuidString)
        }
        let payload = CJ.object(["installation":.id(component), "entry":.string("web"), "kind":.string("connector"),
            "connection":.id(id), "area":.id(f.area.id), "operations":.array([.string("list")])])
        _ = try await f.manage("bind",["binding":payload],as:f.remote.id)
        let connector = try #require(await f.service.store.snapshot().bindings?.last)
        _ = try await f.manage("bind",["binding":.object(["installation":.id(component),"kind":.string("view"),
            "area":.id(f.area.id),"entry":.string("results"),"connector":.id(connector.id)])],as:f.remote.id)
        let initial = await f.service.store.snapshot()
        let page = try #require(initial.bindings?.last)
        let owner = try #require(initial.accounts.links[id]?.account)
        let workspace = try #require(initial.workspaceID)
        let query: [String:CJ] = ["account":.id(owner),"workspaceID":.id(workspace),"paused":.bool(true)]
        let delivered = ComponentDelivery(transport: { request in
            #expect(request.value(forHTTPHeaderField:"Authorization") == "Bearer original")
            let url = try #require(request.url)
            let reply = try #require(HTTPURLResponse(url:url,statusCode:200,httpVersion:nil,
                                                    headerFields:["Content-Type":"application/json"]))
            return (Data("{}".utf8),reply)
        })
        #expect(try await f.call(page, "list", using:delivered)["status"] == .string("ok"))
        _ = try await f.manage("pauseAccount",query)
        let paused = await f.service.store.snapshot()
        #expect(throws: ComponentAdapterError.denied) { try f.vault.httpKey(for:id,in:paused) }
        let gateway = OperationGateway(registry: ComponentRegistry(workspace:f.service.host.directory))
        let legacy = CJ.object(["action":.string("rotateAccount"),"connection":.id(id),"secret":.string("replacement"),
                                "revision":.int(paused.contextRevision ?? 0)])
        await #expect(throws: (any Error).self) { try await gateway.manage(legacy,device:f.remote.id,service:f.service) }
        var stale = page
        stale.version += 1
        await #expect(throws: (any Error).self) {
            try await f.call(stale,"list",using:ComponentDelivery(transport: { _ in
                Issue.record("Suspended HTTP connector reached the transport")
                throw ComponentAdapterError.denied
            }))
        }
        _ = try await f.manage("pauseAccount",query.merging(["paused":.bool(false)]) { _,new in new })
        let fresh = try await f.service.store.snapshot().activeBinding(page.id)
        #expect(try await f.call(fresh, "list", using:delivered)["status"] == .string("ok"))
    }
}
#endif
