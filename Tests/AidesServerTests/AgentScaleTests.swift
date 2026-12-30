import AidesCore
@testable import AidesExecution
import Darwin
import Foundation
import Synchronization
import Testing
@testable import AidesServer

struct AgentScaleTests {
    private func package(_ n: Int, count: Int, guidance: String? = nil, supplement: String? = nil,
                         paged: Bool = false, get: Bool = false, offset: Bool = false, titled: Bool = false) -> LocalImport {
        let method = guidance == nil ? "" :
            #","skills":[{"id":"guide","name":"Reading guide","description":"How to read.","entry":"skills/guide/SKILL.md"}]"#
        let manifest = """
        {"id":"synthetic\(n)","name":"Catalog \(n)","schemaVersion":1,"minAidesVersion":"0.7.0","version":"1.0.0",
         "connectors":[{"id":"source","name":"Synthetic","entry":"connector/ops.json"}]\(method)}
        """
        let declarations = (0..<count).map { i in
            let id = String(format: "%04d", n * count + i)
            let input = get ? #"{"type":"object","properties":{"id":{"type":"string"}},"required":["id"]}"# :
                offset && paged ? #"{"type":"object","properties":{"limit":{"type":"integer"},"offset":{"type":"integer"},"ids":{"type":"array","items":{"type":"string"}}},"required":["limit"]}"# :
                offset ? #"{"type":"object","properties":{"limit":{"type":"integer"},"offset":{"type":"integer"}},"required":["limit"]}"# :
                paged ? #"{"type":"object","properties":{"limit":{"type":"integer"}},"required":["limit"]}"# : #"{"type":"object"}"#
            // Keep the timing fixture compatible with the preceding host.
            let search = count == 10
                ? #""description":"课表\#(id) keyboard keyword\#(id)","examples":["Find schedule \#(id)"]"#
                : #""aliases":["课表\#(id)"],"examples":["Find schedule \#(id)"],"keywords":["keyword\#(id)"]"#
            return """
            {"id":"read\(id)","name":"Item \(id)","input":\(input),"output":{"type":"object"},
             \(search),
             "availability":["agent"],"effects":["read"],"execution":{"adapter":"storage","collection":"rows","action":"\(get ? "get" : "list")"}}
            """
        }
        let columns = titled ? #","properties":{"title":{"type":"string"}}"# : ""
        let connector = """
        {"datasets":[{"id":"set","version":1,"collections":[{"id":"rows","schema":{"type":"object"\(columns)}}]}],
         "operations":[\(declarations.joined(separator:","))]}
        """
        var files = ["component.json":Data(manifest.utf8),"connector/ops.json":Data(connector.utf8)]
        if let guidance {
            let text = "---\nname: guide\ndescription: How to read.\n---\nRead details.md first.\n" + guidance
            files["skills/guide/SKILL.md"] = Data(text.utf8)
            files["skills/guide/references/details.md"] = Data(("Use the original catalog.\n" + (supplement ?? guidance)).utf8)
        }
        return LocalImport(source:"scale",files:files)
    }

    func install(_ count: Int, enabled: Int, perPackage: Int, on f: OperationFixture,
                 guidance: String? = nil, paged: Bool = false, get: Bool = false, offset: Bool = false,
                 supplement: String? = nil, firstIsGet: Bool = false, titled: Bool = false) async throws {
        let area = try #require(f.chat.areaID)
        try await install(count, enabled: enabled, perPackage: perPackage, service: f.service, area: area,
                          guidance: guidance, paged: paged, get: get, offset: offset, supplement: supplement,
                          firstIsGet: firstIsGet, titled: titled)
    }

    // A directory-only replay does not need a project, a workspace folder or a check command.
    func install(_ count: Int, enabled: Int, perPackage: Int, service: AidesService, area: UUID,
                 guidance: String? = nil, paged: Bool = false, get: Bool = false, offset: Bool = false,
                 supplement: String? = nil, firstIsGet: Bool = false, titled: Bool = false) async throws {
        let registry = ComponentRegistry(workspace:service.host.directory)
        try await service.store.update { state in
            state.contextRevision = 0
            for i in 0..<count {
                try registry.install(package(i,count:perPackage,guidance:i == 0 ? guidance : nil,
                                             supplement:supplement,paged:paged,get:get || (firstIsGet && i == 0),offset:offset,titled:titled),state:&state)
                guard i < enabled else { continue }
                let item = try #require(state.installed?.values.first { $0.manifest.id == "synthetic\(i)" })
                state.components.areaMembers?[area,default:[]].append(item.storageKey)
                let binding = ComponentBinding(area:area,component:item.storageKey,kind:.connector,entry:"source")
                let definition = try #require(item.definition(binding))
                var data = ComponentDataset(area:area,name:"Test",definition:try #require(definition["datasets"]?.list.first),manager:item.installation)
                if let guidance, i == 0 {
                    data.records["rows"] = [.object(["id":.string("sample"),"title":.string(guidance)])]
                    try state.bind(.init(area:area,component:item.storageKey,kind:.skill,entry:"guide"))
                }
                state.components.datasets[data.id] = data
                try state.bind(binding)
                state.components.settings[binding.id] = .object(["dataset":.id(data.id),
                    "operations":.array(definition["operations"]?.list.compactMap { $0["id"] } ?? [])])
            }
            state.revise()
        }
    }

    private func submit(_ text: String, to service: AidesService, in f: OperationFixture) async throws -> ClaimedReply {
        let input = NewMessage(text:text,modelID:f.model.id,approveCloud:false,cloudPreferenceRevision:nil,
            computerObservation:nil,attachments:nil,toolkitResourceID:nil,toolkitMailAccountID:nil,selection:nil)
        _ = try await service.message(in:f.chat.id,input:input,deviceID:f.owner)
        return try #require(try await service.store.claimQueuedReply())
    }

    func selected(_ f: OperationFixture, lookup: Bool = true, guide: Bool = false) async throws -> TurnSelection {
        let state = await f.service.store.snapshot()
        var selection = TurnSelection(revision:state.contextRevision ?? 0)
        selection.modelID = f.model.id
        selection.lookup = lookup
        selection.approved = (state.bindings ?? []).filter { $0.kind == .connector }.map(\.id)
        if guide { selection.skill = try #require(state.bindings?.first { $0.kind == .skill }?.id) }
        return selection
    }

    @Test func afterFirstPageAndLastOperation() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await install(10,enabled:10,perPackage:100,on:f)
        let registry = ComponentRegistry(workspace:f.service.host.directory)
        let store = f.service.store
        let claim = try await ContinuityConversation(fixture:f).submit("Check?",selection:selected(f))
        let state = await store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        let context = try ChatContextPreparation.prepare(work:claim.run,model:f.model,snapshot:state)
        let start = Date()
        var turn = try await TurnSession(pin,latest:latest,work:claim.run,model:f.model,
            registry:registry,base:context,componentStore:store,componentHost:f.service.host)
        let prompt = try turn.plan(.lookup,model:f.model).input.reviewableText()
        let ready = Date()
        #expect(turn.catalog.operations.count == 1000)
        #expect(!prompt.contains("Item 0008") && !prompt.contains("Item 0999"))
        let query = #"{"requests":[{"op":"search_operations","query":"*","offset":8},{"op":"search_operations","query":"课表0999"},{"op":"search_components","query":"keyword0999"}]}"#
        _ = try await turn.evaluate(query,latest:latest)
        let next = try turn.plan(.lookup,model:f.model).input.reviewableText()
        #expect(next.contains("Item 0008") && next.contains("Item 0999") && next.contains("Next offset 16"))
        let key = try #require(turn.offers.first { $0.name.contains("Catalog 9 · Item 0999") }?.handle)
        #expect(next.contains(#""handle":"\#(key)""#))
        let expand = #"{"requests":[{"op":"describe_operation","handle":"\#(key)"}]}"#
        _ = try await turn.evaluate(expand,latest:latest)
        let last = try turn.plan(.lookup,model:f.model).input.blocks.map(\.text).joined(separator:" ")
        #expect(last.contains(#"input {"type":"object"}"#))
        let call = #"{"requests":[{"op":"read_operation","handle":"\#(key)","input":{}}]}"#
        _ = try await turn.evaluate(call,latest:latest)
        #expect(try turn.plan(.reply,model:f.model).input.reviewableText().contains("total"))
        print("AGENT_SCALE catalog_ms=\(Int(ready.timeIntervalSince(start)*1000)) lookup_ms=\(Int(Date().timeIntervalSince(ready)*1000)) prompt_bytes=\(prompt.utf8.count) final_lookup_bytes=\(last.utf8.count)")
        try await store.update { current in current.bindings?.reverse() }
        let (_, catalog) = try OperationGateway(registry:registry).runCatalog(for:pin,in:await store.snapshot(),local:true,checking:nil)
        #expect(catalog.ranked("Find schedule 0999").first?.id == "read0999")
        #expect(catalog.ranked("*").map(\.title) == turn.catalog.ranked("*").map(\.title))
        var other = try await TurnSession(pin,latest:latest,work:claim.run,model:f.model,
            registry:registry,base:context,componentStore:store,componentHost:f.service.host)
        _ = try other.plan(.lookup,model:f.model)
        await #expect(throws: LookupFailure.self) { try await other.evaluate(call,latest:latest) }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_MEASURE_AGENT"] == "1"))
    func greetingCost() async throws {
        for (count,enabled,size) in [(0,0,10),(100,0,10),(100,3,10),(100,100,10)] {
            let f = try await OperationFixture()
            defer { f.cleanup() }
            try await install(count,enabled:enabled,perPackage:size,on:f)
            let host = f.service.host
            let start = Date()
            let server = try await AidesService(host:host)
            let cold = Date().timeIntervalSince(start)
            let packages = Mutex(0), network = Mutex(0)
            let registry = ComponentRegistry(workspace:host.directory,onPackageRead:{ _ in packages.withLock { $0 += 1 } })
            let client = ModelClient(exchange: { _ in network.withLock { $0 += 1 }; throw ModelExecutionError.unavailable })
            let gateway = ModelGateway(host:host,store:server.store,chatGPT:server.chatGPT,localModels:server.localModels,client:client)
            var samples = [Double](), bytes = [Int]()
            for text in ["Hi","你好","Hello","Thanks","谢谢"] {
                let before = Date()
                let claim = try await submit(text,to:server,in:f)
                let runtime = AgentRuntime(claim,gateway:gateway,notifications:ReplyNotifications(),registry:registry)
                // A v3 directory is an opportunity to plan, not a request to
                // read a row. Measure the same path for every message.
                #if DEBUG
                let observations = Mutex((catalog: 0, reads: 0))
                let status = await ListReadProbe.$observe.withValue({ task, event in
                    guard task == claim.run.id else { return }
                    observations.withLock { counts in
                        switch event {
                        case .menu(_, let operations, true): counts.catalog = operations.count
                        case .selector, .invoking, .returned: counts.reads += 1
                        default: break
                        }
                    }
                }) { await runtime.run() }
                #else
                let status = await runtime.run()
                #endif
                samples.append(Date().timeIntervalSince(before)*1000)
                try #require(status == .completed)
                let state = await server.store.snapshot()
                let pin = try #require(state.context.requests[claim.run.id])
                #expect((pin.basis?.operationGrants?.count ?? 0) == enabled)
                let expected: [ContextPurpose] = enabled == 0 ? [.reply] : [.lookup, .reply]
                let calls = state.context.calls.values.filter { $0.taskID == claim.run.id }
                    .sorted { $0.reservedAt < $1.reservedAt }
                #expect(calls.map(\.purpose) == expected)
                #expect(calls.allSatisfy {
                    $0.attemptID == claim.owner.attemptID && $0.modelID == f.model.id &&
                        $0.dispatchedAt != nil && $0.receivedAt != nil && $0.networkBytes == 0 && $0.subagent == nil
                })
                let trace = try #require(state.context.traces[claim.run.id])
                #expect(trace.calls == expected.count)
                #expect(!trace.sources.contains { $0.location.position.hasPrefix("operation/") })
                #expect(state.agentReceipts(claim.run.id).isEmpty)
                #if DEBUG
                let counts = observations.withLock { $0 }
                #expect(counts.catalog == enabled * size)
                #expect(counts.reads == 0)
                #endif
                bytes.append(trace.estimatedBytes)
            }
            #expect(packages.withLock { $0 } == 0 && network.withLock { $0 } == 0)
            var resources = rusage()
            _ = getrusage(RUSAGE_SELF,&resources)
            print("AGENT_GREETING installed=\(count) enabled=\(enabled) cold_ms=\(Int(cold*1000)) replies_ms=\(samples.map { Int($0) }) bytes=\(bytes) peak_MiB=\(resources.ru_maxrss/1048576)")
        }
    }
}

extension AgentScaleTests {
    @Test func descriptorBytesCanOutgrowAnInlineCatalogBefore24Packages() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await install(5, enabled: 1, perPackage: 100, on: f)
        let state = await f.service.store.snapshot()
        let full = try AppJSON.encoder().encode(state)
        let snapshot = try state.workspaceSnapshot()
        let rows = try state.workspaceRows()
        let key = try #require(rows.keys.first { $0.hasPrefix("catalog:") })
        let catalog = try #require(rows[key])
        #expect(catalog.count >= 64 * 1024)
        #expect(snapshot.count + 64 * 1024 < full.count)
        // An old inline snapshot needs a one-time split, a split snapshot does not.
        #expect(try AppJSON.decoder().decode(ServerState.self, from: full).needsRowMigration)
        #expect(try !AppJSON.decoder().decode(ServerState.self, from: snapshot).needsRowMigration)
        // Recreate the inline database layout in the disposable workspace.
        // No further calls are made through the original in-memory store.
        try await f.service.store.auxiliary { _, tx in
            try tx.write("DELETE FROM context_v1 WHERE key=?", [.text(key)])
            try tx.write("UPDATE state SET payload=? WHERE id=1", [.blob(full)])
        }
        let reopened = try await AidesService(host: f.service.host)
        let backup = try await reopened.store.inspect { _, tx in
            try tx.rows("SELECT payload FROM migration_backup WHERE id=1")
        }
        #expect(backup == [full])
        try await reopened.store.update { current in
            current.app.metrics.requests += 1
            current.revise()
        }
        let after = await reopened.store.snapshot()
        #expect(try after.workspaceRows()[key] == catalog)
        #expect(after.installed?.count == 5)
        var reduced = after
        for id in (after.installed ?? [:]).keys.dropFirst() { reduced.uninstallComponent(id) }
        #expect(try reduced.workspaceRows()[key] == nil)
        #expect(try AppJSON.decoder().decode(ServerState.self, from: reduced.workspaceSnapshot()).installed?.count == 1)
    }

    @Test func catalogRowsFailClosedAndDoNotChangeExports() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await install(24, enabled:2, perPackage:1, on:f)
        let old = await f.service.store.snapshot()
        let snapshot = try old.workspaceSnapshot()
        let export = try AppJSON.encoder().encode(old)
        let decoder = AppJSON.decoder()
        #expect(try decoder.decode(ServerState.self,from:export).installed?.count == 24)
        let archived = try decoder.decode(ServerState.self,from:snapshot)
        #expect(archived.installed == nil && archived.externalCatalog != nil)
        var rows = try old.workspaceRows()
        let key = try #require(rows.keys.first { $0.hasPrefix("catalog:") })
        var restored = archived
        try restored.restoreRows(rows)
        #expect(restored.installed?.count == 24)
        let first = try #require(restored.installed?.keys.first)
        restored.installed?[first]?.updatePolicy = "manual"
        #expect(try restored.workspaceRows()[key] != rows[key])
        var altered = archived
        rows[key] = Data("{}".utf8)
        #expect(throws:StorageError.self) { try altered.restoreRows(rows) }
        rows[key] = nil
        #expect(throws:StorageError.self) { try altered.restoreRows(rows) }
        restored.uninstallComponent(first)
        #expect(try restored.workspaceRows()[key] == nil)
        #expect(try decoder.decode(ServerState.self,from:restored.workspaceSnapshot()).installed?.count == 23)
    }
}

extension AgentScaleTests {
    @Test func emptyWorkspaceUsesConfirmedMemory() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        try await store.update { state in
            state.contextRevision = 0
            let area = try #require(f.chat.areaID)
            var note = ContextNote(scope:.area(area),type:.instruction,topic:"Units",value:"Prefer metric distances")
            note.status = .confirmed
            try state.editMemory(.init(0,.save(note)),device:f.owner)
        }
        let claim = try await submit("Hi",to:f.service,in:f)
        let state = await store.snapshot()
        #expect(state.installed?.isEmpty != false)
        let pin = try #require(state.context.requests[claim.run.id])
        let context = try ChatContextPreparation.prepare(work:claim.run,model:f.model,snapshot:state)
        var turn = try await TurnSession(pin,latest:{ await store.snapshot() },work:claim.run,model:f.model,
            registry:ComponentRegistry(workspace:f.service.host.directory),base:context,
            componentStore:store,componentHost:f.service.host)
        #expect(!turn.needsLookup && turn.catalog.operations.isEmpty)
        let reply = try turn.plan(.reply,model:f.model).input.reviewableText()
        #expect(reply.contains("Prefer metric distances"))
    }
}

extension AgentScaleTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_MEASURE_AGENT"] == "1"), arguments: [1,12,100])
    func boundedDirectoryScale(_ count: Int) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await install(count, enabled: count, perPackage: 1, on: f)
        let chat = ContinuityConversation(fixture: f)
        let code = String(format: "%04d", count - 1)
        var choice = try await selected(f)
        choice.approved = Array(choice.approved.suffix(1))
        let claim = try await chat.submit("Check schedule 课表\(code)?",selection:choice)
        let state = await f.service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        for reverse in [false,true] {
            var snapshot = state
            if reverse { snapshot.bindings?.reverse() }
            let start = ContinuousClock.now
            var turn = try await TurnSession(pin, latest: fixedState(snapshot), work: claim.run, model: f.model,
                registry: chat.registry, base: base, componentStore: f.service.store)
            let plan = try turn.plan(.lookup, model: f.model)
            let input = try plan.input.reviewableText()
            #expect(input.contains("Item " + code))
            #expect(input.components(separatedBy: " · Item ").count <= 9)
            try DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry).validate(snapshot)
            print("directory \(count) reverse=\(reverse) bytes=\(plan.trace.estimatedBytes) elapsed=\(start.duration(to: .now))")
        }
    }
}

extension AgentScaleTests {
    @Test func siblingReadCannotClearGap() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await install(1, enabled: 1, perPackage: 2, on: f, paged: true)
        let chat = ContinuityConversation(fixture: f)
        let store = f.service.store
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        try await store.update { state in
            let id = try #require(state.components.datasets.keys.first)
            state.components.datasets[id]?.records["rows"] = [.object(["id": .string("r1"),"title": .string("first")])]
            state.revise()
        }
        let claim = try await chat.submit("Check both Item 0000 and Item 0001 on Catalog 0.", peer: true, selection:selected(f))
        let state = await latest()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        var turn = try await TurnSession(pin, latest: latest, work: claim.run, model: f.model,
            registry: chat.registry, base: base, componentStore: store, componentHost: f.service.host)
        func proposal(_ handle: String, _ limit: Int) -> String {
            #"{"requests":[{"op":"read_operation","handle":"\#(handle)","input":{"limit":\#(limit)}}]}"#
        }
        _ = try turn.plan(.lookup, model: f.model)
        let handles = turn.offers.filter { $0.op == "read_operation" }.map(\.handle)
        try #require(handles.count == 2)
        await #expect(throws:LookupFailure.self) { try await turn.evaluate(proposal(handles[0],501),latest:latest) }
        #expect((await latest()).agentReceipts(claim.run.id).isEmpty)
        let result = try await turn.evaluate(proposal(handles[1],1),latest:latest)
        #expect(result.verified == 1 && !result.adjusted)
        #expect((await latest()).agentReceipts(claim.run.id).count == 1)
    }

    @Test func secondIdentifierCannotClearMissingRecord() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await install(1, enabled: 1, perPackage: 1, on: f, get: true)
        let chat = ContinuityConversation(fixture: f)
        let store = f.service.store
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        try await store.update { state in
            let id = try #require(state.components.datasets.keys.first)
            state.components.datasets[id]?.records["rows"] = [.object(["id": .string("other")])]
            state.revise()
        }
        let claim = try await chat.submit("Check Catalog 0 for both records.",selection:selected(f))
        let state = await latest()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        var turn = try await TurnSession(pin, latest: latest, work: claim.run, model: f.model,
            registry: chat.registry, base: base, componentStore: store, componentHost: f.service.host)
        var loop = AgentLoop()
        for id in ["absent", "other"] {
            _ = try turn.plan(.lookup, model: f.model)
            let handle = try #require(turn.offers.first { $0.op == "read_operation" }?.handle)
            let input = #"{"requests":[{"op":"read_operation","handle":"\#(handle)","input":{"id":"\#(id)"}}]}"#
            let result = try await turn.evaluate(input, latest: latest)
            _ = loop.observe(result)
            #expect(result.missing == 1 && !result.adjusted)
        }
        #expect(turn.verifiedCount == 1 && !loop.finished)
        #expect(try turn.plan(.lookup, model: f.model).input.reviewableText().contains("Missing evidence"))
        let data = try turn.evidence()
        var restored = try await TurnSession(pin, latest: latest, work: claim.run, model: f.model,
            registry: chat.registry, base: base, recovering: true, componentStore: store, componentHost: f.service.host)
        try await restored.restore(data, latest: latest)
        #expect(restored.verifiedCount == 1 && restored.missingCount == 1)
    }
}
