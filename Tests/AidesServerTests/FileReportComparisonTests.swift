#if DEBUG
import AidesCore
@testable import AidesExecution
import CoreText
import Foundation
import Synchronization
import Testing
@testable import AidesServer

/// Both documents have the same name. The model receives only the projected
/// directory and temporary per-binding aliases, never the staged file grants.
struct FileReportComparisonTests {
    static func archive() throws -> LocalImport {
        if let path = ProcessInfo.processInfo.environment["AIDES_PAGE_PICKER_PDF"] {
            return try ComponentArchive.unpack(Data(contentsOf:URL(filePath:path)))
        }
        let manifest = #"""
        {"id":"pdf","name":"PDF","version":"1.0.0","schemaVersion":1,"minAidesVersion":"0.8.0",
         "connectors":[{"id":"pdf","name":"Reports","entry":"connector/pdf.json"}],
         "views":[{"id":"pages","name":"Pages","entry":"views/pages.json","requires":["connector:pdf"]}]}
        """#
        let connector = #"""
        {"resources":[{"id":"source","type":"directory"}],"operations":[
         {"id":"files","name":"List selected files","effects":["read"],"availability":["agent","view"],
          "resources":["source"],"input":{"type":"object"},"output":{"type":"object","additionalProperties":true},
          "execution":{"adapter":"host","capability":"file","action":"list","version":1}},
         {"id":"inspect","name":"Read selected PDF pages","effects":["read"],"availability":["agent","view"],
          "resources":["source"],"input":{"type":"object","additionalProperties":true},
          "output":{"type":"object","additionalProperties":true},
          "execution":{"adapter":"host","capability":"format","action":"inspect","version":1,"profile":{"id":"pdf"}}}]}
        """#
        let view = #"{"title":"PDF","dataSources":[{"id":"files","operation":"files"}],"layout":[{"type":"text","text":"PDF"}]}"#
        return LocalImport(source:"test",files:["component.json":Data(manifest.utf8),
            "connector/pdf.json":Data(connector.utf8),"views/pages.json":Data(view.utf8)])
    }

    static func report(_ text:String, at folder:URL) throws {
        try LocalImport.makeDirectory(folder)
        var box = CGRect(x:0,y:0,width:440,height:280)
        let document = try #require(CGContext(folder.appending(path:"Report.pdf") as CFURL,mediaBox:&box,nil))
        document.beginPDFPage(nil)
        document.textPosition = CGPoint(x:20,y:140)
        CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string:text)),document)
        document.endPDFPage()
        document.closePDF()
    }

    static func bind(_ folder:URL, label:String, state:inout ServerState, registry:ComponentRegistry,
                     installation:String, area:UUID, entry:String = "pdf", view:String = "pages",
                     actions:Set<String> = ["list","read"]) throws -> ComponentBinding {
        let grant = try ComponentFileGrant(pin:ComponentFilePin.choose(folder,directory:true),actions:actions,
            resource:"source",installation:installation,area:area,entry:entry,binding:nil)
        let id = UUID()
        try LocalImport.makeDirectory(registry.data)
        try JSONEncoder().encode(grant).write(to:registry.data.appending(path:id.uuidString + ".file-grant"))
        var ops = entry == "pdf" ? ["files","inspect"] : ["files"]
        if entry == "pdf", ProcessInfo.processInfo.environment["AIDES_PAGE_PICKER_PDF"] != nil {
            ops += ["stage","save"]
        }
        try state.saveBinding(.object(["installation":.string(installation),"area":.id(area),"kind":.string("connector"),
            "entry":.string(entry),"name":.string(label),"resources":.array([.string("source")]),
            "fileTokens":.object(["source":.id(id)]),"operations":.array(ops.map(CJ.string))]),registry:registry)
        let connector = try #require(state.bindings?.last)
        try state.saveBinding(.object(["installation":.string(installation),"area":.id(area),"kind":.string("view"),
            "entry":.string(view),"connector":.id(connector.id)]),registry:registry)
        return connector
    }

    @Test(FormatWorkers(.pdf)) func comparesOnlyTwoExplicitLocalReports() async throws {
        let fixture = try await OperationFixture()
        defer { fixture.cleanup() }
        let service = fixture.service, store = service.store
        let registry = ComponentRegistry(workspace:service.host.directory,testImports:true)
        let area = try #require(fixture.chat.areaID)
        let chat = Chat(title:"Reports",role:.task,areaID:area)
        let labels = ["East","West","Hidden"]
        let values = ["Sales 120","Sales 155","Private 981"]
        let folders = labels.map { fixture.root.appending(path:$0) }
        for (folder,text) in zip(folders,values) { try Self.report(text,at:folder) }
        let library = try await ReviewTestLibrary(root:fixture.root,store:store)
        let connectors = try await store.update { state in
            state.app.chats.append(chat)
            try registry.install(Self.archive(),state:&state)
            let key = try #require(state.installed?.keys.first)
            state.components.areaMembers = [area:[key]]
            return try zip(folders,labels).map { folder,label in
                try Self.bind(folder,label:label,state:&state,registry:registry,installation:key,area:area)
            }
        }
        let state = await store.snapshot()
        let model = try #require(state.app.models.first { $0.kind == .mlx && $0.downloadAvailable == true })
        var choice = TurnSelection(revision:state.contextRevision ?? 0)
        choice.modelID = model.id
        choice.lookup = true
        choice.approved = Array(connectors.prefix(2).map(\.id))
        let input = NewMessage(text:"Compare East and West Report.pdf page 1. What is the sales difference?",
            modelID:model.id,approveCloud:false,cloudPreferenceRevision:nil,computerObservation:nil,
            attachments:nil,toolkitResourceID:nil,toolkitMailAccountID:nil,selection:choice)
        _ = try await service.message(in:chat.id,input:input,deviceID:fixture.peer)
        let claim = try #require(try await store.claimQueuedReply())
        let calls = Mutex(0)
        let client = ModelClient(exchange:{ _ in throw ModelExecutionError.unavailable },
            exchangeLines:{ _, _ in throw ModelExecutionError.unavailable },
            localGenerate:{ request, _, _ in
                let call = calls.withLock { $0 += 1; return $0 }
                let text = request.context.blocks.map(\.text).joined(separator:"\n")
                #expect(request.context.localOnly && request.provider == .mlx)
                #expect(!text.contains(fixture.root.path) && !text.contains(values[2]))
                let lines = text.components(separatedBy:"\n")
                let offers = request.context.blocks.flatMap { $0.offers ?? [] }
                func handle(_ title:String) throws -> String {
                    let offer = try #require(offers.first { $0.name.hasPrefix(title + " [") })
                    try #require(offer.op == "read_operation")
                    return offer.handle
                }
                var requests = [CJ]()
                switch call {
                case 1,2:
                    for label in labels.prefix(2) {
                        let list = try handle(label + " · List selected files")
                        var operation = list
                        var args = [String:CJ]()
                        if call == 2 {
                            let prefix = list + " result "
                            let row = try #require(lines.first { $0.hasPrefix(prefix) })
                            let listing = try JSONDecoder().decode(CJ.self,from:Data(row.dropFirst(prefix.count).utf8))
                            let item = try #require(listing["items"]?.list.first)
                            #expect(item["name"] == .string("Report.pdf"))
                            args = ["handle":try #require(item["handle"]),"params":.object(["pages":.array([.int(1)])])]
                            operation = try handle(label + " · Read selected PDF pages")
                        }
                        requests.append(.object(["op":.string("read_operation"),"handle":.string(operation),"input":.object(args)]))
                    }
                default:
                    for value in values.prefix(2) { #expect(text.contains(value)) }
                    if call > 3 {
                        #expect(text.range(of:"f[0-9]+-[0-9A-Fa-f]{8}",options:.regularExpression) == nil)
                        return ModelOutput(text:"West exceeds East by 35.",inputTokens:10,outputTokens:1)
                    }
                    return ModelOutput(text:#"{"action":"answer"}"#,inputTokens:10,outputTokens:1)
                }
                let bytes = try JSONEncoder.sortedComponent(.object(["requests":.array(requests)]))
                return ModelOutput(text:String(decoding:bytes,as:UTF8.self),inputTokens:10,outputTokens:1)
            })
        let gateway = ModelGateway(host:service.host,store:store,chatGPT:service.chatGPT,localModels:library.library,client:client)
        let status = await AgentRuntime(claim,gateway:gateway,notifications:ReplyNotifications(),registry:registry).run()
        let latest = await store.snapshot()
        #expect(status == .completed)
        #expect(calls.withLock { $0 } == 4)
        let sources = latest.context.traces[claim.run.id]?.sources ?? []
        let inspected = sources.filter { $0.location.position.hasPrefix("operation/inspect/") }
        #expect(Set(inspected.map(\.location.id)) == Set(choice.approved))
        #expect(latest.agentReceipts(claim.run.id).allSatisfy { $0.1["preview"] == nil })
    }

    @Test(FormatWorkers(.pdf)) func literalFileUsesOnlyTheSelectedFolder() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let registry = ComponentRegistry(workspace:f.service.host.directory,testImports:true)
        let area = try #require(f.chat.areaID)
        let folders = ["Visible","Other"].map { f.root.appending(path:$0) }
        let contents = ["Selected KZ48", "Other PW93"]
        for (folder, text) in zip(folders, contents) { try Self.report(text, at:folder) }
        try FileManager.default.copyItem(at:folders[1].appending(path:"Report.pdf"),to:folders[0].appending(path:"Other.pdf"))
        let connectors = try await store.update { state in
            try registry.install(Self.archive(),state:&state)
            let key = try #require(state.installed?.keys.first)
            try registry.install(LocalImport(at: ComponentTests.library),state:&state)
            let library = try #require(state.installed?.keys.first { $0 != key })
            state.components.areaMembers = [area:[key,library]]
            let copy = ComponentBinding(area:area,component:library,kind:.connector,entry:"documents")
            try state.bind(copy)
            let data = try Data(contentsOf:folders[1].appending(path:"Report.pdf"))
            let doc = LibraryDocument(binding:copy.id,name:"Report.pdf",digest:LocalImport.digest(data),version:1)
            try LocalImport.makeDirectory(registry.file(doc.id).deletingLastPathComponent())
            try data.write(to:registry.file(doc.id))
            state.documents = [doc]
            return try folders.map { folder in
                try Self.bind(folder,label:folder.lastPathComponent,state:&state,registry:registry,installation:key,area:area)
            }
        }
        let gateway = OperationGateway(registry:registry)
        func start(_ question:String) async throws -> ContextRequest {
            var choice = TurnSelection(revision:await store.snapshot().contextRevision ?? 0)
            choice.modelID = f.model.id
            choice.lookup = false // A v3 ordinary request still offers eligible Area metadata.
            choice.approved = [connectors[0].id]
            let input = NewMessage(text:question,modelID:f.model.id,approveCloud:false,
                cloudPreferenceRevision:nil,computerObservation:nil,attachments:nil,
                toolkitResourceID:nil,toolkitMailAccountID:nil,selection:choice)
            _ = try await f.service.message(in:f.chat.id,input:input,deviceID:f.owner)
            let claim = try #require(try await store.claimQueuedReply())
            let state = await store.snapshot()
            return try #require(state.context.requests[claim.run.id])
        }
        // Mentioning a filename cannot change the signed folder selection.
        let question = "Read Report.pdf page 1."
        let prior = try await start(question)
        #expect(prior.basis?.namedFile == nil)
        let listed = try await gateway.invokeAgent(store:store,request:prior,binding:connectors[0],
                                                  operation:"files",input:.object([:]),host:f.service.host)
        let old = try #require(listed["items"]?.list.first { $0["name"] == .string("Other.pdf") }?["handle"])
        _ = try await f.service.cancelTask(prior.taskID,deviceID:f.owner)

        // Choose the individual file on the host. Rebinding the same connector
        // must invalidate its previous folder handles, including a live sibling.
        let original = connectors[0]
        let file = folders[0].appending(path:"Report.pdf")
        let grant = try ComponentFileGrant(pin: ComponentFilePin.choose(file, directory: false), actions:["read"],
            resource:"source", installation:original.component, area:area, entry:original.entry, binding:original.id)
        let ticket = UUID()
        try JSONEncoder().encode(grant).write(to:registry.data.appending(path:ticket.uuidString + ".file-grant"))
        let selected = try await store.update { state in
            try state.saveBinding(.object(["installation":.string(original.component),"area":.id(area),
                "id":.id(original.id),"version":.int(original.version),"kind":.string("connector"),
                "entry":.string(original.entry),"name":.string("Visible"),"resources":.array([.string("source")]),
                "fileTokens":.object(["source":.id(ticket)]),"operations":.array([.string("files"),.string("inspect")])]),
                registry:registry)
            return try #require(state.bindings?.first { $0.id == original.id })
        }
        try #require(selected.version > original.version)
        let request = try await start(question)
        let snapshot = await store.snapshot()
        try request.validateFormat()
        let basis = try #require(request.basis)
        let document = try #require(snapshot.documents?.first)
        #expect(basis.defaultTools && basis.namedFile == nil && basis.notes.isEmpty && basis.workspaceRead != nil)
        #expect(basis.selectedConnectors == [selected.id])
        #expect(basis.documents.count == 1 && basis.allows(document))
        let (_,catalog) = try gateway.runCatalog(for:request,in:snapshot,local:true,checking:nil)
        #expect(catalog.resources.map(\.document.id) == [document.id] && catalog.skills.isEmpty)
        let fileReads = catalog.operations.filter { $0.id == "files" || $0.id == "inspect" }
        #expect(Set(fileReads.map(\.binding.id)) == Set(connectors.map(\.id)))
        #expect(Set(fileReads.filter(\.explicit).map(\.id)) == ["files","inspect"])
        for item in fileReads {
            #expect(basis.permitsAreaTool(item.binding.id))
            #expect(item.explicit == (item.binding.id == selected.id))
            #expect(catalog.unambiguous(item) == item.explicit)
        }
        // The name in the question and the discoverable library copy are not
        // read receipts. Neither plan has the PDF bodies before a tool call.
        let work = try #require(snapshot.runs.first { $0.id == request.taskID })
        let base = try ChatContextPreparation.prepare(work:work, model:f.model, snapshot:snapshot)
        var session = try await TurnSession(request, latest:fixedState(snapshot), work:work, model:f.model,
            registry:registry, base:base, componentStore:store, componentHost:f.service.host)
        for purpose in [ContextPurpose.lookup, .reply] {
            let plan = try session.plan(purpose, model:f.model)
            let sent = try plan.input.reviewableText()
            #expect(!sent.contains("KZ48") && !sent.contains("PW93") && !sent.contains(f.root.path))
            #expect(!plan.trace.sources.contains { $0.location.id == document.id })
        }
        #expect((await store.snapshot()).agentReceipts(request.taskID).isEmpty)
        let current = try await gateway.invokeAgent(store:store,request:request,binding:selected,
                                                   operation:"files",input:.object([:]),host:f.service.host)
        #expect(current["items"]?.list.compactMap { $0["name"]?.text } == ["Report.pdf"])
        let input:CJ = .object(["handle":old,"params":.object(["pages":.array([.int(1)])])])
        await #expect(throws:(any Error).self) {
            try await gateway.invokeAgent(store:store,request:request,binding:selected,
                                          operation:"inspect",input:input,host:f.service.host)
        }
        let handle = try #require(current["items"]?.list.first?["handle"])
        let preview = try await gateway.invokeAgent(store:store,request:request,binding:selected,
            operation:"inspect",input:.object(["handle":handle,"params":.object(["pages":.array([.int(1)])])]),
            host:f.service.host)
        #expect(preview["result"]?["pages"]?.list.first?["text"] == .string(contents[0]))
        await #expect(throws:(any Error).self) {
            try await gateway.invokeAgent(store:store,request:request,binding:connectors[1],
                                          operation:"files",input:.object([:]),host:f.service.host)
        }
        try await store.update { $0.detach([connectors[0].id]) }
        await #expect(throws:(any Error).self) {
            try await gateway.invokeAgent(store:store,request:request,binding:selected,
                                          operation:"files",input:.object([:]),host:f.service.host)
        }
    }

    enum FolderChoice: Sendable { case ordinary, empty, sameLabelPair }

    @Test(arguments:[FolderChoice.ordinary, .empty, .sameLabelPair])
    func ambiguousUnlessBothDistinctSourcesAreChosen(_ mode:FolderChoice) async throws {
        let selected = mode == .sameLabelPair
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let area = try #require(f.chat.areaID)
        let registry = ComponentRegistry(workspace:f.service.host.directory,testImports:true)
        let folders = ["East","West"].map { f.root.appending(path:$0) }
        for folder in folders { try Self.report("Synthetic",at:folder) }
        let ids = try await f.service.store.update { state in
            try registry.install(Self.archive(),state:&state)
            let key = try #require(state.installed?.keys.first)
            state.components.areaMembers = [area:[key]]
            return try folders.enumerated().map { index,folder in
                let label = selected ? (index == 0 ? "Same" : "  SAME ") : folder.lastPathComponent
                return try Self.bind(folder,label:label,state:&state,registry:registry,installation:key,area:area).id
            }
        }
        var choice = TurnSelection(revision:await f.service.store.snapshot().contextRevision ?? 0)
        choice.modelID = f.model.id
        choice.approved = selected ? ids : []
        let input = NewMessage(text:"Compare reports",modelID:f.model.id,approveCloud:false,
            cloudPreferenceRevision:nil,computerObservation:nil,attachments:nil,toolkitResourceID:nil,
            toolkitMailAccountID:nil,selection:mode == .ordinary ? nil : choice)
        _ = try await f.service.message(in:f.chat.id,input:input,deviceID:f.peer)
        let claim = try #require(try await f.service.store.claimQueuedReply())
        let state = await f.service.store.snapshot()
        let request = try #require(state.context.requests[claim.run.id])
        let gateway = OperationGateway(registry:registry)
        let (_,catalog) = try gateway.runCatalog(for:request,in:state,local:true,checking:nil)
        let lists = catalog.operations.filter { $0.id == "files" }
        #expect(Set(lists.map(\.binding.id)) == Set(ids))
        #expect(Set(request.basis?.selectedConnectors ?? []) == Set(choice.approved))
        for item in catalog.operations {
            #expect(item.explicit == selected)
            #expect(!catalog.unambiguous(item))
        }
        for item in lists {
            await #expect(throws:ComponentAdapterError.denied) {
                try await gateway.invokeAgent(store:f.service.store,request:request,binding:item.binding,
                                              operation:"files",input:.object([:]),host:f.service.host)
            }
        }
        #expect((await f.service.store.snapshot()).agentReceipts(request.taskID).isEmpty)
        if !selected {
            var legacy = request
            legacy.basis?.selectionPolicy = 2
            #expect(!legacy.permitsWorkspaceDiscovery)
            #expect(throws:(any Error).self) { try legacy.validateRecall(of:input.text,state:state) }
        }
    }

    @Test(FormatWorkers(.pdf)) func selectionDoesNotCombineGrantsOrAuthorizeTransfers() async throws {
        let fixture = try await OperationFixture()
        defer { fixture.cleanup() }
        let service = fixture.service, store = service.store
        let registry = ComponentRegistry(workspace:service.host.directory,testImports:true)
        let gateway = OperationGateway(registry:registry)
        let area = try #require(fixture.chat.areaID)
        let folders = ["East","West","Hidden"].map { fixture.root.appending(path:$0) }
        for folder in folders { try Self.report("Sales",at:folder) }
        let connectors = try await store.update { state in
            try registry.install(Self.archive(),state:&state)
            let key = try #require(state.installed?.keys.first)
            state.components.areaMembers = [area:[key]]
            return try folders.enumerated().map { index,folder in
                try Self.bind(folder,label:folder.lastPathComponent,state:&state,registry:registry,
                    installation:key,area:area,actions:index == 1 ? ["list"] : ["list","read"])
            }
        }
        let snapshot = await store.snapshot()
        let model = fixture.model
        var selection = TurnSelection(revision:snapshot.contextRevision ?? 0)
        selection.modelID = model.id
        selection.lookup = true
        selection.approved = Array(connectors.prefix(2).map(\.id))
        let input = NewMessage(text:"Compare East and West",modelID:model.id,approveCloud:false,
            cloudPreferenceRevision:nil,computerObservation:nil,attachments:nil,toolkitResourceID:nil,
            toolkitMailAccountID:nil,selection:selection)
        _ = try await service.message(in:fixture.chat.id,input:input,deviceID:fixture.peer)
        let claim = try #require(try await store.claimQueuedReply())
        let frozen = await store.snapshot()
        let request = try #require(frozen.context.requests[claim.run.id])
        let (_,catalog) = try gateway.runCatalog(for:request,in:frozen,local:true,checking:nil)
        let changes = catalog.operations.filter { $0.id == "stage" || $0.id == "save" }
        if ProcessInfo.processInfo.environment["AIDES_PAGE_PICKER_PDF"] != nil {
            #expect(changes.count == 6)
        }
        for item in changes { #expect(!catalog.unambiguous(item)) }
        @Sendable func call(_ index:Int,_ operation:String,_ input:CJ = .object([:])) async throws -> CJ {
            try await gateway.invokeAgent(store:store,request:request,binding:connectors[index],
                operation:operation,input:input,host:service.host)
        }
        let east = try #require(try await call(0,"files")["items"]?.list.first?["handle"])
        let west = try #require(try await call(1,"files")["items"]?.list.first?["handle"])
        let params: CJ = .object(["pages":.array([.int(1)])])
        await #expect(throws:ComponentAdapterError.denied) { try await call(2,"files") }
        await #expect(throws:(any Error).self) {
            try await call(0,"inspect",.object(["handle":west,"params":params]))
        }
        for handle in [east,west] {
            await #expect(throws:(any Error).self) {
                try await call(1,"inspect",.object(["handle":handle,"params":params]))
            }
        }
        let inspected = try await call(0,"inspect",.object(["handle":east,"params":params]))
        #expect(inspected["result"]?["pages"]?.list.first?["text"] == .string("Sales"))
        try await store.update { $0.detach([connectors[1].id]) }
        await #expect(throws:(any Error).self) { try await call(1,"files") }
        let cloud = ModelProfile(name:"Cloud",kind:.openAI,endpoint:"",model:"test",connectionID:UUID())
        var candidate = connectors[0]
        candidate.eligible = true
        let key = candidate.id
        let grant = try frozen.agentGrant(candidate,#require(frozen.components.settings[key]))
        let basis = TaskBasis(target:.init(cloud),method:.openAIKey,reviewer:nil,refiner:nil,
            refinementEpoch:nil,automaticEpochs:[],approvedCloud:true,cloudPreferenceRevision:nil,
            selectionDigest:"",originDigest:"",attachmentDigest:nil,reference:nil,notes:[:],bindings:[:],packages:[:],
            documents:[:],operationGrants:[key.uuidString:grant],agentVersion:1,selectedConnectors:[key])
        let package = try #require(frozen.installed?[candidate.component])
        #expect(try ComponentContextRead.available(candidate,package:package,state:frozen,basis:basis,offset:0).isEmpty)
    }
}
#endif
