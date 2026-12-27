#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

private final class PilotBundle {}

struct NativePilotTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_NATIVE_ARCHIVES"] != nil),
          arguments:["tasks","notes","flashcards","reminders"])
    func nativeCRUDAndEvidence(_ key:String) async throws {
        let folder = try #require(ProcessInfo.processInfo.environment["AIDES_NATIVE_ARCHIVES"])
        let archive = try ComponentArchive.unpack(Data(contentsOf:URL(fileURLWithPath:folder+"/"+key+"-1.0.0.zip")))
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let host = try Host(environment:["AIDES_DATA_DIR":root.appending(path:"workspace").path,"AIDES_MODEL_CACHE_DIR":root.appending(path:"cache").path])
        let service = try await AidesService(host:host)
        let registry = ComponentRegistry(workspace:host.directory)
        let user = PairedDevice(name:"Synthetic"), other = PairedDevice(name:"Other")
        let area = Area(name:"Study",icon:.book,sortOrder:0)
        let (page,connector,doc,widget) = try await service.store.update { state -> (ComponentBinding,ComponentBinding,LibraryDocument,ComponentBinding?) in
            state.app.devices += [user,other]
            state.app.areas.append(area)
            try registry.install(archive,state:&state)
            let id = try #require(state.installed?.keys.first)
            let package = try #require(state.installed?[id])
            let definition = try package.fixtureConnector(key)
            let set = try state.editDataset(.object(["action":.string("createDataset"),"installation":.string(id),
                "area":.id(area.id),"entry":.string(key),"name":.string("Study")]),in:registry).identifier("dataset")
            let collection = try state.editDataset(.object(["action":.string("createCollection"),"area":.id(area.id),"name":.string("Course")]),in:registry).identifier("dataset")
            let bytes = Data("Synthetic optics passage for review.".utf8)
            let doc = LibraryDocument(binding:collection,name:"Course.md",digest:LocalImport.digest(bytes),version:1)
            try LocalImport.makeDirectory(registry.file(doc.id).deletingLastPathComponent())
            try bytes.write(to:registry.file(doc.id))
            state.documents = [doc]
            state.components.datasets[collection]?.documentIDs = [doc.id]
            var slots = [key:CJ.object(["dataset":.id(set),"permissions":.array(["read","manage"].map(CJ.string))])]
            if definition["resources"] != nil {
                slots["documents"] = .object(["dataset":.id(collection),"permissions":.array(["reference","list","read","search"].map(CJ.string))])
            }
            let operations = definition["operations"]?.list.compactMap { $0["id"] } ?? []
            try state.saveBinding(.object(["installation":.string(id),"area":.id(area.id),"kind":.string("connector"),
                "entry":.string(key),"eligible":.bool(true),"slots":.object(slots),"operations":.array(operations)]),registry:registry)
            let connector = try #require(state.bindings?.last)
            func bind(_ kind:String, _ entry:String) throws -> ComponentBinding {
                try state.saveBinding(.object(["installation":.string(id),"area":.id(area.id),"kind":.string(kind),
                    "entry":.string(entry),"connector":.id(connector.id)]),registry:registry)
                return try #require(state.bindings?.last)
            }
            return (try bind("view",key),connector,doc,try ["flashcards","tasks"].contains(key) ? bind("widget","due") : nil)
        }
        let runner = Bundle(for:PilotBundle.self).bundleURL.deletingLastPathComponent().appending(path:"AidesComponentRunner")
        let io = ComponentDelivery(testRunnerURL:runner)
        func call(_ name:String,_ input:CJ = .object([:]),auto:Bool = false,widget:ComponentBinding? = nil,cap:Int = 4) async throws -> CJ {
            let target = widget ?? page
            return try await service.invokePage(.object(["action":.string("invoke"),"area":.id(area.id),"binding":.id(target.id),
                "source":.string(name == "list" ? "rows":name),"version":.int(target.version),"requestID":.id(UUID()),
                "operation":.string(name),"presentationVersion":.int(cap),"readOnly":.bool(auto),"input":input]),device:user.id,delivery:io)
        }
        func approved(_ operation:String, _ input:CJ) async throws -> CJ {
            let pending = try await call(operation,input)
            let id = try #require(pending["approval"]?.uuid)
            return try await service.invokePage(.object(["action":.string("approve"),"area":.id(area.id),"binding":.id(page.id),
                "version":.int(page.version),"approval":.id(id),"allow":.bool(true),"presentationVersion":.int(4)]),device:user.id,delivery:io)
        }
        await #expect(throws:(any Error).self) { try await call("list",auto:true,cap:3) }
        let first = try await call("list",auto:true)
        #expect(first["data"]?["items"]?.list.count == 0)
        var row = ["id":CJ.string("study"),"title":.string("Study optics")]
        switch key {
        case "tasks": row["priority"] = .string("high"); row["due"] = .string("2020-03-08"); row["status"] = .string("open")
        case "notes": row["body"] = .string("First line\nSecond"); row["tags"] = .string("study"); row["source"] = .object(["id":.id(doc.id),"version":.int(doc.version)])
        case "reminders":
            row["date"] = .string("2028-11-04"); row["time"] = .string("15:00"); row["zone"] = .string("America/New_York")
            row["status"] = .string("pending")
        default:
            let hits = try await call("search",.object(["query":.string("optics")]),auto:true)
            let hit = try #require(hits["data"]?["items"]?.list.first)
            let location = try #require(hit["location"])
            var payload = ["document":CJ.id(doc.id),"version":.int(doc.version),"location":location,
                           "question":.string("Which subject?"),"id":.string("study"),"revision":.int(0)]
            let prepared = try await call("prepare",.object(payload))
            row = try #require(prepared["data"]?["records"]?.list.first?.objectValue)
            #expect(row["answer"] == hit["text"] && row["sourceName"] == .string("Course.md"))
            payload["version"] = .int(99)
            let wrong = CJ.object(payload)
            await #expect(throws:(any Error).self) { try await call("prepare",wrong) }
        }
        let create = CJ.object(["revision":.int(0),"records":.array([.object(row)])])
        await #expect(throws:(any Error).self) { try await call("save",create,auto:true) }
        let result = try await approved("save",create)
        #expect(result["data"]?["changed"] == .int(1))
        let rows = try await call("list",auto:true)
        #expect(rows["data"]?["items"]?.list.first?["id"] == .string("study"))
        let offer = try #require(rows["recordOffers"]?.list.first)
        let token = try offer.identifier("token")
        #expect(offer["preview"]?.text.contains(doc.id.uuidString) == false)
        if let widget {
            let due = try await call("due",auto:true,widget:widget)
            #expect(due["data"]?["items"]?.list.count == 1)
        }
        let state = await service.store.snapshot()
        let scope = ResolvedScope(workspaceID:try #require(state.workspaceID),areaID:area.id,projectID:nil,chatID:UUID(),revision:0)
        var choice = TurnSelection(revision:0)
        choice.record = token
        func request(_ device:UUID) -> ContextRequest {
            ContextRequest(scope:scope,deviceID:device,taskID:UUID(),origin:UUID(),modelID:UUID(),
                           connectionID:nil,credentialRevision:nil,preferenceRevision:0,cutoff:0,selection:choice)
        }
        let vault = RecordEvidence.shared
        #expect(throws:(any Error).self) { try vault.read(request(other.id),state:state,local:true,claim:true) }
        #expect(throws:(any Error).self) { try vault.read(request(user.id),state:state,local:false,claim:true) }
        choice.approveRecord = true
        let turn = request(user.id)
        let proof = try #require(try vault.read(turn,state:state,local:false,claim:true))
        #expect(proof.text == offer["preview"]?.text)
        #expect(throws:(any Error).self) { try vault.read(request(user.id),state:state,local:false,claim:true) }
        #expect(throws:(any Error).self) { try vault.read(turn,state:state,local:false,now:.now.addingTimeInterval(601)) }
        var revoked = state
        revoked.detach([connector.id])
        #expect(throws:(any Error).self) { try vault.read(turn,state:revoked,local:false) }
        row["version"] = .int(1)
        if key == "flashcards" {
            let graded = try await call("grade",.object(["id":.string("study"),"version":.int(1),"grade":.string("easy")]))
            row = try #require(graded["data"]?["records"]?.list.first?.objectValue)
            #expect(row["interval"] == .int(3))
        } else if key == "notes" { row["body"] = .string("Revised") }
        else { row["status"] = .string("done") }
        let edit = CJ.object(["revision":.int(1),"records":.array([.object(row)])])
        _ = try await approved("save",edit)
        let after = await service.store.snapshot()
        #expect(throws:(any Error).self) { try vault.read(turn,state:after,local:false) }
        await #expect(throws:(any Error).self) { try await approved("save",edit) }
        if let widget {
            let due = try await call("due",auto:true,widget:widget)
            #expect(due["data"]?["items"]?.list.count == 0)
        }
        if key == "flashcards" {
            var clock = after
            try clock.editAutomation(.object(["action":.string("automate"),"binding":.id(connector.id),
                "name":.string("Review"),"operation":.string("list"),"notice":.string("due"),
                "target":.id(user.id),"time":.string("08:15"),"trigger":.string("record"),
                "timeZone":.string("Australia/Melbourne"),"budget":.int(8),"input":.object([:])]),device:user.id)
            let rule = try #require(clock.components.rules.keys.first)
            let day = try #require(row["nextDate"]?.text)
            let due = try #require(NoticePlan.date(day:day,time:"08:15",zone:"Australia/Melbourne"))
            let poll = CJ.object(["action":.string("notices"),"workspace":.id(scope.workspaceID)])
            try clock.advanceNotices(rule,now:due-1)
            #expect(try clock.notices(poll,device:user.id,now:due-1)["items"]?.list.isEmpty == true)
            try clock.advanceNotices(rule,now:due)
            #expect(try clock.notices(poll,device:user.id,now:due)["items"]?.list.count == 1)
            try clock.editAutomation(.object(["action":.string("pauseRule"),"rule":.id(rule),"enabled":.bool(false)]),device:user.id)
            #expect(try clock.notices(poll,device:user.id,now:due)["active"]?.list.isEmpty == true)
        }
        var revision = 2
        if key == "tasks" || key == "reminders" {
            let transitions = key == "tasks" ? ["open"] : ["pending","cancelled"]
            for status in transitions {
                row["version"] = .int(revision)
                row["status"] = .string(status)
                if key == "reminders" {
                    row["date"] = .string("2028-11-07")
                    row["time"] = .string("17:30")
                    row["zone"] = .string("Asia/Shanghai")
                }
                _ = try await approved("save",.object(["revision":.int(revision),"records":.array([.object(row)])]))
                revision += 1
                let current = try await call("list",auto:true)
                let item = try #require(current["data"]?["items"]?.list.first)
                #expect(item["status"] == .string(status) && item["version"] == .int(revision))
                if let widget {
                    let due = try await call("due",auto:true,widget:widget)
                    #expect(due["data"]?["items"]?.list.count == 1)
                } else {
                    #expect(item["zone"] == row["zone"] && item["time"] == row["time"] && item["date"] == row["date"])
                }
            }
        }
        _ = try await approved("delete",.object(["revision":.int(revision),"version":.int(revision),"id":.string("study")]))
        let deleted = try await call("list",auto:true)
        #expect(deleted["data"]?["items"]?.list.count == 0)
    }
}
#endif
