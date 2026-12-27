#if DEBUG
import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

private enum SyncFixtureAdapter: ServiceAdapter {
    static let routes = [
        ServiceRoute(profile:"demo", operation:"refresh", action:"refresh", origin:"https://example.org",
                     endpoint:.official("https://example.org"), methods:["token"], scopes:["list"],
                     callers:["automation"], inputs:[], requiresResource:false),
        ServiceRoute(profile:"demo", operation:"list", action:"read", origin:"https://example.org",
                     endpoint:.official("https://example.org"), methods:["token"], scopes:["list"],
                     callers:["view"], inputs:[], requiresResource:false)
    ]
    typealias Fetch = @Sendable (ServiceSession, ServiceSyncCursor) async throws -> ServiceSyncPage
    @TaskLocal static var fetch: Fetch?
    @TaskLocal static var afterRead: (@Sendable () async throws -> Void)?
    @TaskLocal static var version = "v1"
    static func execute(_ session: ServiceSession) async throws -> CJ {
        if session.route.action == "read" {
            let cache = try await session.cachedSync(operation:"refresh", input:.object([:]), queryVersion:version)
            if cache != nil { try await afterRead?() }
            return .object(["ok": .bool(cache != nil)])
        }
        guard let fetch else { throw ComponentAdapterError.invalid }
        return try await session.sync(queryVersion:version, mode:.delta) { cursor in
            try await fetch(session, cursor)
        } project: { rows in
            .object(["count": .int(rows.count)])
        }
    }

    static let delivery = ComponentDelivery(testHostHandler: {
        if $0.capability == "sync" { return try await SyncHost.execute($0, adapters:[Self.self]) }
        return try await ServiceHost.execute($0, adapters:[Self.self])
    })
}

private extension AccountFixture {
    func installRule(_ binding: ComponentBinding, network: Bool = true, budget: Int = 10) async throws -> UUID {
        let previous = Set(await service.store.snapshot().components.rules.keys)
        _ = try await manage("automate", ["binding":.id(binding.id), "name":.string("Sync"),
            "operation":.string("refresh"), "network":.bool(network), "budget":.int(budget),
            "trigger":.string("schedule"), "schedule":.string("14:00"),
            "input":.object([:]), "timeZone":.string("UTC")], as:remote.id)
        let state = await service.store.snapshot()
        return try #require(state.components.rules.keys.first { !previous.contains($0) })
    }

    func queue(_ id: UUID, on current: AidesService? = nil) async throws {
        _ = try await (current ?? service).triggerAutomation(.object(["action":.string("runRule"),
            "requestID":.id(UUID()), "rule":.id(id)]), device:remote.id)
    }

    func run(_ current: AidesService? = nil, now: Date = .now, version: String = "v1",
             _ fetch: @escaping SyncFixtureAdapter.Fetch) async throws {
        let server = current ?? service
        let gateway = ModelGateway(host:server.host, store:server.store, chatGPT:server.chatGPT,
                                   localModels:server.localModels, client:ModelClient())
        try await SyncFixtureAdapter.$version.withValue(version) {
            try await SyncFixtureAdapter.$fetch.withValue(fetch) {
                try await server.automationTick(gateway:gateway, now:now, delivery:SyncFixtureAdapter.delivery)
            }
        }
    }

    func rule(_ id: UUID, on current: AidesService? = nil) async throws -> AutomationRule {
        let state = await (current ?? service).store.snapshot()
        return try state.automation(#require(state.components.rules[id]))
    }
}

struct SyncHostTests {
    @Test(arguments: ["key", "value", "id", "tombstone", "next", "baseline", "first", "revoke"])
    func countOnlySyncRejectsReflectionsBeforePersistence(_ field: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await AccountFixture(root)
        let account = try await f.connect()
        let (source, _) = try await f.bind(account, in: f.area)
        let id = try await f.installRule(source)
        if field != "first" {
            try await f.queue(id)
            try await f.run { _, _ in .page([.upsert("safe", .string("old"))], next: nil, baseline: "v1") }
        }
        let previous = await f.service.store.snapshot().components.sync?[id]
        let original = try await f.rule(id)
        if field != "first" { try #require(previous != nil && original.status == .completed) }
        try await f.queue(id)
        try await f.run { session, cursor in
            // Simulate an escaped wire value after the provider has decoded it.
            session.protectCredential("synthetic-access", authorization: nil)
            let reflected = try JSONDecoder().decode(String.self, from: Data(#""prefix-synthetic-\u0061ccess-suffix""#.utf8))
            if field == "first" {
                return .page([.upsert("id", .string(reflected))], next: nil, baseline: "v1")
            }
            if cursor.next == nil {
                return .page([.upsert("safe", .string("changed"))], next: "page2", baseline: nil)
            }
            guard cursor.next == "page2" else {
                Issue.record("Rejected cursor reached a subsequent fetch")
                throw ComponentAdapterError.failed
            }
            let change: SyncChange
            switch field {
            case "key": change = .upsert("a", .array([.object([reflected: .bool(true)])]))
            case "value": change = .upsert("a", .object(["nested": .array([.string(reflected)])]))
            case "id": change = .upsert(reflected, .string("safe"))
            case "tombstone": change = .versioned(reflected, nil, revision: 2)
            case "next": return .page([], next: reflected, baseline: nil)
            case "baseline": return .page([], next: nil, baseline: reflected)
            case "revoke":
                _ = try await f.manage("disconnect", ["connection": .id(account.id)])
                return .page([], next: nil, baseline: reflected)
            default: throw ComponentAdapterError.failed
            }
            return .page([change], next: nil, baseline: "v2")
        }
        let restarted = try await AidesService(host: f.service.host)
        let state = await restarted.store.snapshot()
        if field == "revoke" {
            #expect(state.components.sync?[id] == nil)
            #expect(state.components.rules[id]?["result"] == nil)
            return
        }
        let rejected = try await f.rule(id, on: restarted)
        #expect(rejected.status == .failed && rejected.syncIssue == .invalid && rejected.enabled)
        #expect(rejected.lastRefresh == original.lastRefresh && rejected.result == original.result)
        #expect(state.components.sync?[id] == previous)
        #expect(try state.components.checkpoint(id)?.draft == nil)
    }

    @Test func pairedManagerCanResumeAndRunWithoutBecomingTheExecutorOrSubscriber() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AccountFixture(root)
        let manager = PairedDevice(name:"Administrator")
        try await f.service.store.update { $0.app.devices.append(manager) }
        let account = try await f.connect()
        let (source,_) = try await f.bind(account,in:f.area)
        let id = try await f.installRule(source)
        for enabled in [false,true] {
            _ = try await f.manage("pauseRule",["rule":.id(id),"enabled":.bool(enabled)],as:manager.id)
        }
        _ = try await f.manage("runRule",["rule":.id(id),"requestID":.id(UUID())],as:manager.id)
        try await f.run { session,_ in
            #expect(session.request.device == f.owner.id && session.request.target == f.owner.id)
            let principal = try session.principal()
            #expect(principal == account)
            return .page([.upsert("one",.string("data"))],next:nil,baseline:"ok")
        }
        let rule = try await f.rule(id)
        #expect(rule.status == .completed && rule.device == f.remote.id && rule.approvedBy == manager.id)
        let state = await f.service.store.snapshot()
        let raw = try #require(state.components.rules[id])
        #expect(state.automationProjection(raw,device:manager.id)?["result"] == nil)
        #expect(state.automationProjection(raw,device:f.remote.id)?["result"]?["count"] == .int(1))
    }

    @Test func roundTripStaleCacheRetryAndIndependentGrants() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AccountFixture(root)
        let first = try await f.connect()
        let second = try await f.connect(["subject":.string("tenant-two")])
        let (a,page) = try await f.bind(first,in:f.area)
        let (b,otherArea) = try await f.bind(first,in:f.second)
        let (c,otherAccount) = try await f.bind(second,in:f.area)
        await #expect(throws:(any Error).self) { try await f.installRule(a,network:false) }
        let id = try await f.installRule(a)
        try await f.queue(id)
        try await f.run { session,cursor in
            let actual = try session.principal()
            #expect(actual == first)
            #expect(cursor == ServiceSyncCursor(baseline:nil,next:nil))
            return .page([.upsert("id",.string("initial"))],next:nil,baseline:"t1")
        }
        let original = try await f.rule(id)
        #expect(original.status == .completed)
        #expect(original.result?["count"] == .int(1))
        let delivery = SyncFixtureAdapter.delivery
        #expect(try await f.call(page,"list",using:delivery)["data"]?["ok"] == .bool(true))
        for other in [otherArea,otherAccount] {
            #expect(try await f.call(other,"list",using:delivery)["data"]?["ok"] == .bool(false))
        }
        let staleVersion = try await SyncFixtureAdapter.$version.withValue("v2") {
            try await f.call(page,"list",using:delivery)
        }
        #expect(staleVersion["data"]?["ok"] == .bool(false))
        try await f.queue(id)
        let now = Date.now
        try await f.run(now:now) { _,cursor in
            #expect(cursor.baseline == "t1")
            if cursor.next != nil { throw ServiceTransportError.connection }
            return .page([.upsert("extra",.int(1))],next:"p2",baseline:nil)
        }
        let failed = try await f.rule(id)
        #expect(failed.status == .failed && failed.syncStale)
        #expect(failed.result == original.result && failed.lastRefresh == original.lastRefresh)
        let state = await f.service.store.snapshot()
        let raw = try #require(state.components.rules[id])
        let projection = try #require(state.automationProjection(raw))
        #expect(projection["pages"] == .int(1) && projection["stale"] == .bool(true))
        #expect(state.automationProjection(raw,device:f.owner.id)?["result"] == nil)
        #expect(state.automationProjection(raw,device:f.remote.id)?["result"] == original.result)
        #expect(projection["issue"] == .string("unavailable"))
        #expect(projection["cursor"] == nil && projection["lock"] == nil)
        #expect(try state.components.checkpoint(id)?.committed?.token == "t1")
        let restarted = try await AidesService(host:f.service.host)
        try await f.run(restarted, now:now.addingTimeInterval(61)) { _,cursor in
            #expect(cursor == ServiceSyncCursor(baseline:"t1",next:"p2"))
            return .page([.upsert("extra",.int(1)),.upsert("id",.string("renamed"))],next:nil,baseline:"t2")
        }
        let resumed = try await f.rule(id,on:restarted)
        #expect(resumed.status == .completed && resumed.result?["count"] == .int(2))
        try await f.queue(id,on:restarted)
        try await f.run(restarted,version:"v2") { _,cursor in
            #expect(cursor.baseline == nil && cursor.next == nil)
            return .page([],next:nil,baseline:"fresh")
        }
        #expect(try await f.rule(id,on:restarted).result?["count"] == .int(0))
        #expect(a.id != b.id && a.id != c.id)
    }

    @Test func concurrentReadersCoalesceAndOtherBindingsWaitForTheSameConnection() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AccountFixture(root)
        let account = try await f.connect()
        let (one,_) = try await f.bind(account,in:f.area)
        let (two,_) = try await f.bind(account,in:f.second)
        let first = try await f.installRule(one)
        let second = try await f.installRule(two)
        let before = await f.service.store.snapshot().contextRevision ?? 0
        @Sendable func refresh(_ device: UUID) async throws -> String? {
            try await f.service.triggerAutomation(.object(["action":.string("runRule"),
                "requestID":.id(UUID()), "rule":.id(first)]),device:device)["status"]?.stringValue
        }
        async let left = refresh(f.owner.id)
        async let right = refresh(f.remote.id)
        let responses = try await [left,right]
        #expect(responses.compactMap { $0 }.sorted() == ["duplicate","queued"])
        try await f.run { session, _ in
            #expect(session.request.binding.id == one.id)
            try await f.queue(second)
            // A second tick racing the fetch must leave the sibling pending.
            let competing = try await f.service.store.update { state in
                try state.claimAutomation(second, now:.now)
            }
            #expect(competing == nil)
            return .page([.versioned("item",.string("a"),revision:1)],next:nil,baseline:"1")
        }
        let completed = try await f.rule(first)
        #expect(completed.spent == 1 && completed.events.count == 1 && completed.status == .completed)
        let waiting = try await f.rule(second)
        #expect(waiting.spent == 0 && waiting.pending.count == 1)
        try await f.run { session, cursor in
            #expect(session.request.binding.id == two.id)
            #expect(cursor.baseline == nil)
            return .page([],next:nil,baseline:"other")
        }
        #expect(try await f.rule(second).status == .completed)
        let after = await f.service.store.snapshot()
        #expect((after.contextRevision ?? 0) >= before + 2)
        #expect(try after.components.checkpoint(first)?.committed?.token == "1")
        #expect(try after.components.checkpoint(second)?.committed?.token == "other")
    }

    @Test func sameSecondAndCountStillFenceReplacedRowsInFlight() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AccountFixture(root)
        let (source,page) = try await f.bind(f.connect(),in:f.area)
        let id = try await f.installRule(source)
        try await f.queue(id)
        try await f.run { _,_ in .page([.upsert("id",.string("old"))],next:nil,baseline:"1") }
        let replace: @Sendable () async throws -> Void = {
            try await f.service.store.update { state in
                var checkpoint = try #require(try state.components.checkpoint(id))
                try checkpoint.accept(.page([.upsert("id",.string("new"))],next:nil,baseline:"2"))
                try checkpoint.publish()
                try state.components.saveCheckpoint(checkpoint,for:id)
            }
        }
        await #expect(throws:ComponentAdapterError.denied) {
            try await SyncFixtureAdapter.$afterRead.withValue(replace) {
                try await f.call(page,"list",using:SyncFixtureAdapter.delivery)
            }
        }
    }

    @Test func restartDuringClaimReclaimsOnlyItsReadSlot() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AccountFixture(root)
        let account = try await f.connect()
        let (source,_) = try await f.bind(account,in:f.area)
        let id = try await f.installRule(source,budget:1)
        try await f.queue(id)
        try await f.service.store.update { state in
            let rule = try #require(try state.claimAutomation(id,now:.now))
            var checkpoint = SyncCheckpoint(lock:rule.lock,queryVersion:"v1",mode:.delta,selector:nil)
            try checkpoint.accept(.page([.upsert("first",.int(1))],next:"resume",baseline:nil))
            try state.components.saveCheckpoint(checkpoint,for:id)
        }
        let restarted = try await AidesService(host:f.service.host)
        try await f.run(restarted) { _,cursor in
            #expect(cursor.next == "resume")
            return .page([.upsert("second",.int(2))],next:nil,baseline:"t1")
        }
        let result = try await f.rule(id,on:restarted)
        #expect(result.spent == 1 && result.events.count == 1 && result.result?["count"] == .int(2))
        #expect(result.status == .completed)
    }

    @Test(arguments:["pause","leave","disconnect","remove","device"])
    func latePageCannotOutliveGrant(_ event: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AccountFixture(root)
        let account = try await f.connect()
        let (source,_) = try await f.bind(account,in:f.area)
        let id = try await f.installRule(source)
        try await f.queue(id)
        try await f.run { _,cursor in
            if cursor.next == nil { return .page([.upsert("a",.int(1))],next:"p2",baseline:nil) }
            let state = await f.service.store.snapshot()
            #expect(try state.components.checkpoint(id)?.draft?.next == "p2")
            switch event {
            case "pause": _ = try await f.manage("pauseRule",["rule":.id(id),"enabled":.bool(false)],as:f.remote.id)
            case "leave":
                let gateway = OperationGateway(registry:ComponentRegistry(workspace:f.service.host.directory))
                let generation = try #require(state.installed?[source.component]?.generation)
                _ = try await gateway.manage(.object(["action":.string("leave"), "area":.id(f.area.id),
                    "installation":.string(source.component), "generation":.id(generation),
                    "revision":.int(state.contextRevision ?? 0),
                    "workspaceID":.id(try #require(state.workspaceID))]), device:f.remote.id, service:f.service)
                let left = await f.service.store.snapshot()
                #expect(left.componentMembership[f.area.id]?.contains(source.component) != true)
                #expect(left.componentMembership[f.second.id]?.contains(source.component) == true)
            case "disconnect": _ = try await f.manage("disconnect",["connection":.id(account.id)])
            case "remove": _ = try await f.manage("remove",["binding":.id(source.id)])
            case "device": _ = try await f.service.revoke(f.remote.id)
            default: Issue.record("Bad fixture")
            }
            return .page([.upsert("late",.int(2))],next:nil,baseline:"never")
        }
        let state = await f.service.store.snapshot()
        #expect(state.components.sync?[id] == nil)
        #expect(state.components.rules[id]?["result"] == nil)
        #expect(state.components.rules[id]?["lastRefresh"] == nil)
        #expect(state.components.rules[id]?["status"] != .string("failed"))
        #expect(state.components.rules[id]?["status"] != .string("running"))
    }

    @Test func lateCachedResultRevokedAndOtherAreaRespectsAccountBackoff() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AccountFixture(root)
        let account = try await f.connect()
        let (source,page) = try await f.bind(account,in:f.area)
        let (other,_) = try await f.bind(account,in:f.second)
        let (independent,_) = try await f.bind(f.connect(["subject":.string("tenant-two")]),in:f.second)
        let id = try await f.installRule(source)
        let also = try await f.installRule(other)
        let separate = try await f.installRule(independent)
        try await f.queue(id)
        try await f.run { _,_ in .page([],next:nil,baseline:"ok") }
        try await f.queue(id)
        try await f.run { _,_ in throw SyncFailure.rateLimited(seconds:300) }
        let pause: @Sendable () async throws -> Void = {
            _ = try await f.manage("pauseRule",["rule":.id(id),"enabled":.bool(false)],as:f.remote.id)
        }
        await #expect(throws:ComponentAdapterError.denied) {
            try await SyncFixtureAdapter.$afterRead.withValue(pause) {
                try await f.call(page,"list",using:SyncFixtureAdapter.delivery)
            }
        }
        #expect(try await f.rule(id).status == .paused)
        try await f.queue(also)
        try await f.queue(separate)
        try await f.run { session,_ in
            #expect(session.request.binding.id == independent.id)
            return .page([],next:nil,baseline:"unrelated")
        }
        #expect(try await f.rule(also).spent == 0)
        #expect(try await f.rule(separate).status == .completed)
        _ = try await f.manage("disconnect",["connection":.id(account.id)])
        let state = await f.service.store.snapshot()
        #expect(state.components.syncThrottle?[account.id] == nil)
        #expect(state.components.sync?[separate] != nil)
    }

    @Test func restartAfterThrottledPageKeepsBudgetSnapshotAndAccountDeadline() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await AccountFixture(root)
        let account = try await f.connect()
        let (source, _) = try await f.bind(account, in: f.area)
        let id = try await f.installRule(source)
        try await f.queue(id)
        try await f.run { _, _ in .page([.upsert("one", .bool(true))], next: nil, baseline: "first") }
        let previous = try await f.rule(id)
        try await f.queue(id)
        let until = Int(Date.now.timeIntervalSince1970) + 600
        // Simulate exit between SyncHost persisting a 429 and event settlement.
        try await f.service.store.update { state in
            var rule = try #require(try state.claimAutomation(id, now: .now))
            var saved = try #require(try state.components.checkpoint(id))
            try saved.accept(.page([.upsert("two", .bool(true))], next: "p2", baseline: nil))
            try state.components.saveCheckpoint(saved, for: id)
            rule.syncIssue = .throttled(1200)
            state.components.syncThrottle = [account.id: until]
            state.components.rules[id] = try .encoding(rule)
        }
        let restarted = try await AidesService(host: f.service.host)
        let failed = try await f.rule(id, on: restarted)
        #expect(failed.enabled && failed.status == .failed && failed.syncStale)
        #expect(failed.lastRefresh == previous.lastRefresh && failed.result == previous.result)
        #expect(failed.spent == 2 && failed.events.count == 2 && failed.pending.isEmpty)
        #expect(failed.retryAfter == until && failed.current == nil)
        let state = await restarted.store.snapshot()
        #expect(state.components.syncThrottle?[account.id] == until)
        #expect(try state.components.checkpoint(id)?.committed?.token == "first")
        try await f.run(restarted, now: Date(timeIntervalSince1970: Double(until - 1))) { _, _ in
            Issue.record("Restart bypassed the account throttle")
            throw ComponentAdapterError.failed
        }
        try await f.run(restarted, now: Date(timeIntervalSince1970: Double(until + 1))) { _, cursor in
            #expect(cursor == ServiceSyncCursor(baseline: "first", next: "p2"))
            return .page([], next: nil, baseline: "second")
        }
        let resumed = try await f.rule(id, on: restarted)
        #expect(resumed.status == .completed && resumed.spent == 3 && resumed.result?["count"] == .int(2))
    }

    @Test func cancellationAtRateLimitCannotEraseThrottle() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await AccountFixture(root)
        let account = try await f.connect()
        let (source, _) = try await f.bind(account, in: f.area)
        let id = try await f.installRule(source)
        try await f.queue(id)
        try await f.run { _, _ in
            let budget = try #require(SyncBudget.current)
            _ = try await budget.reserve(sending: 0, timeout: 30)
            let cancelled = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                try await budget.release(ServiceResponse(status: 503, headers: ["retry-after": "600"], body: Data()))
            }
            await #expect(throws: SyncFailure.rateLimited(seconds: 600)) { try await cancelled.value }
            return .page([], next: nil, baseline: "unreachable")
        }
        let rule = try await f.rule(id)
        #expect(rule.syncIssue == .throttled(600) && rule.status == .failed)
        #expect(rule.spent == 1 && rule.lastRefresh == nil && rule.result == nil)
        let state = await f.service.store.snapshot()
        #expect(state.components.syncThrottle?[account.id] == rule.retryAfter)
        #expect(state.components.sync?[id] == nil)
    }

    @Test func liveTLSRateLimitLateRetryAndUnknown() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AccountFixture(root)
        let server = Process(), pipe = Pipe()
        let script = URL(filePath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path:"Fixtures/Transport/loopback.py")
        server.executableURL = URL(filePath:"/usr/bin/python3")
        server.arguments = ["-I", script.path, "http"]
        server.currentDirectoryURL = root
        server.standardOutput = pipe
        server.standardError = FileHandle.nullDevice
        try server.run()
        defer { stopLoopbackServer(server) }
        let line = String(decoding:pipe.fileHandleForReading.availableData,as:UTF8.self)
        let port = try #require(Int(line.trimmingCharacters(in:.whitespacesAndNewlines)))
        let anchor = try Data(contentsOf:root.appending(path:"ca.der"))
        let transport = ServiceTransport(loopbackTestAnchor:anchor,port:port)
        let endpoint = try ServiceEndpoint(official:"https://origin.test")
        let account = try await f.connect()
        let (source,_) = try await f.bind(account,in:f.area)
        let id = try await f.installRule(source)
        try await f.queue(id)
        try await f.queue(id)
        let now = Date.now
        try await f.run(now:now) { _,_ in
            _ = try await transport.send(endpoint,url:endpoint.url(segments:["limit"]),method:"GET")
            Issue.record("An adapter could ignore 429 and publish a projection")
            return .page([],next:nil,baseline:"bad")
        }
        let rule = try await f.rule(id)
        let after = try #require(rule.retryAfter)
        #expect(rule.status == .failed && rule.syncIssue == .throttled(100))
        #expect(rule.pending.isEmpty && rule.spent == 1 && after >= Int(now.timeIntervalSince1970)+100)
        try await f.queue(id)
        try await f.run(now:now.addingTimeInterval(95)) { _,_ in
            Issue.record("Retry-After was bypassed by manual refresh")
            throw ComponentAdapterError.failed
        }
        let retry = Date(timeIntervalSince1970:Double(after+1))
        try await f.run(now:retry) { session,_ in
            await #expect(throws:ComponentAdapterError.denied) {
                try await session.send(.delete,path:["unapproved"])
            }
            let response = try await transport.send(endpoint,url:endpoint.url(segments:["read"]),method:"GET")
            #expect(response.status == 200)
            return .page([],next:nil,baseline:"ok")
        }
        let success = try await f.rule(id)
        #expect(success.status == .completed && success.spent == 2 && success.retryAfter == nil)
        try await f.run(now:retry.addingTimeInterval(1)) { _,_ in
            Issue.record("Duplicate scheduled retry")
            throw ComponentAdapterError.failed
        }
        try await f.queue(id)
        try await f.run(now:retry.addingTimeInterval(2)) { _,_ in throw ComponentAdapterError.unknown }
        let interrupted = try await f.rule(id)
        #expect(interrupted.status == .interrupted && !interrupted.enabled)
        try await f.run(now:retry.addingTimeInterval(200_000)) { _,_ in
            Issue.record("Uncertain result was replayed")
            throw ComponentAdapterError.failed
        }
    }

    @Test func requestAndStorageBudgetCannotPublishAnIncompleteRound() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AccountFixture(root)
        let (source,_) = try await f.bind(f.connect(),in:f.area)
        let id = try await f.installRule(source)
        try await f.queue(id)
        let now = Date.now
        try await f.run(now:now) { _,_ in
            let budget = try #require(SyncBudget.current)
            for _ in 0..<49 {
                _ = try await budget.reserve(sending:0,timeout:30)
                try await budget.release()
            }
            Issue.record("Exceeded network request limit")
            return .page([],next:nil,baseline:"bad")
        }
        let failed = try await f.rule(id)
        #expect(failed.status == .failed && failed.syncIssue == .limit && failed.lastRefresh == nil)
        try await f.run(now:now.addingTimeInterval(61)) { _,_ in
            return .page([.upsert("huge",.string(String(repeating:"A",count:600_000)))],next:nil,baseline:"bad")
        }
        let oversized = try await f.rule(id)
        #expect(oversized.status == .failed && oversized.syncIssue == .limit && oversized.lastRefresh == nil)
        #expect(await f.service.store.snapshot().components.sync?[id] == nil)
    }
}
#endif
