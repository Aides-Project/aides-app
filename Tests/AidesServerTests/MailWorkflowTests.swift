#if DEBUG
import AidesCore
import AidesExecution
import CoreText
import Foundation
import PDFKit
import Testing
@testable import AidesServer

/// Opt in with a flat directory of actual, verified component archives.
/// The only network peer is the read-only loopback JMAP fixture.
struct MailWorkflowTests {
    static let packs = ProcessInfo.processInfo.environment["AIDES_I5_MAIL_PACKS"]

    func archive(_ name: String) throws -> LocalImport {
        let root = URL(filePath:try #require(Self.packs))
        let files = try FileManager.default.contentsOfDirectory(at:root,includingPropertiesForKeys:nil)
        let matches = files.filter { $0.lastPathComponent.hasPrefix(name+"-") && $0.pathExtension == "zip" }
        try #require(matches.count == 1)
        let file = matches[0]
        let data = try Data(contentsOf:file)
        let sum = try String(contentsOf:file.appendingPathExtension("sha256"),encoding:.utf8)
        try #require(sum.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) == LocalImport.digest(data))
        return try ComponentArchive.unpack(data)
    }

    private func invoice() throws -> Data {
        let bytes = NSMutableData()
        var box = CGRect(x:0,y:0,width:510,height:150)
        let consumer = try #require(CGDataConsumer(data:bytes))
        let pdf = try #require(CGContext(consumer:consumer,mediaBox:&box,nil))
        pdf.beginPDFPage(nil)
        pdf.textPosition = CGPoint(x:15,y:80)
        let text = "Cobalt invoice 87 - review 2040-02-29 at 15:00 UTC - expense 42.30"
        CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string:text)),pdf)
        pdf.endPDFPage()
        pdf.closePDF()
        return bytes as Data
    }

    @Test(.enabled(if:packs != nil),arguments:[true,false])
    func selectOnePDF(rejectCalendar:Bool) async throws {
        let mail = FastmailTests()
        try await mail.loopback { peer in
            let pdf = try invoice()
            try pdf.write(to:peer.root.appending(path:"invoice.pdf"))
            try peer.scenario("compose-pdf")
            try await OAuthCoordinator.$current.withValue(OAuthCoordinator(transport:peer.transport)) {
                try await mail.exercise(peer,incoming:true,selectedMail:archive("email")) { inbox in
                    var agent = try await MailPlan(inbox)
                    try await agent.find()
                    let file = try await save(inbox,root:peer.root,expected:pdf)
                    let log = peer.root.appending(path:"calls")
                    let calls = try String(contentsOf:log,encoding:.utf8)
                    try #require(calls.contains("Email/get"))
                    #expect(Set(calls.split(separator:"\n")).isSubset(of:["GET","Email/query","Email/get","Mailbox/get"]))
                    let copy = try await importCopy(file,inbox:inbox)
                    #expect(copy.digest == LocalImport.digest(pdf))
                    try await agent.readSelection(copy)
                    let tasks = try await agent.install("tasks",archive:archive("tasks"),title:"Create or update tasks")
                    let calendar = try await agent.install("calendar",archive:archive("calendar"),title:"Schedule or move a meeting")
                    let finance = try await agent.install("finance",archive:archive("finance"),title:"Save reviewed records")
                    try await agent.propose(copy,tasks:tasks,calendar:calendar,finance:finance,rejectCalendar:rejectCalendar)
                    #expect(try String(contentsOf:log,encoding:.utf8) == calls)
                }
            }
        }
    }

    private func save(_ box:FastmailTests.Inbox, root:URL, expected:Data) async throws -> URL {
        let page = box.page
        func call(_ operation:String, _ input:[String:CJ] = [:], id:UUID = UUID(), allow:Bool = true) async throws -> CJ {
            try await box.service.invokePage(.object([
                "action":.string(operation == "approve" ? "approve":"invoke"),"approval":.id(id),"allow":.bool(allow),
                "hostCapabilities":HostCapability.advertisement,"binding":.id(page.id),"version":.int(page.version),
                "area":.id(page.area),"operation":.string(operation),"presentationVersion":.int(4),
                "requestID":.id(id),"readOnly":.bool(["inbox","filelist"].contains(operation)),"input":.object(input)
            ]),device:box.device,delivery:box.delivery)
        }
        let item = try #require(try await call("inbox")["data"]?["items"]?.list.first)
        try #require(item["subject"] == .string("Agenda"))
        let message = ["id":try #require(item["id"]),"version":try #require(item["version"])]
        let list = try await call("attachments",message)
        try #require(list["status"] == .string("waiting"))
        let attachments = try await call("approve",id:list.identifier("approval"))
        let rows = try #require(attachments["data"]?["items"]?.list)
        #expect(rows.count == 2)
        let selected = try #require(rows.first { $0["name"] == .string("invoice.pdf") })
        let digest = LocalImport.digest(expected)
        try #require(selected["digest"] == .string(digest))
        var input = message
        input["attachment"] = .string(try selected.field("attachment"))
        let target = try await call("filelist",["resource":.string("attachments")])
        input["directory"] = try #require(target["data"]?["directory"])
        input["resource"] = .string("attachments")
        let output = root.appending(path:"downloads/invoice.pdf")
        let deny = try await call("attachmentsave",input)
        let review = try deny.field("summary")
        #expect(review.contains("invoice.pdf") && review.contains(digest) && review.contains("downloads"))
        let denied = try await call("approve",id:deny.identifier("approval"),allow:false)
        #expect(denied["status"] == .string("denied"))
        #expect(!FileManager.default.fileExists(atPath:output.path))
        let retry = try await call("attachmentsave",input)
        try #require(retry["status"] == .string("waiting"))
        #expect(retry["approval"] != deny["approval"])
        let result = try await call("approve",id:retry.identifier("approval"))
        let journal = try #require(result["data"])
        let receipt = await box.service.store.snapshot().components.receipts[try journal.identifier("receipt")]
        #expect(receipt?["fileJournal"]?["items"] == journal["items"])
        #expect(journal["items"]?.list.first?["status"] == .string("ok"))
        #expect(journal["items"]?.list.first?["digest"] == .string(digest))
        await #expect(throws:(any Error).self) { try await call("attachmentsave",input) }
        #expect(try FileManager.default.contentsOfDirectory(atPath:output.deletingLastPathComponent().path) == ["invoice.pdf"])
        try #require(try Data(contentsOf:output) == expected)
        #expect(await box.service.store.snapshot().documents?.isEmpty != false)
        return output
    }

    private func importCopy(_ file:URL, inbox:FastmailTests.Inbox) async throws -> LibraryDocument {
        let store = inbox.service.store
        let registry = ComponentRegistry(workspace:inbox.service.host.directory)
        let gateway = OperationGateway(registry:registry)
        let area = inbox.page.area
        try await inbox.service.installFixtureArchive(archive("library"), as: inbox.device)
        let (collection,view) = try await store.update { state in
            let package = try #require(state.installed?.values.first { $0.manifest.id == "library" })
            try registry.verifyContents(package)
            let key = package.storageKey
            state.components.areaMembers?[area]?.append(key)
            let docs = try state.editDataset(.object(["action":.string("createCollection"),"area":.id(area),
                "name":.string("Invoices")]),in:registry).identifier("dataset")
            let access = CJ.object(["dataset":.id(docs),"permissions":.array(["list","search","read","reference"].map(CJ.string))])
            try state.saveBinding(.object(["installation":.string(key),"area":.id(area),"entry":.string("documents"),
                "kind":.string("connector"),"manual":.bool(true),"slots":.object(["documents":access]),
                "operations":.array([.string("list"),.string("search")])]),registry:registry)
            let connector = try #require(state.bindings?.last)
            try state.saveBinding(.object(["installation":.string(key),"area":.id(area),"entry":.string("library"),
                "kind":.string("view"),"connector":.id(connector.id)]),registry:registry)
            return (docs,try #require(state.bindings?.last))
        }
        // Repeat the explicit single-file selection in ComponentDataSettings.
        // Never pass a mail ticket, directory grant or filesystem path to Library.
        let bytes = try LocalImport.read(file,limit:2097152)
        let batch = LocalImport(source:LocalImport.digest(bytes),files:[file.lastPathComponent:bytes])
        let token = UUID()
        try batch.stage(in:registry.workspace,id:token)
        let edit = ComponentEdit(await store.snapshot().contextRevision ?? 0,.importCopies(collection,token))
        let removed = try await store.update { state in
            try gateway.apply(edit,device:inbox.device,state:&state)
        }
        #expect(removed.isEmpty)
        await #expect(throws:(any Error).self) {
            try await store.update { state in try gateway.apply(edit,device:inbox.device,state:&state) }
        }
        let state = await store.snapshot()
        let copy = try #require(state.documents?.first)
        #expect(state.components.datasets[collection]?.documentIDs == [copy.id])
        #expect(copy.binding == collection && copy.name == "invoice.pdf")
        #expect(try Data(contentsOf:registry.file(copy.id)) == bytes)
        try FileManager.default.moveItem(at:file,to:file.deletingLastPathComponent().appending(path:"moved.pdf"))
        let result = try await inbox.service.invokePage(.object(["action":.string("invoke"),"area":.id(area),
            "binding":.id(view.id),"version":.int(view.version),"requestID":.id(UUID()),"operation":.string("search"),
            "hostCapabilities": HostCapability.advertisement,
            "source":.string("search"),"presentationVersion":.int(4),"readOnly":.bool(false),
            "input":.object(["query":.string("Cobalt")])]),device:inbox.device,delivery:inbox.delivery)
        let passage = try #require(result["data"]?["items"]?.list.first)
        #expect(passage["id"] == .id(copy.id) && passage["version"] == .int(copy.version))
        #expect(passage["location"]?.text.hasPrefix("p. 1 ") == true && passage["text"]?.text.contains("42.30") == true)
        return copy
    }
}
#endif
