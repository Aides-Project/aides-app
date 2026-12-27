import AidesCore
@testable import AidesExecution
import CoreGraphics
import CoreText
import Foundation
import Synchronization
import Testing
@testable import AidesServer

struct DocumentRecipientTests {
    // Use only drawn glyphs on the test page. There is no PDF text layer.
    static func scan(_ text: String = "PELICAN REPORT", blank: Bool = false) throws -> Data {
        let image = try #require(CGContext(data:nil,width:1060,height:380,bitsPerComponent:8,bytesPerRow:0,
            space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue))
        var box = CGRect(x:0,y:0,width:1060,height:380)
        image.setFillColor(gray:1,alpha:1)
        image.fill(box)
        image.setFillColor(gray:0,alpha:1)
        image.textPosition = CGPoint(x:40,y:170)
        let font = CTFontCreateWithName("Helvetica" as CFString,56,nil)
        let line = NSAttributedString(string:text, attributes:[.init(kCTFontAttributeName as String):font])
        CTLineDraw(CTLineCreateWithAttributedString(line),image)
        let bytes = NSMutableData()
        let consumer = try #require(CGDataConsumer(data:bytes))
        let output = try #require(CGContext(consumer:consumer,mediaBox:&box,nil))
        output.beginPDFPage(nil)
        output.draw(try #require(image.makeImage()),in:box)
        output.endPDFPage()
        if blank {
            output.beginPDFPage(nil)
            output.setFillColor(gray:1,alpha:1)
            output.fill(box)
            output.endPDFPage()
        }
        output.closePDF()
        return bytes as Data
    }

    private static func install(_ state: inout ServerState, area: UUID, registry: ComponentRegistry,
                                bytes: Data) throws -> (ComponentBinding,LibraryDocument) {
        let manifest = #"""
        {"id":"paper","name":"Paper","schemaVersion":1,"minAidesVersion":"0.8.0","version":"1.0.0",
         "connectors":[{"id":"archive","name":"Archive","entry":"connector/archive.json"}]}
        """#
        let definition = #"""
        {"resources":[{"type":"documents","id":"sheets"}],
         "operations":[{"id":"search","name":"Search the archive","input":{"type":"object","properties":{"query":{"type":"string"}},"required":["query"],"additionalProperties":false},
          "output":{"type":"object"},"effects":["read"],"availability":["agent"],
          "execution":{"adapter":"storage","action":"documents","slot":"sheets"}}]}
        """#
        let source = LocalImport(source:"synthetic",files:["component.json": Data(manifest.utf8),
                                                            "connector/archive.json":Data(definition.utf8)])
        state.contextRevision = 0
        try registry.install(source,state:&state)
        let key = try #require(state.installed?.keys.first)
        state.components.areaMembers = [area:[key]]
        var binding = ComponentBinding(area:area,component:key,kind:.connector,entry:"archive")
        binding.eligible = true
        try state.bind(binding)
        binding = try #require(state.bindings?.last)
        var collection = ComponentDataset(area:area,name:"Scans",definition:ComponentDataset.documents)
        let doc = LibraryDocument(binding:collection.id,name:"Scan.pdf",digest:LocalImport.digest(bytes),version:1)
        try LocalImport.makeDirectory(registry.file(doc.id).deletingLastPathComponent())
        try bytes.write(to:registry.file(doc.id),options:.withoutOverwriting)
        collection.documentIDs = [doc.id]
        collection.copiesVerified = true
        state.components.datasets[collection.id] = collection
        state.documents = [doc]
        state.components.settings[binding.id] = .object(["operations":.array([.string("search")]),
            "slots":.object(["sheets":.object(["dataset":.id(collection.id),
            "permissions":.array(["read","search","list","reference","outbound"].map(CJ.string))])])])
        state.revise()
        return (binding,doc)
    }

    @Test(arguments: [false,true], [false,true])
    func recognitionStaysLocalViaSearchAndStorage(_ cloud: Bool, _ storage: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let host = try Host(environment:["AIDES_DATA_DIR":root.path])
        let service = try await AidesService(host:host,cloudCatalog:{ _,_ in [.init(id:"gpt-test",name:"Fixture")] })
        let device = try await service.pair(code:host.createInvite(),name:"Fixture").deviceID
        let registry = ComponentRegistry(workspace:host.directory)
        let area = Area(name:"Work",icon:.book,sortOrder:0)
        let chat = Chat(title:"Reports",role:.task,areaID:area.id)
        let model: ModelProfile
        var selection = TurnSelection(revision:0)
        if cloud {
            let saved = try await service.saveCloudKey(.init(apiKey:"fixture-key",replace:false),method:.openAIKey,deviceID:device)
            let id = try #require(saved.cloudConnections?.first?.id)
            let enabled = try await service.enableCloudConnection(id,deviceID:device)
            model = try #require(enabled.chatModels.first)
            selection.connectionID = id
            selection.credentialRevision = enabled.cloudConnection(for:model)?.credentialRevision
        } else { model = ModelProfile(name:"Fixture",kind:.mock,endpoint:"",model:"context-fixture") }
        let pair = try await service.store.update { state in
            if !cloud { state.app.models = [model] }
            state.app.areas = [area]
            state.app.chats = [chat]
            return try Self.install(&state,area:area.id,registry:registry,bytes:Self.scan(blank:true))
        }
        let (binding,doc) = pair
        let entries = try await OperationGateway(registry:registry).documentRows(binding:binding,device:device,
            query:nil,document:doc.id,version:1,slot:"sheets",allowRecognition:true,store:service.store)
        #expect(entries["partial"] == .bool(true))
        let parts = try Passage.parse(doc, bytes:Data(contentsOf:registry.file(doc.id)))
        #expect(parts.first?.missingPages == "2")
        #expect(parts.first?.displayPosition.contains("No readable text on p. 2") == true)
        selection.modelID = model.id
        selection.lookup = true
        selection.approved = [binding.id,doc.id]
        let request = NewMessage(text:"Please check the archive for the report.",modelID:model.id,approveCloud:cloud,
            cloudPreferenceRevision:nil,computerObservation:nil,attachments:nil,toolkitResourceID:nil,
            toolkitMailAccountID:nil,selection:selection)
        _ = try await service.message(in:chat.id,input:request,deviceID:device)
        let store = service.store
        let claim = try #require(try await store.claimQueuedReply())
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        let state = await latest()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work:claim.run,model:model,snapshot:state)
        var turn = try await TurnSession(pin,latest:latest,work:claim.run,model:model,registry:registry,base:base,
                                         componentStore:store,componentHost:host)
        let menu = try turn.plan(.lookup,model:model)
        let text = try menu.input.reviewableText()
        let offers = menu.input.blocks.filter { $0.kind == .progress }.flatMap { $0.offers ?? [] }
        let offer = try #require(offers.first { entry in
            storage ? entry.op == "read_operation" : entry.op == "search_resources" && entry.name == "Scan.pdf"
        })
        let handle = offer.handle
        #expect(!handle.isEmpty && text.contains(#""handle":"\#(handle)""#))
        #expect(!text.contains("PELICAN REPORT"))
        let read = storage
            ? #"{"requests":[{"op":"read_operation","handle":"\#(handle)","input":{"query":"PELICAN"}}]}"#
            : #"{"requests":[{"op":"search_resources","handle":"\#(handle)","query":"PELICAN"}]}"#
        do { _ = try await turn.evaluate(read,latest:latest) }
        catch { if !cloud { throw error } }
        let answer = try turn.plan(.reply,model:model)
        let content = try answer.input.reviewableText()
        #expect(content.contains("PELICAN REPORT") == !cloud)
        let bodies = Mutex<[String]>([])
        let client = ModelClient(exchange: { request in
            let data = try #require(request.httpBody)
            bodies.withLock { $0.append(String(decoding:data,as:UTF8.self)) }
            return HTTPPayload(statusCode:200,body:Data(#"{"status":"completed","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Fixture"}]}]}"#.utf8))
        }, exchangeLines:{ _,_ in throw ModelExecutionError.unavailable })
        let gateway = ModelGateway(host:host,store:store,chatGPT:service.chatGPT,localModels:service.localModels,client:client)
        _ = try await gateway.invoke(.init(claim:claim,model:model,plan:answer,registry:registry))
        let captured = bodies.withLock { $0 }
        #expect(captured.count == (cloud ? 1 : 0))
        #expect(!captured.joined().contains("PELICAN REPORT"))
        if !cloud {
            var changed = state
            changed.components.settings[binding.id] = .object([:])
            let policy = DispatchPolicy(claim:claim,model:model,plan:answer,registry:registry)
            #expect(throws: (any Error).self) { try policy.validate(changed) }
        }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await OperationGateway(registry:registry).documentRows(binding:binding,device:device,
                query:"PELICAN",slot:"sheets",allowRecognition:true,store:store)
        }
        await #expect(throws: (any Error).self) { try await cancelled.value }
    }
}
