#if DEBUG
import Foundation
import Synchronization
import Testing
import AidesCore
@testable import AidesExecution
@testable import AidesServer

/// Opt-in integration of the actual five independent archives. The runner
/// supplies synthetic PDFs and a disposable directory, never user documents.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["AIDES_FILE_SUITE"] != nil))
struct FileSuiteIntegrationTests {
    private struct Access: Sendable {
        let folder: URL
        let connector, skill: UUID
    }

    private struct Catalog {
        let key: String
        let lines: [String]
        func tool(_ title: String) throws -> String {
            let row = try #require(lines.first { $0.hasPrefix("o") && $0.localizedCaseInsensitiveContains(key + " · " + title) }, "No tool \(title)")
            let range = try #require(row.range(of:"^o[0-9]+-[0-9A-Fa-f]{8}",options:.regularExpression))
            return String(row[range])
        }
        func invoke(_ title: String, _ args: [String:CJ]) throws -> CJ {
            .object(["op":.string("invoke_operation"), "handle":.string(try tool(title)), "input":.object(args)])
        }
        func result(_ title: String) throws -> CJ {
            let prefix = try tool(title) + " result "
            let row = try #require(lines.first { $0.hasPrefix(prefix) }, "No result for \(title)")
            return try JSONDecoder().decode(CJ.self, from:Data(row.dropFirst(prefix.count).utf8))
        }
        func source(_ name: String) throws -> CJ {
            let list = try result("List selected files")
            return try #require(list["items"]?.list.first { $0["name"] == .string(name) }?["handle"])
        }
    }

    private enum Fault { case none, revoke, replace, full }
    private struct Workspace {
        let f: OperationFixture
        let registry: ComponentRegistry
        let library: ReviewTestLibrary
        let bindings: [String:Access]
        let area, model: UUID

        static func setup(_ f: OperationFixture, _ root: URL) async throws -> Self {
            let store = f.service.store
            let library = try await ReviewTestLibrary(root:f.root, store:store)
            let model = try #require(await store.snapshot().app.models.first { $0.kind == .mlx && $0.downloadAvailable == true })
            let registry = ComponentRegistry(workspace:f.service.host.directory, testImports:true)
            let area = try #require(f.chat.areaID)
            try LocalImport.makeDirectory(registry.data)
            try await store.update { state in
                var devices = DeviceBoard()
                devices.host = f.owner
                devices.profiles = [DeviceProfile(f.owner, alias:"Isolated Mac", enabled:true)]
                state.devices = devices
                state.contextRevision = 0
            }
            let names = ["documents", "spreadsheets", "presentations", "pdf", "files"]
            for name in names {
                let package = try ComponentArchive.unpack(Data(contentsOf:root.appending(path:name + ".zip")))
                try await f.service.installFixtureArchive(package, as: f.owner)
            }
            let bindings = try await store.update { state -> [String:Access] in
                var result = [String:Access]()
                for name in names {
                    let folder = f.root.appending(path:name)
                    try LocalImport.makeDirectory(folder)
                    if name == "pdf" {
                        for file in ["A.pdf", "B.pdf"] {
                            try FileManager.default.copyItem(at:root.appending(path:file), to:folder.appending(path:file))
                        }
                    }
                    let package = try #require(state.installed?.values.first { $0.manifest.id == name })
                    try registry.verifyContents(package)
                    let id = package.storageKey
                    // Only the original local format skill can receive a file
                    // grant. Provider-specific skills remain unbound.
                    let definition = try package.fixtureConnector(name)
                    let skill = try #require(package.manifest.skills?.first { $0.requires == ["connector:" + name] })
                    let ops = try #require(definition["operations"]?.list.filter {
                        $0["availability"]?.strings.contains("agent") == true
                    }.compactMap { $0["id"] })
                    state.components.areaMembers = [area:Array(state.installed!.keys)]
                    func grant(_ actions: Set<String>) throws -> CJ {
                        let value = ComponentFileGrant(pin:try ComponentFilePin.choose(folder,directory:true), actions:actions,
                            resource:"source",installation:id,area:area,entry:name,binding:nil)
                        let key = UUID()
                        try JSONEncoder().encode(value).write(to:registry.data.appending(path:key.uuidString+".file-grant"))
                        return .id(key)
                    }
                    let actions: Set<String> = name == "files" ? ["list","read","move"] : ["list","read"]
                    try state.saveBinding(.object(["installation":.string(id),"area":.id(area),"kind":.string("connector"),
                        "entry":.string(name),"resources":.array([.string("source")]),
                        "fileTokens":.object(["source":try grant(actions),"output":try grant(["create"])]),
                        "operations":.array(ops)]),registry:registry)
                    let source = try #require(state.bindings?.last)
                    try state.saveBinding(.object(["installation":.string(id),"area":.id(area),"kind":.string("skill"),
                        "entry":.string(skill.id),"connector":.id(source.id)]),registry:registry)
                    result[name] = Access(folder:folder,connector:source.id,skill:try #require(state.bindings?.last?.id))
                }
                return result
            }
            try #require(Set(bindings.values.map(\.connector)).count == 5)
            return Self(f:f, registry:registry, library:library, bindings:bindings, area:area, model:model.id)
        }

        func save(_ key:String, _ operation:String, _ output:String, _ message:String,
                  source:String? = nil, attachment:String? = nil, fault:Fault = .none, params:String) async throws {
            let data = try JSONDecoder().decode(CJ.self, from:Data(params.utf8))
            let folder = try #require(bindings[key]?.folder)
            let originals = try [source, attachment].compactMap { $0 }.map { name in
                let url = folder.appending(path:name)
                return (url, try Data(contentsOf:url))
            }
            try await turn(key, "\(message) Save a reviewed copy as \(output).", outputs:[output], fault:fault) { c,n in
                if n == 2 {
                    var args: [String:CJ] = ["name":.string(output),"params":data]
                    if let source { args["handle"] = try c.source(source) }
                    if let attachment { args["attachments"] = .array([try c.source(attachment)]) }
                    return [try c.invoke(operation,args)]
                }
                return [try c.invoke("Save a reviewed",["name":.string(output),
                    "directory":try #require(c.result("List selected files")["directory"]),
                    "handle":try #require(c.result(operation)["file"])])]
            }
            for (url,before) in originals where fault != .replace || url.lastPathComponent != source {
                #expect(try Data(contentsOf:url) == before)
            }
            if fault != .none { print("I1 blocked", fault, output) }
        }

        func inspect(_ key:String, _ operation:String, _ source:String, _ params:String) async throws -> CJ {
            let item = Mutex<CJ?>(nil)
            let data = try JSONDecoder().decode(CJ.self, from:Data(params.utf8))
            try await turn(key, "Check \(source) using \(operation) and confirm the contents.", outputs:[]) { c,n in
                if n == 2 {
                    return [try c.invoke(operation,["handle":try c.source(source),"params":data])]
                }
                let value = try c.result(operation)
                item.withLock { $0 = value["result"] }
                return []
            }
            return try #require(item.withLock { $0 })
        }

        func turn(_ key:String, _ message:String, outputs:[String], fault:Fault = .none,
                  plan:@escaping @Sendable (Catalog,Int) throws -> [CJ]) async throws {
            let access = try #require(bindings[key])
            let store = f.service.store
            var choice = TurnSelection(revision:await store.snapshot().contextRevision ?? 0)
            choice.lookup = true
            choice.modelID = model
            choice.skill = access.skill
            choice.approved = [access.connector]
            let chat = Chat(title:"Review",role:.task,areaID:area)
            try await store.update { $0.app.chats.append(chat) }
            let input = NewMessage(text:"On the workspace host check the list of selected files. " + message,
                modelID:model, approveCloud:false, cloudPreferenceRevision:nil, computerObservation:nil,
                attachments:nil, toolkitResourceID:nil, toolkitMailAccountID:nil, selection:choice)
            _ = try await f.service.message(in:chat.id,input:input,deviceID:f.owner)
            let claim = try #require(try await store.claimQueuedReply())
            let calls = Mutex(0)
            let receipt = Mutex<[CJ]>([])
            let client = ModelClient(exchange:{ _ in throw ModelExecutionError.unavailable },
                exchangeLines:{ _, _ in throw ModelExecutionError.unavailable },
                localGenerate:{ request, _, _ in
                    #expect(request.provider == .mlx && request.apiKey == nil && request.context.localOnly)
                    let blocks = request.context.blocks
                    #expect(!blocks.contains { $0.text.contains(access.folder.path) })
                    if let lookup = blocks.first(where:{ $0.label.contains("catalog") }) {
                        let index = calls.withLock { $0 += 1; return $0 }
                        let catalog = Catalog(key:key, lines:lookup.text.components(separatedBy:"\n"))
                        let ops = try index == 1 ? [catalog.invoke("List selected files",[:])] : plan(catalog,index)
                        let bytes = try JSONEncoder.sortedComponent(ops.isEmpty ? .object(["action":.string("answer")]) : .object(["requests":.array(ops)]))
                        return ModelOutput(text:String(decoding:bytes,as:UTF8.self),inputTokens:10,outputTokens:1)
                    }
                    if let row = blocks.first(where:{ $0.label.contains("Verified receipt") }) {
                        let value = try JSONDecoder().decode(CJ.self,from:Data(row.text.utf8))
                        receipt.withLock { $0 = value["items"]?.list ?? [] }
                    }
                    return ModelOutput(text:"Checked.",inputTokens:10,outputTokens:1)
                })
            let gateway = ModelGateway(host:f.service.host,store:store,chatGPT:f.service.chatGPT,
                localModels:library.library,client:client)
            func run(_ claim:ClaimedReply) async -> WorkStatus {
                await AgentRuntime(claim,gateway:gateway,notifications:ReplyNotifications(),registry:registry).run()
            }
            let status = await run(claim)
            let paused = await store.snapshot()
            let info = paused.runs.first { $0.id == claim.run.id }
            let lookups = calls.withLock { $0 }
            try #require(lookups == 3, "\(key) \(outputs) \(status) \(info?.error ?? "-")")
            if outputs.isEmpty {
                try #require(status == .completed)
                return
            }
            try #require(status == .waiting && info?.error == "componentApproval", "\(key) \(status) \(info?.error ?? "-")")
            let before = try FileManager.default.contentsOfDirectory(atPath:access.folder.path).sorted()
            #expect(Set(outputs).isDisjoint(with:before))
            let detail = try await f.service.operationDetails(claim.run.id,device:f.owner)
            let row = try #require(detail.componentReview)
            let args = try #require(row["review"]?["arguments"]?.stringValue)
            #expect(outputs.allSatisfy { args.contains($0) })
            let decision = OperationDecision(id:try row.identifier("operationID"), fingerprint:try row.field("digest"),
                sequence:try #require(detail.sequence),approve:true)
            if fault == .revoke {
                try await store.update { $0.detach([access.connector]) }
                await #expect(throws:(any Error).self) { try await f.service.decide(claim.run.id,input:decision,device:f.owner) }
                #expect(try FileManager.default.contentsOfDirectory(atPath:access.folder.path).sorted() == before)
                return
            }
            _ = try await f.service.decide(claim.run.id,input:decision,device:f.owner)
            if fault == .replace {
                try Data("changed".utf8).write(to:access.folder.appending(path:"A.pdf"),options:.atomic)
            }
            let resumed = try #require(try await store.claimQueuedReply())
            let hit = Mutex(false)
            let done = await FileSaveHost.$failure.withValue({ _, phase in
                if fault == .full && phase == "write" {
                    hit.withLock { $0 = true }
                    throw POSIXError(.ENOSPC)
                }
            }) { await run(resumed) }
            #expect(hit.withLock { $0 } == (fault == .full))
            let items = receipt.withLock { $0 }
            if fault != .none {
                #expect(done != .completed && items.isEmpty)
                #expect(try FileManager.default.contentsOfDirectory(atPath:access.folder.path).sorted() == before)
                return
            }
            try #require(done == .completed)
            #expect(items.map { $0["name"]?.text } == outputs)
            for item in items {
                let file = access.folder.appending(path:try item.field("name"))
                #expect(item["status"] == .string("ok"))
                if key != "files" {
                    #expect(item["digest"] == .string(try LocalImport.digest(Data(contentsOf:file))))
                }
            }
            print("I1",key,"approved and verified",outputs)
        }
    }

    @Test(FormatWorkers(.docx, .xlsx, .pptx, .pdf)) func jointFileWorkflow() async throws {
        let root = URL(fileURLWithPath:try #require(ProcessInfo.processInfo.environment["AIDES_FILE_SUITE"]))
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let w = try await Workspace.setup(f,root)
        try await w.save("documents","Stage a styled DOCX","Report.docx","Draft a DOCX with title Alpha.",
            params:#"{"blocks":[{"type":"paragraph","style":"Title","text":"Alpha"}]}"#)
        let doc = try await w.inspect("documents","Read DOCX","Report.docx",#"{"structure":true}"#)
        let version = try doc.field("version")
        let anchor = try #require(doc["paragraphs"]?.list.first)
        try #require(anchor["text"] == .string("Alpha"))
        let paragraph = try anchor.field("anchor")
        try await w.save("documents","Stage anchored","Edited.docx",
            "I confirm Report.docx version \(version), paragraph \(paragraph). Replace Alpha with Beta.", source:"Report.docx",
            params:#"{"version":"\#(version)","edits":[{"type":"replace","anchor":"\#(paragraph)","find":"Alpha","text":"Beta"}]}"#)
        let revised = try await w.inspect("documents","Read DOCX","Edited.docx",#"{"structure":true}"#)
        #expect(revised["paragraphs"]?.list.first?["text"] == .string("Beta"))
        try await w.save("spreadsheets","Stage a new workbook","Budget.xlsx","Create Sheet1 with 2, 3 and their sum in A1:A3.",
            params:#"{"sheet":"Sheet1","range":"A1:A3","edits":[{"op":"set","sheet":"Sheet1","address":"A1","type":"number","value":2},{"op":"set","sheet":"Sheet1","address":"A2","type":"number","value":3},{"op":"set","sheet":"Sheet1","address":"A3","type":"formula","value":"SUM(A1:A2)"}]}"#)
        let sheet = #"{"sheet":"Sheet1","range":"A1:A3"}"#
        let budget = try await w.inspect("spreadsheets","Read typed cells","Budget.xlsx",sheet)
        #expect(budget["cells"]?.list.last?["value"] == .string("5"))
        try await w.save("spreadsheets","Stage XLSX changes","Edited.xlsx","Change Budget.xlsx Sheet1 A2 to 7.",source:"Budget.xlsx",
            params:#"{"sheet":"Sheet1","range":"A1:A3","edits":[{"op":"set","sheet":"Sheet1","address":"A2","type":"number","value":7}]}"#)
        let recalculated = try await w.inspect("spreadsheets","Read typed cells","Edited.xlsx",sheet)
        #expect(recalculated["cells"]?.list.last?["value"] == .string("9"))
        try await w.save("presentations","Create or edit a PPTX","Overview.pptx","Create a single slide titled Alpha with body First.",
            params:#"{"edits":[{"op":"add","title":"Alpha","body":"First"}]}"#)
        let deck = try await w.inspect("presentations","Read PPTX","Overview.pptx","{}")
        let slide = try #require(deck["slides"]?.list.first)
        let shape = try #require(slide["shapes"]?.list.first { $0["text"] == .string("Alpha") })
        let slideID = try #require(slide["id"]?.intValue)
        let shapeID = try #require(shape["id"]?.intValue)
        try await w.save("presentations","Create or edit a PPTX","Edited.pptx",
            "In Overview.pptx slide \(slideID) shape \(shapeID), replace Alpha with Beta.",source:"Overview.pptx",
            params:#"{"edits":[{"op":"text","slide":\#(slideID),"shape":\#(shapeID),"text":"Beta"}]}"#)
        let edited = try await w.inspect("presentations","Read PPTX","Edited.pptx","{}")
        #expect(edited["slides"]?.list.first?["title"] == .string("Beta"))
        try await checkPDF(w,root)
        // Optional independent readers only consume these synthetic exports.
        if let folder = ProcessInfo.processInfo.environment["AIDES_FILE_TEST_OUTPUT"] {
            let destination = URL(fileURLWithPath:folder)
            for (key, access) in w.bindings {
                let names = try FileManager.default.contentsOfDirectory(atPath:access.folder.path)
                for name in names where key != "pdf" || !["A.pdf","B.pdf"].contains(name) {
                    try FileManager.default.copyItem(at:access.folder.appending(path:name), to:destination.appending(path:name))
                }
            }
        }
    }

    private func checkPDF(_ w: Workspace, _ root:URL) async throws {
        // A and B were expressly selected for this job. Neither resulting
        // documents nor staged handles are silently shared across bindings.
        let pdf = try #require(w.bindings["pdf"]?.folder)
        let inspect = "Read selected PDF pages"
        let assemble = "Arrange, rotate"
        let scan = try await w.inspect("pdf",inspect,"A.pdf",#"{"pages":[2]}"#)
        #expect(scan["canCopy"] == .bool(true) && scan["canAssemble"] == .bool(true))
        #expect(scan["pages"]?.list.first?["hasText"] == .bool(false))
        let text = try await w.inspect("pdf",inspect,"B.pdf",#"{"pages":[1]}"#)
        #expect(text["canAssemble"] == .bool(true))
        #expect(text["pages"]?.list.first?["text"]?.text.contains("Review B") == true)
        try await w.turn("pdf","Recognize scanned PDF page 2 of A.pdf locally and report OCR confidence.",outputs:[]) { c,n in
            let operation = "Recognize one scanned"
            if n == 2 { return [try c.invoke(operation,["handle":try c.source("A.pdf"),"page":.int(2)])] }
            let result = try c.result(operation)
            #expect(result["ocr"] == .bool(true) && result["page"] == .int(2))
            #expect(result["text"]?.text.contains("MUSEUM") == true)
            guard case .number(let confidence) = result["confidence"] else {
                Issue.record("Missing OCR confidence")
                return []
            }
            #expect(confidence > 0 && confidence <= 1)
            print("I1 PDF page 2 OCR confidence",confidence)
            return []
        }
        let merge = #"{"pages":[{"source":1,"page":2,"rotate":90},{"source":2,"page":1}]}"#
        let request = "Merge A.pdf page 2 turned 90 degrees clockwise and B.pdf page 1 in this order."
        try await w.save("pdf",assemble,"Full.pdf",request,source:"A.pdf",attachment:"B.pdf",fault:.full,params:merge)
        try await w.save("pdf",assemble,"Merged.pdf",request,source:"A.pdf",attachment:"B.pdf",params:merge)
        let combined = try await w.inspect("pdf",inspect,"Merged.pdf",#"{"pages":[1,2]}"#)
        #expect(combined["pages"]?.list.map { $0["rotation"] } == [.int(90),.int(0)])
        for i in [1,2] {
            try await w.save("pdf",assemble,"Part\(i).pdf","Extract page \(i) of Merged.pdf.",source:"Merged.pdf",
                params:#"{"pages":[{"source":1,"page":\#(i)}]}"#)
        }
        for file in ["A.pdf","B.pdf"] {
            let original = try Data(contentsOf:root.appending(path:file))
            #expect(try Data(contentsOf:pdf.appending(path:file)) == original)
        }

        // Simulate explicit user selection of two separately copied exports,
        // preserving the original PDFs even when the rename succeeds.
        let files = try #require(w.bindings["files"]?.folder)
        for i in [1,2] {
            let part = "Part\(i).pdf"
            try FileManager.default.copyItem(at:pdf.appending(path:part),to:files.appending(path:part))
        }
        let names = ["Scan-001.pdf","Scan-002.pdf"]
        try await w.turn("files","Preview and rename both PDFs in order to Scan-001.pdf and Scan-002.pdf.",outputs:names) { c,n in
            let preview = "Preview a rename rule"
            if n == 2 {
                let list = try c.result("List selected files")
                return [try c.invoke(preview,["handles":.array([try c.source("Part1.pdf"),try c.source("Part2.pdf")]),
                    "directory":try #require(list["directory"]),"prefix":.string("Scan-"),"suffix":.string(""),"start":.int(1)])]
            }
            let ready = try c.result(preview)
            #expect(ready["items"]?.list.map { $0["status"] } == [.string("ready"),.string("ready")])
            #expect(ready["items"]?.list.compactMap { $0["name"]?.text } == names)
            return [try c.invoke("Propose moves",["items":try #require(ready["proposals"])])]
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath:files.path).sorted() == names)
        for (i, name) in names.enumerated() {
            let original = try Data(contentsOf:pdf.appending(path:"Part\(i+1).pdf"))
            #expect(try Data(contentsOf:files.appending(path:name)) == original)
        }
        try await w.save("pdf",assemble,"Race.pdf",request,source:"A.pdf",attachment:"B.pdf",fault:.replace,params:merge)
        #expect(try Data(contentsOf:pdf.appending(path:"A.pdf")) == Data("changed".utf8))
        try await w.save("pdf",assemble,"Revoked.pdf","Extract page 1 of Merged.pdf.",source:"Merged.pdf",
            fault:.revoke,params:#"{"pages":[{"source":1,"page":1}]}"#)
    }
}
#endif
