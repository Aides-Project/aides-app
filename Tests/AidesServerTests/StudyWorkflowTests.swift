#if DEBUG
import AidesCore
import AidesExecution
import CoreText
import Foundation
import PDFKit
import Testing
@testable import AidesServer

private final class StudyBundle {}

/// A deterministic plan drives real component operations, authorization checks,
/// PDF indexing, QuickJS and receipts. No personal credentials or inference.
struct StudyWorkflowTests {
    private func course() throws -> Data {
        let output = NSMutableData()
        var box = CGRect(x:0,y:0,width:420,height:280)
        let consumer = try #require(CGDataConsumer(data:output))
        let pdf = try #require(CGContext(consumer:consumer,mediaBox:&box,nil))
        for text in ["Other page. PRIVATE-SECTION", "Refraction changes the direction of light."] {
            pdf.beginPDFPage(nil)
            pdf.textPosition = CGPoint(x:20,y:150)
            CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string:text)),pdf)
            pdf.endPDFPage()
        }
        pdf.closePDF()
        return output as Data
    }

    @Test(.enabled(if:ProcessInfo.processInfo.environment["AIDES_NATIVE_ARCHIVES"] != nil),arguments:[true,false])
    func courseToPlan(_ allowReminder:Bool) async throws {
        let root = URL(fileURLWithPath:try #require(ProcessInfo.processInfo.environment["AIDES_NATIVE_ARCHIVES"]))
        let names = ["library","flashcards","calendar","tasks","reminders"]
        let files = try FileManager.default.contentsOfDirectory(at:root,includingPropertiesForKeys:nil)
        let archives = try names.map { name -> LocalImport in
            let file = try #require(files.first(where:{ $0.lastPathComponent.hasPrefix(name+"-") && $0.pathExtension == "zip" }))
            return try ComponentArchive.unpack(Data(contentsOf:file))
        }
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let area = try #require(f.chat.areaID)
        let chat = Chat(title:"Study",role:.task,areaID:area)
        let service = f.service, store = service.store
        let registry = ComponentRegistry(workspace:service.host.directory)
        let gateway = OperationGateway(registry:registry)
        for archive in archives { try await service.installFixtureArchive(archive, as: f.owner) }
        let token = UUID()
        try LocalImport(source:"study",files:["Course.pdf":try course()]).stage(in:service.host.directory,id:token)
        let (connectors,pages) = try await store.update { state -> ([String:ComponentBinding],[String:ComponentBinding]) in
            state.app.chats.append(chat)
            state.contextRevision = state.contextRevision ?? 0
            let docs = try state.editDataset(.object(["action":.string("createCollection"),"area":.id(area),
                "name":.string("Course")]),in:registry).identifier("dataset")
            _ = try gateway.apply(.init(state.contextRevision ?? 0,.importCopies(docs,token)),device:f.owner,state:&state)
            var bindings = [String:ComponentBinding](), views = [String:ComponentBinding]()
            for name in names {
                let package = try #require(state.installed?.values.first(where:{ $0.manifest.id == name }))
                let key = package.storageKey
                let local = name == "library" ? "documents" : name
                let entry = try #require(package.manifest.connectors?.first { $0.id == local })
                let body = try #require(package.definitions?[entry.entry])
                var slots = [String:CJ]()
                for shape in body["datasets"]?.list ?? [] {
                    let slot = try shape.field("id")
                    let dataset = try state.editDataset(.object(["action":.string("createDataset"),"area":.id(area),
                        "name":.string(slot),"schema":.string(slot),"installation":.string(key),"entry":.string(entry.id)]),in:registry).identifier("dataset")
                    slots[slot] = .object(["dataset":.id(dataset),"permissions":.array(["read","manage"].map(CJ.string))])
                }
                if ["library","flashcards"].contains(name) {
                    slots["documents"] = .object(["dataset":.id(docs),"permissions":.array(["list","read","search","reference"].map(CJ.string))])
                }
                let operations = body["operations"]?.list.compactMap { $0["id"] } ?? []
                try state.saveBinding(.object(["installation":.string(key),"area":.id(area),"entry":.string(entry.id),
                    "kind":.string("connector"),"slots":.object(slots),"operations":.array(operations)]),registry:registry)
                let connector = try #require(state.bindings?.last)
                bindings[name] = connector
                try state.saveBinding(.object(["installation":.string(key),"area":.id(area),"entry":.string(name),
                    "kind":.string("view"),"connector":.id(connector.id)]),registry:registry)
                views[name] = state.bindings?.last
            }
            state.components.areaMembers = [area:bindings.values.map(\.component)]
            let reminders = try #require(bindings["reminders"])
            try state.editAutomation(.object(["action":.string("automate"),"binding":.id(reminders.id),
                "name":.string("Study reminders"),"operation":.string("list"),"notice":.string("due"),
                "target":.id(f.owner),"time":.string("09:00"),"trigger":.string("record"),
                "timeZone":.string("Asia/Shanghai"),"budget":.int(8),"input":.object([:])]),device:f.owner)
            return (bindings,views)
        }
        let runner = Bundle(for:StudyBundle.self).bundleURL.deletingLastPathComponent().appending(path:"AidesComponentRunner")
        let io = ComponentDelivery(testRunnerURL:runner)
        func page(_ name:String,_ op:String,_ input:CJ,read:Bool = true) async throws -> CJ {
            let page = try #require(pages[name])
            return try await service.invokePage(.object(["action":.string("invoke"),"area":.id(area),"binding":.id(page.id),
                "version":.int(page.version),"requestID":.id(UUID()),"operation":.string(op),
                "hostCapabilities": HostCapability.advertisement,
                "source":.string(op == "list" ? "rows":op),"presentationVersion":.int(4),
                "readOnly":.bool(read),"input":input]),device:f.owner,delivery:io)
        }
        let query = CJ.object(["query":.string("Refraction")])
        let found = try await page("library","search",query,read:false)
        let match = try #require(found["data"]?["items"]?.list.first)
        #expect(match["location"]?.text.hasPrefix("p. 2 ") == true)
        let library = try #require(connectors["library"])
        try await store.update { $0.uninstallComponent(library.component) }
        await #expect(throws:(any Error).self) { try await page("library","search",query,read:false) }
        let independent = try await page("flashcards","search",query)
        #expect(independent["data"]?["items"]?.list.first == match)
        let draft = try await page("flashcards","prepare",.object(["id":.string("optics"),"revision":.int(0),
            "question":.string("What is refraction?"),"document":try #require(match["id"]),
            "version":try #require(match["version"]),"location":try #require(match["location"])]),read:false)
        let review = try await page("flashcards","save",try #require(draft["data"]),read:false)
        let cards = try #require(pages["flashcards"])
        let accepted = try await service.invokePage(.object(["action":.string("approve"),"area":.id(area),"binding":.id(cards.id),
            "hostCapabilities": HostCapability.advertisement,
            "version":.int(cards.version),"approval":try #require(review["approval"]),"allow":.bool(true),"presentationVersion":.int(4)]),
            device:f.owner,delivery:io)
        #expect(accepted["data"]?["changed"] == .int(1))
        let rows = try await page("flashcards","list",.object([:]))
        let record = try #require(rows["recordOffers"]?.list.first?["token"]?.uuid)
        var selection = TurnSelection(revision:await store.snapshot().contextRevision ?? 0)
        selection.modelID = f.model.id
        selection.lookup = true
        selection.record = record
        selection.approved = ["tasks","calendar","reminders"].compactMap { connectors[$0]?.id }
        let input = NewMessage(text:"查日历空闲时间，为这张卡片安排复习任务和提醒。",modelID:f.model.id,approveCloud:false,
            cloudPreferenceRevision:nil,computerObservation:nil,attachments:nil,toolkitResourceID:nil,toolkitMailAccountID:nil,selection:selection)
        _ = try await service.message(in:chat.id,input:input,deviceID:f.owner)
        let claim = try #require(try await store.claimQueuedReply())
        let task = claim.run.id
        func session() async throws -> TurnSession {
            let state = await store.snapshot()
            let request = try #require(state.context.requests[task])
            let work = try #require(state.runs.first(where:{ $0.id == task }))
            let context = try ChatContextPreparation.prepare(work:work,model:f.model,snapshot:state)
            return try await TurnSession(request,latest:{ await store.snapshot() },work:work,model:f.model,
                registry:registry,base:context,componentStore:store,componentHost:service.host,delivery:io)
        }
        var turn = try await session()
        let plan = try turn.plan(.reply,model:f.model)
        let prompt = try plan.input.reviewableText()
        #expect(prompt.contains("Refraction changes") && !prompt.contains("PRIVATE-SECTION"))
        try plan.dependencies.validate(turn.request,state:await store.snapshot(),registry:registry)
        let day = CJ.string("2040-02-29")
        let calendar = try #require(connectors["calendar"])
        let free = try await gateway.invokeAgent(store:store,request:turn.request,binding:calendar,operation:"list",
            input:.object(["filter":.object(["date":day])]),host:service.host,delivery:io)
        try #require(free["items"]?.list.isEmpty == true)
        for name in ["tasks","reminders"] {
            let binding = try #require(connectors[name])
            let row:CJ = name == "tasks" ?
                .object(["id":.string("study"),"title":.string("Review refraction"),"priority":.string("high"),"status":.string("open"),"due":day]) :
                .object(["id":.string("notice"),"title":.string("Review refraction"),"date":day,"time":.string("15:00"),"zone":.string("UTC"),"status":.string("pending")])
            let args = CJ.object(["revision":.int(0),"records":.array([row])])
            let pin = turn.request
            await #expect(throws:ApprovalWait.self) {
                try await gateway.invokeAgent(store:store,request:pin,binding:binding,operation:"save",input:args,
                                              host:service.host,delivery:io,requestKey:try TaskBasis.fingerprint(args))
            }
            let detail = try await service.operationDetails(task,device:f.owner)
            let decision = try #require(detail.componentReview)
            let allow = name == "tasks" || allowReminder
            let vote = OperationDecision(id:try decision.identifier("operationID"),fingerprint:try decision.field("digest"),
                                         sequence:try #require(detail.sequence),approve:allow)
            _ = try await service.decide(task,input:vote,device:f.owner)
            if allow {
                _ = try #require(try await store.claimQueuedReply())
                turn = try await session()
                try await turn.continueActions(latest:{ await store.snapshot() })
            }
            let actual = try await page(name,"list",.object([:]))
            #expect(actual["data"]?["items"]?.list.count == (allow ? 1:0))
        }
        let final = try await page("tasks","list",.object([:]))
        #expect(final["data"]?["items"]?.list.first?["title"] == .string("Review refraction"))
        // Advance an isolated copy of the service clock. The record's UTC time
        // must override the default time and zone of the notification rule.
        var notices = await store.snapshot()
        let rule = try #require(notices.components.rules.keys.first)
        let workspace = try #require(notices.workspaceID)
        let due = try #require(NoticePlan.date(day:day.text,time:"15:00",zone:"UTC"))
        let poll = CJ.object(["action":.string("notices"),"workspace":.id(workspace)])
        try notices.advanceNotices(rule,now:due-1)
        #expect(try notices.notices(poll,device:f.owner,now:due-1)["items"]?.list.isEmpty == true)
        try notices.advanceNotices(rule,now:due)
        #expect(try notices.notices(poll,device:f.peer,now:due)["items"]?.list.isEmpty == true)
        let items = try #require(try notices.notices(poll,device:f.owner,now:due)["items"]?.list)
        #expect(items.count == (allowReminder ? 1 : 0))
        if allowReminder {
            let event = try #require(items.first?["event"])
            let target = try notices.notices(.object(["action":.string("openNotice"),"event":event,
                "workspace":.id(workspace)]),device:f.owner,now:due)
            #expect(target["view"]?.uuid == pages["reminders"]?.id && target["record"] == .string("notice"))
            #expect(try notices.notices(poll,device:f.owner,now:due)["items"]?.list.isEmpty == true)
        }
    }
}
#endif
