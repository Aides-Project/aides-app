import Foundation
import Testing
import AidesCore
@testable import AidesExecution
@testable import AidesServer

#if DEBUG
private final class ResourceRunner: NSObject {}

/// Opt in with a directory containing isolated comp-*/dist checkouts.
/// Uses the debug archive transport and paired test devices. No live provider.
private struct PilotWorkspace {
    let f: OperationFixture
    let area: UUID
    let source: URL
    let registry: ComponentRegistry
    let delivery: ComponentDelivery
    var store: StateStore<ServerState> { f.service.store }
    var gateway: OperationGateway { OperationGateway(registry:registry) }

    init(sourceVariable:String = "AIDES_PILOT_PACKS") async throws {
        source = URL(fileURLWithPath:try #require(ProcessInfo.processInfo.environment[sourceVariable]))
        f = try await OperationFixture()
        area = try #require(f.chat.areaID)
        registry = ComponentRegistry(workspace:f.service.host.directory,testImports:true)
        delivery = ComponentDelivery(testRunnerURL:Bundle(for:ResourceRunner.self).bundleURL.deletingLastPathComponent().appendingPathComponent("AidesComponentRunner"))
        try await f.service.store.update { $0.contextRevision = 0 }
    }

    @discardableResult
    func call(_ action:String,_ fields:[String:CJ],device:UUID? = nil) async throws -> CJ {
        var body = fields
        body["action"] = .string(action)
        body["revision"] = .int(await store.snapshot().contextRevision ?? 0)
        return try await gateway.manage(.object(body),device:device ?? f.owner,service:f.service)
    }

    func install(_ name:String,version:String = "1.3.0",replacing:UUID? = nil) async throws -> UUID {
        let file = source.appending(path:"comp-"+name+"/dist/"+name+"-"+version+".zip")
        let data = try Data(contentsOf:file)
        let sum = try String(contentsOf:file.appendingPathExtension("sha256"),encoding:.utf8)
        #expect(sum.contains(LocalImport.digest(data)))
        var payload = ["zip":CJ.string(data.base64EncodedString())]
        payload["installation"] = replacing.map(CJ.id)
        let result = try await call("install",payload)
        let id = try result.identifier("installation")
        let package = try #require(await store.snapshot().installed?[id.uuidString])
        try registry.verifyContents(package)
        if replacing == nil {
            try await store.update { state in
                var members = state.components.areaMembers ?? [:]
                members[area,default:[]].append(id.uuidString)
                state.components.areaMembers = members
            }
        }
        return id
    }

    func bind(_ installation:UUID,entry:String,kind:String = "connector",slots:[String:CJ]? = nil,connector:ComponentBinding? = nil) async throws -> ComponentBinding {
        try await store.update { state in
            let package = try #require(state.installed?[installation.uuidString])
            let operations = package.manifest.connectors?.first.flatMap { package.definitions?[$0.entry]?["operations"]?.list.compactMap { $0["id"] } } ?? []
            var fields:[String:CJ] = ["entry":.string(entry),"area":.id(area),"kind":.string(kind),"installation":.id(installation),
                                      "operations":.array(operations),"timeZone":.string("Australia/Melbourne")]
            fields["slots"] = slots.map(CJ.object)
            fields["connector"] = connector.map { .id($0.id) }
            try state.saveBinding(.object(fields),registry:registry)
            return try #require(state.bindings?.last)
        }
    }

    func invoke(_ page:ComponentBinding,_ op:String,input:CJ = .object([:]),auto:Bool = true,cap:Int = 4,device:UUID? = nil) async throws -> CJ {
        try await f.service.invokePage(.object(["action":.string("invoke"),"area":.id(area),"binding":.id(page.id),
            "source":.string(op == "list" ? "rows":op),"version":.int(page.version),"requestID":.id(UUID()),
            "operation":.string(op),"presentationVersion":.int(cap),"readOnly":.bool(auto),"input":input]),device:device ?? f.owner,delivery:delivery)
    }

    func agent(_ binding:ComponentBinding, text:String, title:String, args:String, record:UUID? = nil) async throws {
        var choice = TurnSelection(revision:await store.snapshot().contextRevision ?? 0)
        choice.lookup = true
        choice.modelID = f.model.id
        choice.approved = [binding.id]
        choice.record = record
        let chat = Chat(title:"Review",role:.task,areaID:area)
        try await store.update { $0.app.chats.append(chat) }
        let input = NewMessage(text:text,modelID:f.model.id,approveCloud:false,cloudPreferenceRevision:nil,
            computerObservation:nil,attachments:nil,toolkitResourceID:nil,toolkitMailAccountID:nil,selection:choice)
        _ = try await f.service.message(in:chat.id,input:input,deviceID:f.owner)
        let claim = try #require(try await store.claimQueuedReply())
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        func session(_ recovering:Bool) async throws -> TurnSession {
            let snapshot = await latest()
            let work = try #require(snapshot.runs.first(where:{ $0.id == claim.run.id }))
            let request = try #require(snapshot.context.requests[work.id])
            let context = try ChatContextPreparation.prepare(work:work,model:f.model,snapshot:snapshot)
            return try await TurnSession(request,latest:latest,work:work,model:f.model,registry:registry,base:context,
                recovering:recovering,componentStore:store,componentHost:f.service.host,delivery:delivery)
        }
        var turn = try await session(false)
        let prompt = try turn.plan(.lookup,model:f.model).input.reviewableText()
        if record != nil {
            let snapshot = await store.snapshot()
            let request = try #require(snapshot.context.requests[claim.run.id])
            let row = try #require(try RecordEvidence.shared.read(request,state:snapshot,local:true))
            #expect(row.rowID == "item-5000")
            #expect(throws:StorageError.self) { try RecordEvidence.shared.read(request,state:snapshot,local:false) }
        }
        let line = try #require(prompt.components(separatedBy:"\n").first(where:{ $0.contains(title) }))
        let range = try #require(line.range(of:"o[0-9]+-[0-9A-Fa-f]{8}",options:.regularExpression))
        let command = #"{"requests":[{"op":"invoke_operation","handle":"\#(line[range])","input":\#(args)}]}"#
        await #expect(throws:ApprovalWait.self) { try await turn.evaluate(command,latest:latest) }
        let detail = try await f.service.operationDetails(claim.run.id,device:f.owner)
        let row = try #require(detail.componentReview)
        #expect(row["review"]?["operation"] == .string("commit"))
        let decision = OperationDecision(id:try row.identifier("operationID"),fingerprint:try row.field("digest"),sequence:try #require(detail.sequence),approve:true)
        try await decideFromPeer(f.service,task:claim.run.id,proposal:detail,decision:decision,origin:f.owner,peer:f.peer)
        _ = try #require(try await store.claimQueuedReply())
        var resumed = try await session(true)
        try await resumed.continueActions(latest:latest)
        #expect(try resumed.plan(.reply,model:f.model).input.reviewableText().contains("changed"))
        if let record {
            let after = await store.snapshot()
            let request = try #require(after.context.requests[claim.run.id])
            #expect(!resumed.items.contains { $0.source.id == record })
            #expect(try RecordEvidence.shared.read(request,state:after,local:true) == nil)
            let proof = try #require(after.agentReceipts(claim.run.id).first { $0.1["retiredRecord"] == .id(record) })
            for outcome in ["unknown","failed","denied"] {
                var changed = after
                var fields = proof.1.objectValue ?? [:]
                fields["status"] = .string(outcome)
                changed.components.receipts[proof.0] = .object(fields)
                #expect(throws:(any Error).self) { try RecordEvidence.shared.read(request,state:changed,local:true) }
            }
            var differentTask = after
            var fields = proof.1.objectValue ?? [:]
            fields["task"] = .id(UUID())
            differentTask.components.receipts[proof.0] = .object(fields)
            #expect(throws:(any Error).self) { try RecordEvidence.shared.read(request,state:differentTask,local:true) }
            var revoked = after
            revoked.detach([binding.id])
            #expect(throws:(any Error).self) { try RecordEvidence.shared.read(request,state:revoked,local:true) }
        }
    }
}

struct ResourcePilotTests {
    /// Supply both checked Flashcards archives under comp-flashcards/dist.
    @Test(.enabled(if:ProcessInfo.processInfo.environment["AIDES_FLASHCARD_MIGRATION_PACKS"] != nil))
    func flashcardsOptionalMigration() async throws {
        let w = try await PilotWorkspace(sourceVariable:"AIDES_FLASHCARD_MIGRATION_PACKS")
        defer { w.f.cleanup() }
        let installation = try await w.install("flashcards",version:"1.0.0")
        let dataset = try await w.call("createDataset",["area":.id(w.area),"entry":.string("flashcards"),
            "name":.string("Study"),"installation":.id(installation)]).identifier("dataset")
        let grant = CJ.object(["dataset":.id(dataset),"permissions":.array([.string("read"),.string("manage")])])
        let original = try await w.bind(installation,entry:"flashcards",slots:["flashcards":grant])
        let stored = CJ.object(["id":.string("old"),"question":.string("Review"),"answer":.string("Synthetic"),
            "nextDate":.string("2026-12-24"),"interval":.int(7),"version":.int(6),
            "document":.id(UUID()),"versionOfDocument":.int(2),"location":.string("p. 3"),"sourceName":.string("Test page")])
        try await w.store.update { state in
            state.components.datasets[dataset]?.records["flashcards"] = [stored]
            try state.components.datasets[dataset]?.validate()
        }
        let directory = w.registry.workspace
        func persisted() throws -> ComponentDataset {
            try #require(try StateStore<ServerState>.readExisting(directory:directory)?.components.datasets[dataset])
        }
        let prior = try persisted()
        #expect(prior.definition["version"] == .int(1))
        let card = CJ.object(["id":.string("new"),"question":.string("Word"),"answer":.string("Meaning"),
                              "nextDate":.string("2026-12-25"),"interval":.int(1)])
        @Sendable func write(_ set:inout ComponentDataset) throws {
            _ = try set.perform(.object(["action":.string("commit"),"collection":.string("flashcards")]),
                input:.object(["records":.array([card]),"revision":.int(set.revision)]),effects:["create"],installation:installation)
        }
        var old = prior
        #expect(throws:(any Error).self) { try write(&old) }
        await #expect(throws:(any Error).self) {
            try await w.call("install",["installation":.id(installation),"zip":.string("YWJj")])
        }
        #expect(try await w.store.snapshot().activeBinding(original.id).enabled)
        _ = try await w.install("flashcards",version:"1.1.0",replacing:installation)
        #expect((try? await w.store.snapshot().activeBinding(original.id)) == nil)
        let transfer = ["area":CJ.id(w.area),"installation":.id(installation),"dataset":.id(dataset)]
        let preview = try await w.call("migrationPreview",transfer)
        let ticket = try #require(preview["migration"])
        #expect(ticket["changes"]?.strings == ["document","versionOfDocument","location","sourceName"].map {
            "flashcards.\($0): required → optional"
        })
        #expect(!String(decoding:try JSONEncoder().encode(ticket),as:UTF8.self).contains("Synthetic"))
        await #expect(throws:(any Error).self) { try await w.call("transfer",transfer) }
        var wrong = try #require(ticket.objectValue)
        wrong["changes"] = .array([])
        let tampered = transfer.merging(["migration":.object(wrong)]) { a,_ in a }
        await #expect(throws:(any Error).self) { try await w.call("transfer",tampered) }
        #expect(try persisted().definition == prior.definition)
        #expect(try persisted().records == prior.records)
        await #expect(throws:(any Error).self) {
            try await w.bind(installation,entry:"flashcards",slots:["flashcards":grant])
        }
        let approval = transfer.merging(["migration":ticket]) { a,_ in a }
        try await w.call("transfer",approval)
        await #expect(throws:(any Error).self) { try await w.call("transfer",approval) }
        let upgraded = try persisted()
        #expect(upgraded.definition["version"] == .int(2))
        #expect(upgraded.records == prior.records)
        #expect(upgraded.revision == prior.revision+1)
        #expect(upgraded.id == prior.id && upgraded.area == prior.area && upgraded.manager == installation)
        let schema = try #require(upgraded.definition["collections"]?.list.first?["schema"])
        #expect(schema["required"]?.strings == ["id","question","answer","nextDate","interval"])
        #expect(schema["properties"] == prior.definition["collections"]?.list.first?["schema"]?["properties"])
        #expect(await w.store.snapshot().components.settings[original.id]?["slots"]?["flashcards"] == nil)
        let binding = try await w.bind(installation,entry:"flashcards",slots:["flashcards":grant])
        let page = try await w.bind(installation,entry:"flashcards",kind:"view",connector:binding)
        try await w.store.update { state in
            var set = try #require(state.components.datasets[dataset])
            try write(&set)
            state.components.datasets[dataset] = set
        }
        let result = try await w.invoke(page,"list",device:w.f.peer)
        let rows = try #require(result["data"]?["items"]?.arrayValue)
        #expect(rows.count == 2 && rows.contains(stored))
        let fresh = try #require(rows.first(where:{ $0["id"] == .string("new") }))
        #expect(fresh["document"] == nil && fresh["sourceName"] == nil && fresh["location"] == nil && fresh["versionOfDocument"] == nil)
    }

    @Test(.enabled(if:ProcessInfo.processInfo.environment["AIDES_PILOT_PACKS"] != nil),arguments:["calendar","finance"])
    func upgradeAndApprove(_ product:String) async throws {
        let workspace = try await PilotWorkspace()
        defer { workspace.f.cleanup() }
        let calendar = product == "calendar"
        let entry = calendar ? "calendar" : "ledger"
        let id = try await workspace.install(product,version:"1.0.0")
        let set = try await workspace.call("createDataset",["area":.id(workspace.area),"entry":.string(entry),"name":.string("Example"),"installation":.id(id)]).identifier("dataset")
        let collection = calendar ? "events" : "records"
        let old = try await workspace.bind(id,entry:entry)
        try await workspace.store.update { state in
            var rows = [CJ]()
            if calendar {
                rows.append(.object(["id":.string("old"),"date":.string("2024-02-29"),"title":.string("All day"),"version":.int(5)]))
            } else {
                for i in 0..<5001 {
                    rows.append(.object(["id":.string("item-\(i)"),"date":.string("2026-10-01"),"description":.string("Synthetic"),
                                         "category":.string("test"),"amount":.string("0.10"),"version":.int(2)]))
                }
            }
            state.components.datasets[set]?.records[collection] = rows
            try state.components.datasets[set]?.validate()
        }
        await #expect(throws:(any Error).self) { try await workspace.call("install",["installation":.id(id),"zip":.string("YWJj")]) }
        #expect(try await workspace.store.snapshot().activeBinding(old.id).enabled)
        _ = try await workspace.install(product,replacing:id)
        #expect((try? await workspace.store.snapshot().activeBinding(old.id)) == nil)
        if calendar {
            let transfer = ["area":CJ.id(workspace.area),"installation":.id(id),"dataset":.id(set)]
            let preview = try await workspace.call("migrationPreview",transfer)
            let ticket = try #require(preview["migration"])
            try await workspace.call("transfer",transfer.merging(["migration":ticket]) { a,_ in a })
            let event = try #require(await workspace.store.snapshot().components.datasets[set]?.records["events"]?.first)
            #expect(event["time"] == .string("") && event["timeZone"] == .string("") && event["version"] == .int(5))
        }
        let grant = CJ.object(["dataset":.id(set),"permissions":.array(["read","manage"].map(CJ.string))])
        let connector = try await workspace.bind(id,entry:entry,slots:[entry:grant])
        let page = try await workspace.bind(id,entry:entry,kind:"view",connector:connector)
        await #expect(throws:(any Error).self) { try await workspace.invoke(page,"list",cap:3) }
        if calendar {
            try await workspace.agent(connector,text:"明天下午三点安排会议",title:"Schedule or move a meeting",args:#"{"daysFromToday":1,"time":"15:00","title":"会议"}"#)
            let response = try await workspace.invoke(page,"list",device:workspace.f.peer)
            let event = try #require(response["data"]?["items"]?.list.last)
            let tomorrow = try ComponentClock.context(at:.now.addingTimeInterval(86400),zone:"Australia/Melbourne")["today"]
            #expect(event["date"] == tomorrow && event["time"] == .string("15:00") && event["timeZone"] == .string("Australia/Melbourne"))
            #expect(response["recordOffers"]?.list.isEmpty == false)
            let widget = try await workspace.bind(id,entry:"agenda",kind:"widget",connector:connector)
            let schedule = try await workspace.invoke(widget,"agenda")
            #expect(schedule["data"]?["items"]?.list.last?["time"] == .string("15:00"))
        } else {
            let week = try await workspace.invoke(page,"weekly",input:.object(["through":.string("2026-10-06")]))
            #expect(week["data"]?["net"] == .string("500.10"))
            let csv = "id,date,amount,description,category\nitem-5000,2026-10-01,0.10,Synthetic,test"
            let duplicate = try await workspace.invoke(page,"preview",input:.object(["csv":.string(csv)]),auto:false)
            #expect(duplicate["data"]?["duplicates"] == .int(1))
            let chosen = try await workspace.invoke(page,"list",input:.object(["ids":.array([.string("item-5000")])]))
            let offer = try #require(chosen["recordOffers"]?.list.first?["token"]?.uuid)
            try await workspace.agent(connector,text:"修改交易分类",title:"Change one transaction category",args:#"{"id":"item-5000","version":2,"category":"travel"}"#,record:offer)
            let response = try await workspace.invoke(page,"list",input:.object(["ids":.array([.string("item-5000")])]))
            #expect(response["data"]?["items"]?.list.first?["category"] == .string("travel"))
            #expect(response["recordOffers"]?.list.isEmpty == false)
        }
        try await workspace.call("remove",["binding":.id(connector.id)])
        await #expect(throws:(any Error).self) { try await workspace.invoke(page,"list") }
        #expect(await workspace.store.snapshot().components.datasets[set] != nil)
    }
}
#endif

#if DEBUG
extension ResourcePilotTests {
    @Test(.enabled(if:ProcessInfo.processInfo.environment["AIDES_PILOT_PACKS"] != nil))
    func libraryAndCardsPreserveIndependentCopies() async throws {
        let w = try await PilotWorkspace()
        defer { w.f.cleanup() }
        let library = try await w.install("library",version:"1.0.0")
        let legacy = try await w.bind(library,entry:"documents")
        let folder = w.f.root.appending(path:"Course")
        try LocalImport.makeDirectory(folder)
        let original = folder.appending(path:"optics.md")
        let bytes = Data("Spectra from a prism.".utf8)
        try bytes.write(to:original)
        let doc = LibraryDocument(binding:legacy.id,name:original.lastPathComponent,digest:LocalImport.digest(bytes),version:2)
        try LocalImport.makeDirectory(w.registry.file(doc.id).deletingLastPathComponent())
        try bytes.write(to:w.registry.file(doc.id))
        try await w.store.update { $0.documents = [doc] }
        enum Interrupted:Error { case cancelled }
        await #expect(throws:Interrupted.self) {
            try await w.store.update { state -> Void in
                try state.migrateDocumentCollections(registry:w.registry)
                throw Interrupted.cancelled
            }
        }
        #expect(await w.store.snapshot().components.datasets.isEmpty)
        for _ in 0..<2 { try await w.store.update { try $0.migrateDocumentCollections(registry:w.registry) } }
        let collection = legacy.id
        let restored = try #require(try StateStore<ServerState>.readExisting(directory:w.registry.workspace))
        #expect(restored.components.datasets.count == 1)
        #expect(restored.components.datasets[collection]?.documentIDs == [doc.id])
        #expect(restored.documents?.first?.digest == doc.digest)
        #expect(restored.contextDocuments(legacy,local:false).isEmpty)
        _ = try await w.install("library",replacing:library)
        try await w.call("remove",["binding":.id(legacy.id)])
        let grant = CJ.object(["dataset":.id(collection),"permissions":.array(["list","search","read","reference"].map(CJ.string))])
        let reader = try await w.bind(library,entry:"documents",slots:["documents":grant])
        let view = try await w.bind(library,entry:"library",kind:"view",connector:reader)
        let flashcards = try await w.install("flashcards",version:"1.0.0")
        let second = try await w.bind(flashcards,entry:"flashcards",slots:["documents":grant])
        let cards = try await w.bind(flashcards,entry:"flashcards",kind:"view",connector:second)
        let list = try await w.invoke(view,"list")
        #expect(list["data"]?["items"]?.list.first?["id"] == .id(doc.id))
        await #expect(throws:(any Error).self) { try await w.call("deleteDataset",["dataset":.id(collection)]) }
        await #expect(throws:(any Error).self) { try await w.invoke(view,"tags",auto:false) }
        let labels = try await w.call("createDataset",["area":.id(w.area),"entry":.string("documents"),"name":.string("Labels"),"installation":.id(library)]).identifier("dataset")
        let writable = CJ.object(["dataset":.id(labels),"permissions":.array([.string("read"),.string("manage")])])
        let organizer = try await w.bind(library,entry:"documents",slots:["documents":grant,"tags":writable])
        let organizerPage = try await w.bind(library,entry:"library",kind:"view",connector:organizer)
        let preview = try await w.invoke(organizerPage,"label",input:.object(["document":.id(doc.id),"version":.int(doc.version),"name":.string(doc.name),"tag":.string("Optics")]),auto:false)
        let proposed = try #require(preview["data"])
        let request = try await w.invoke(organizerPage,"tag",input:.object(["records":try #require(proposed["records"]),"revision":try #require(proposed["revision"])]),auto:false)
        let key = try request.identifier("approval")
        let decision = CJ.object(["action":.string("approve"),"area":.id(w.area),"binding":.id(organizerPage.id),
            "version":.int(organizerPage.version),"presentationVersion":.int(4),"approval":.id(key),"allow":.bool(true)])
        _ = try await w.f.service.invokePage(decision,device:w.f.owner,delivery:w.delivery)
        let saved = try await w.invoke(organizerPage,"tags",auto:false)
        #expect(saved["data"]?["items"]?.list.first?["tag"] == .string("Optics"))
        try await w.call("remove",["binding":.id(organizer.id)])
        await #expect(throws:(any Error).self) { try await w.invoke(organizerPage,"tags",auto:false) }
        try FileManager.default.moveItem(at:original,to:w.f.root.appending(path:"Moved.md"))
        try await w.gateway.rebuild(doc,store:w.store)
        let hit = try await w.invoke(view,"search",input:.object(["query":.string("prism")]),auto:false)
        let part = try #require(hit["data"]?["items"]?.list.first)
        #expect(part["id"] == .id(doc.id))
        let input = CJ.object(["document":.id(doc.id),"version":.int(doc.version),"location":try #require(part["location"]),
                               "question":.string("What splits light?"),"id":.string("card"),"revision":.int(0)])
        let prepared = try await w.invoke(cards,"prepare",input:input,auto:false,device:w.f.peer)
        #expect(prepared["data"]?["records"]?.list.first?["answer"] == part["text"])
        try await w.call("uninstall",["installation":.id(library)])
        let replay = try await w.invoke(cards,"prepare",input:input,auto:false,device:w.f.peer)
        #expect(replay["data"] == prepared["data"])
        let installedAgain = try await w.install("library")
        let ungranted = try await w.bind(installedAgain,entry:"documents",slots:[:])
        let state = await w.store.snapshot()
        #expect(throws:(any Error).self) { try state.grantedDocuments(ungranted,slot:"documents",permission:"read") }
        try Data("New spectrum from a prism.".utf8).write(to:original)
        let batch = try LocalImport(at:folder,documents:true)
        let token = UUID()
        try batch.stage(in:w.registry.workspace,id:token)
        let deleted = try await w.store.update { state in
            try w.gateway.apply(.init(state.contextRevision ?? 0,.importCopies(collection,token)),device:w.f.owner,state:&state)
        }
        #expect(deleted == [w.registry.file(doc.id)])
        let next = try #require(await w.store.snapshot().documents?.first)
        #expect(next.id != doc.id && next.version != doc.version && next.digest != doc.digest)
        await #expect(throws:(any Error).self) { try await w.invoke(cards,"prepare",input:input,auto:false) }
        await #expect(throws:(any Error).self) {
            try await w.call("copyDetail",["dataset":.id(collection),"document":.id(doc.id),"version":.int(doc.version)])
        }
        try await w.call("remove",["binding":.id(second.id)])
        await #expect(throws:(any Error).self) { try await w.invoke(cards,"prepare",input:input,auto:false) }
        let export = try await w.call("export",["dataset":.id(collection)])
        #expect(export["data"]?["attachments"]?.list.first?["digest"] == .string(next.digest))
        let copy = try await w.call("copyDetail",["dataset":.id(collection),"document":.id(next.id),"version":.int(next.version)])
        #expect(copy["text"]?.text.contains("New spectrum") == true)
        try await w.call("deleteDataset",["dataset":.id(collection)])
        #expect(await w.store.snapshot().documents?.isEmpty == true)
        #expect(!FileManager.default.fileExists(atPath:w.registry.file(next.id).path))
        #expect(try Data(contentsOf:original) == batch.files["optics.md"])
    }
}
#endif
