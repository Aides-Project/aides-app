import Foundation
import Testing
import AidesCore
@testable import AidesServer

struct ResourcePlatformTests {
    func json(_ s:String) throws -> CJ { try JSONDecoder().decode(CJ.self,from:Data(s.utf8)) }
    func fixture(_ count:Int) throws -> ComponentDataset {
        let definition = try json(#"{"id":"ledger","version":1,"collections":[{"id":"entries","unique":["id"],"schema":{"type":"object","properties":{"id":{"type":"string"},"date":{"type":"string","format":"date"},"amount":{"type":"string","format":"decimal","scale":2},"group":{"type":"string"}},"required":["id","group","date"]}}]}"#)
        var set = ComponentDataset(area:UUID(),name:"Test",definition:definition,manager:UUID())
        var rows = [CJ]()
        for i in 1...count {
            rows.append(.object(["id":.string(String(i)), "version":.int(1),"date":.string("2026-12-25"),
                "group":.string(String(i % 5)),"amount":.string(i % 2 == 0 ? "0.20" : "0.10")]))
        }
        set.records["entries"] = rows
        return set
    }

    @Test func measuredTraffic() async throws {
        for count in [5000,20000] {
            let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
            defer { try? FileManager.default.removeItem(at:root) }
            let store = try StateStore(directory:root,defaultState:ServerState())
            var set = try fixture(count)
            let owner = try #require(set.manager)
            let seed = set
            let written = try await ContinuousClock().measure { try await store.update { $0.components.datasets[seed.id] = seed } }
            let snapshot = await store.snapshot()
            let bytes = try AppJSON.encoder().encode(snapshot.components).count
            let encoded = try ContinuousClock().measure { _ = try AppJSON.encoder().encode(snapshot.components) }
            let reused = try await ContinuousClock().measure {
                for _ in 0..<5 { try await store.update { $0.revise() } }
            }
            let queried = try ContinuousClock().measure {
                for _ in 0..<5 {
                    let result = try set.perform(json(#"{"collection":"entries","action":"summary","field":"amount"}"#),
                        input:json(#"{"filter":{"group":"0"}}"#),effects:["read"],installation:owner)
                    #expect(result["total"]?.intValue == count / 5)
                }
            }
            let changed = try await ContinuousClock().measure {
                try await store.update { state in
                    let execution = try json(#"{"collection":"entries","action":"commit"}"#)
                    let input = try json(#"{"revision":0,"records":[{"id":"1","version":1,"date":"2026-12-25","amount":"1.00","group":"1"}]}"#)
                    _ = try state.components.datasets[seed.id]?.perform(execution,input:input,effects:["update"],installation:owner)
                }
            }
            let read = try StateStore<ServerState>.readExisting(directory:root)
            #expect(read?.components.datasets[seed.id]?.records["entries"]?.first?["amount"]?.text == "1.00")
            var usage = rusage()
            _ = getrusage(RUSAGE_SELF, &usage)
            print("RESOURCE n=\(count) bytes=\(bytes) encode=\(encoded) seed=\(written) unrelated5=\(reused) summary5=\(queried) edit=\(changed) rss=\(usage.ru_maxrss)")
        }
    }
}

extension ResourcePlatformTests {
    @Test func calendarMidnightDSTAndValidation() throws {
        func clock(_ now:String, _ zone:String = "Australia/Melbourne") throws -> CJ {
            try ComponentClock.context(at:Date(now,strategy:.iso8601),zone:zone,locale:"en-AU")
        }
        #expect(try clock("2026-01-31T13:00:00Z")["today"] == .string("2026-02-01"))
        #expect(try clock("2026-01-31T13:00:00Z","America/New_York")["today"] == .string("2026-01-31"))
        #expect(try clock("2026-10-03T15:59:59Z")["offsetMinutes"] == .int(600))
        #expect(try clock("2026-10-03T16:00:00Z")["offsetMinutes"] == .int(660))
        #expect(throws:ComponentAdapterError.self) { try clock("2026-01-31T13:00:00Z","Invalid/Zone") }
        let schema = try json(#"{"collections":[{"id":"events","schema":{"properties":{"date":{"type":"string","format":"date"},"clock":{"type":"string"},"region":{"type":"string"}}}}]}"#)
        let rule = try CivilTimeFields(json(#"{"collection":"events","date":"date","time":"clock","timeZone":"region"}"#),dataset:schema)
        func check(_ day:String,_ time:String,_ zone:String = "Australia/Melbourne") throws {
            try rule.validate(.object(["date":.string(day),"clock":.string(time),"region":.string(zone)]))
        }
        try check("2026-10-04","03:00")
        try check("2026-10-04","","")
        #expect(throws:(any Error).self) { try check("2026-10-04","02:30") }
        #expect(throws:(any Error).self) { try check("2026-04-05","02:30") }
        #expect(throws:(any Error).self) { try check("2026-04-05","15:77") }
    }

    @Test func projectedQueryAndConflict() throws {
        var set = try fixture(8)
        let owner = try #require(set.manager)
        set.records["entries"]?.append(try json(#"{"id":"extra","date":"2026-12-25","group":"1","version":3}"#))
        set.records["entries"]?.append(try json(#"{"id":"large","date":"2026-12-26","group":"1","amount":"9007199254740993.21","version":3}"#))
        try set.validate()
        let list = try json(#"{"action":"list","collection":"entries"}"#)
        let summary = try json(#"{"action":"summary","collection":"entries","field":"amount"}"#)
        let q = try json(#"{"ids":["2","1","large","extra","4"],"sort":"amount","descending":true,"fields":["id"]}"#)
        let sorted = try set.query(list,input:q)
        #expect(sorted["items"]?.list.map { $0["id"]?.text } == ["large","2","4","1","extra"])
        #expect(sorted["items"]?.list.first?["amount"] == nil)
        let spec = try json(#"{"where":[{"field":"amount","op":"gte","value":"0.20"},{"field":"date","op":"lte","value":"2026-12-25"},{"field":"group","op":"contains","value":"2"}],"limit":1}"#)
        #expect(try set.query(list,input:spec)["total"] == .int(1))
        let stats = try set.query(summary,input:json(#"{"groupBy":"group"}"#))
        #expect(stats["groups"]?.list.count == 5)
        #expect(stats["sum"] == .string("9007199254740994.41"))
        #expect(stats["count"] == .int(9))
        #expect(stats["total"] == .int(10))
        let small = try set.query(summary,input:json(#"{"ids":["1","2"]}"#))
        #expect(small["average"] == .string("0.15"))
        #expect(small["min"] == .string("0.10") && small["max"] == .string("0.20"))
        let projection:Set<String> = ["id","version","group"]
        for condition in [#"{"filter":{"amount":"0.10"}}"#,#"{"fields":["amount"]}"#,#"{"sort":"amount"}"#,#"{"where":[{"field":"group","op":"SQL","value":"1"}]}"#,#"{"limit":501}"#] {
            #expect(throws:ComponentAdapterError.self) { try set.query(list,input:json(condition),projection:projection) }
        }
        #expect(throws:ComponentAdapterError.self) { try set.query(summary,input:.object([:]),projection:projection) }
        let commit = try json(#"{"action":"commit","collection":"entries"}"#)
        let mutation = try json(#"{"records":[{"id":"1","group":"x","version":1,"date":"2026-12-22"}],"revision":0}"#)
        _ = try set.perform(commit,input:mutation,effects:["update"],installation:owner)
        #expect(throws:ComponentAdapterError.self) { try set.perform(commit,input:mutation,effects:["update"],installation:owner) }
        #expect(throws:ComponentAdapterError.self) { try set.query(list,input:json(#"{"offset":1,"revision":0}"#)) }
        #expect(throws:ComponentAdapterError.self) { try set.perform(commit,input:json(#"{"records":[{"id":"1","group":"x","version":1,"date":"2026-12-22"}],"revision":1}"#),effects:["update"],installation:owner) }
    }

    @Test func independentSlotsAndReaders() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:directory) }
        let registry = ComponentRegistry(workspace:directory)
        var state = ServerState()
        let area = Area(name:"Data",icon:.book,sortOrder:0)
        state.app.areas.append(area)
        let schema = #"{"id":"left","version":1,"collections":[{"id":"items","schema":{"type":"object","properties":{"id":{"type":"string"},"title":{"type":"string"},"secret":{"type":"string"}},"required":["id","title"]}}]}"#
        let second = schema.replacingOccurrences(of:"left",with:"right")
        let manifest = #"{"schemaVersion":1,"minAidesVersion":"0.8.0","name":"Samples","version":"1.0.0","id":"samples","connectors":[{"id":"samples","name":"Samples","entry":"connector/sets.json"}]}"#
        let raw = LocalImport(source:"fixture",files:["component.json":Data(manifest.utf8),"connector/sets.json":Data("{\"datasets\":[\(schema),\(second)]}".utf8)])
        try registry.install(raw,state:&state)
        let writer = try #require(state.installed?.keys.first)
        try registry.install(raw,state:&state)
        let reader = try #require(state.installed?.keys.first { $0 != writer })
        func create(_ slot:String?) throws -> UUID {
            var payload:[String:CJ] = ["action":.string("createDataset"),"entry":.string("samples"),"installation":.string(writer),"name":.string("Data"),"area":.id(area.id)]
            payload["schema"] = slot.map(CJ.string)
            let data = try state.editDataset(.object(payload),in:registry)
            return try data.identifier("dataset")
        }
        #expect(throws:(any Error).self) { try create(nil) }
        let left = try create("left"), right = try create("right")
        #expect(state.components.datasets[right]?.definition["id"]?.text == "right")
        for id in [left,right] {
            state.components.datasets[id]?.records["items"] = [.object(["id":.string("A"),"version":.int(1),"title":.string(id.uuidString),"secret":.string("hidden")])]
        }
        func bind(_ owner:String,write:Bool) throws -> ComponentBinding {
            func grant(_ id:UUID) -> CJ {
                if write { return .object(["dataset":.id(id),"permissions":.array([.string("manage"),.string("read")])]) }
                return .object(["dataset":.id(id),"permissions":.array([.string("read")]),
                                "fields":.object(["items":.array([.string("id"),.string("title")])])])
            }
            let request = CJ.object(["kind":.string("connector"),"entry":.string("samples"),"installation":.string(owner),
                                     "area":.id(area.id),"slots":.object(["left":grant(left),"right":grant(right)])])
            try state.saveBinding(request,registry:registry)
            return try #require(state.bindings?.last)
        }
        let manager = try bind(writer,write:true)
        #expect(throws:ComponentAdapterError.self) { try bind(reader,write:true) }
        let observer = try bind(reader,write:false)
        let read = try json(#"{"action":"list","collection":"items","slot":"right"}"#)
        let write = try json(#"{"action":"commit","collection":"items","slot":"right"}"#)
        #expect(try state.grantedDataset(manager,execution:write).id == right)
        #expect(throws:ComponentAdapterError.self) { try state.grantedDataset(observer,execution:write) }
        #expect(throws:ComponentAdapterError.self) { try state.grantedRecord(observer,slot:nil,collection:"items",id:"A",version:1) }
        #expect(throws:ComponentAdapterError.self) { try state.grantedRecord(observer,slot:"left",collection:"items",id:"A",version:2) }
        let row = try state.grantedRecord(observer,slot:"left",collection:"items",id:"A",version:1)
        #expect(row["secret"] == nil && row["title"] == .id(left))
        var changed = try CJ.encoding(observer).objectValue ?? [:]
        changed["area"] = .id(UUID())
        let foreign = try JSONDecoder().decode(ComponentBinding.self,from:JSONEncoder().encode(CJ.object(changed)))
        #expect(throws:(any Error).self) { try state.grantedDataset(foreign,execution:read) }
        state.components.pausedAreas = [area.id]
        #expect(throws:(any Error).self) { try state.grantedDataset(observer,execution:read) }
        state.components.pausedAreas = nil
        var disabled = state
        let i = try #require(disabled.bindings?.firstIndex { $0.id == observer.id })
        disabled.bindings?[i].enabled = false
        #expect(throws:(any Error).self) { try disabled.grantedDataset(observer,execution:read) }
        #expect(try disabled.grantedDataset(manager,execution:write).id == right)
        state.uninstallComponent(writer)
        #expect(try state.grantedDataset(observer,execution:read).id == right)
        state.detach([observer.id])
        #expect(throws:(any Error).self) { try state.grantedDataset(observer,execution:read) }
    }
}

extension ResourcePlatformTests {
    @Test func inlineDatabaseUpgradeAndRollback() async throws {
        struct Inline: Codable,Sendable {
            var state: ServerState
            init(_ state:ServerState) { self.state = state }
            init(from decoder:Decoder) throws { state = try ServerState(from:decoder) }
            func encode(to encoder:Encoder) throws { try state.encode(to:encoder) }
        }
        enum Interrupted: Error { case cancelled }
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let set = try fixture(4001)
        var before = ServerState()
        before.components.datasets[set.id] = set
        _ = try StateStore(directory:root,defaultState:Inline(before))
        let store = try StateStore(directory:root,defaultState:ServerState())
        let payload = try #require(try StateStore<Inline>.readExisting(directory:root)?.state.components.datasets[set.id])
        #expect(payload.externalRecords == 0 && payload.records.isEmpty)
        let migrated = try #require(try StateStore<ServerState>.readExisting(directory:root))
        #expect(migrated.components.datasets[set.id]?.records == set.records)
        var restored = try AppJSON.decoder().decode(ServerState.self,from:migrated.workspaceSnapshot())
        #expect(throws:(any Error).self) { try restored.restoreRows([:]) }
        await #expect(throws:Interrupted.self) {
            try await store.checkedUpdate(check:{ _,_ in throw Interrupted.cancelled }) { state in
                state.components.datasets.removeAll()
            }
        }
        let retry = try StateStore(directory:root,defaultState:ServerState())
        #expect(await retry.snapshot().components.datasets[set.id]?.records == set.records)
        try await retry.update { state in
            state.components.datasets[set.id]?.records["entries"]?.removeLast()
            state.components.datasets[set.id]?.revision = 1
        }
        let reduced = try #require(try StateStore<ServerState>.readExisting(directory:root))
        #expect(reduced.components.datasets[set.id]?.records["entries"]?.count == 4000)
        #expect(try reduced.workspaceRows()["dataset:" + set.id.uuidString] == nil)
    }

    @Test func revokeOriginalWithoutDeleting() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let folder = root.appending(path:"Course")
        try LocalImport.makeDirectory(folder)
        let file = folder.appending(path:"optics.md")
        let bytes = Data("Synthetic chapter".utf8)
        try bytes.write(to:file)
        let registry = ComponentRegistry(workspace:root.appending(path:"workspace"))
        let area = Area(name:"Study",icon:.book,sortOrder:0)
        var state = ServerState()
        state.app.areas = [area]
        let manifest = #"{"id":"sample","name":"Sample","schemaVersion":1,"minAidesVersion":"0.5.0","version":"1.0.0","connectors":[{"id":"local","name":"Local","entry":"connector/local.json"}]}"#
        let body = #"{"operations":[{"id":"inspect","name":"Inspect","effects":["read"],"availability":["view"],"input":{"type":"object"},"output":{"type":"object"},"execution":{"adapter":"files","action":"read","name":"optics.md"}}]}"#
        try registry.install(LocalImport(source:"test",files:["component.json":Data(manifest.utf8),"connector/local.json":Data(body.utf8)]),state:&state)
        let id = try #require(state.installed?.keys.first)
        let token = UUID()
        try JSONEncoder().encode(["path":folder.path]).write(to:registry.data.appending(path:token.uuidString+".directory"))
        var request:[String:CJ] = ["installation":.string(id),"area":.id(area.id),"kind":.string("connector"),
            "entry":.string("local"),"operations":.array([.string("inspect")]),"directoryToken":.id(token)]
        try state.saveBinding(.object(request),registry:registry)
        let binding = try #require(state.bindings?.first)
        let operation = try #require(json(body)["operations"]?.list.first)
        func read(_ snapshot:ServerState) async throws -> CJ {
            var client = ComponentAdapterHost()
            client.directory = snapshot.components.directories[binding.id].map { URL(fileURLWithPath:$0) }
            client.resource = snapshot.components.settings[binding.id] ?? .object([:])
            client.check = { _ in }
            return try await client.execute(operation:operation,input:.object([:]))
        }
        #expect(try await read(state)["text"] == .string("Synthetic chapter"))
        request["id"] = .id(binding.id)
        request["version"] = .int(binding.version)
        request["directoryToken"] = nil
        request["revokeDirectory"] = .bool(true)
        try state.saveBinding(.object(request),registry:registry)
        #expect(state.components.directories[binding.id] == nil)
        #expect(state.components.settings[binding.id]?["directoryID"] == nil)
        #expect(state.components.settings[binding.id]?["operations"]?.list.isEmpty == true)
        await #expect(throws:(any Error).self) { try await read(state) }
        #expect(try Data(contentsOf:file) == bytes)
    }
}

extension ResourcePlatformTests {
    @Test func detachedCopiesAreVerifiedBeforeRebinding() throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let registry = ComponentRegistry(workspace:root)
        let area = Area(name:"Study",icon:.book,sortOrder:0)
        var state = ServerState()
        state.app.areas = [area]
        var set = ComponentDataset(area:area.id,name:"Course",definition:ComponentDataset.documents)
        let bytes = Data("Optics".utf8)
        let doc = LibraryDocument(binding:set.id,name:"topic.md",digest:LocalImport.digest(bytes),version:1)
        set.documentIDs = [doc.id]
        state.documents = [doc]
        state.components.datasets[set.id] = set
        let copy = registry.file(doc.id)
        try LocalImport.makeDirectory(copy.deletingLastPathComponent())
        try Data("Wrong".utf8).write(to:copy)
        try state.migrateDocumentCollections(registry:registry)
        #expect(state.components.datasets[set.id]?.copiesVerified == false)
        let request = CJ.object(["action":.string("deleteDataset"),"dataset":.id(set.id)])
        #expect(throws:(any Error).self) { try state.editDataset(request,in:registry) }
        try bytes.write(to:copy)
        try state.migrateDocumentCollections(registry:registry)
        #expect(state.components.datasets[set.id]?.copiesVerified == true)
        #expect(state.components.settings.isEmpty)
        state.documents?.append(doc)
        try state.migrateDocumentCollections(registry:registry)
        #expect(state.components.datasets[set.id]?.copiesVerified == false)
        #expect(try Data(contentsOf:copy) == bytes)
    }
}
