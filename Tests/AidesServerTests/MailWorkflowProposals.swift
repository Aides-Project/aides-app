#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

extension MailPlan {
    struct Destination {
        let connector:ComponentBinding
        let view:ComponentBinding
        let dataset:UUID
        let title:String
        let operation:String
    }

    func install(_ name:String, archive:LocalImport, title:String) async throws -> Destination {
        let area = box.source.area
        try await service.installFixtureArchive(archive, as: box.device)
        return try await store.update { state in
            let package = try #require(state.installed?.values.first { $0.manifest.id == name })
            try registry.verifyContents(package)
            let key = package.storageKey
            state.components.areaMembers?[area]?.append(key)
            let local = name == "finance" ? "ledger" : name
            let entry = try #require(package.manifest.connectors?.first { $0.id == local }?.id)
            let dataset = try state.editDataset(.object(["action":.string("createDataset"),"area":.id(area),
                "name":.string(name),"installation":.string(key),"entry":.string(entry)]),in:registry).identifier("dataset")
            let access = CJ.object(["dataset":.id(dataset),"permissions":.array([.string("read"),.string("manage")])])
            let write = name == "tasks" ? "save" : "commit"
            let operations = ["list",write] + (name == "calendar" ? ["schedule"] : [])
            try state.saveBinding(.object(["installation":.string(key),"area":.id(area),"entry":.string(entry),
                "kind":.string("connector"),"manual":.bool(true),"slots":.object([entry:access]),"timeZone":.string("UTC"),
                "operations":.array(operations.map(CJ.string))]),registry:registry)
            let connector = try #require(state.bindings?.last)
            try state.saveBinding(.object(["installation":.string(key),"area":.id(area),"entry":.string(entry),
                "kind":.string("view"),"connector":.id(connector.id)]),registry:registry)
            return Destination(connector:connector,view:try #require(state.bindings?.last),
                               dataset:dataset,title:title,operation:write)
        }
    }

    func read(_ target:Destination) async throws -> CJ {
        let view = target.view
        let response = try await service.invokePage(.object(["action":.string("invoke"),"area":.id(view.area),
            "binding":.id(view.id),"version":.int(view.version),"requestID":.id(UUID()),"operation":.string("list"),
            "hostCapabilities": HostCapability.advertisement,
            "source":.string("rows"),"presentationVersion":.int(4),"readOnly":.bool(true),"input":.object([:])]),
            device:box.device,delivery:delivery)
        return try #require(response["data"])
    }

    // A deterministic stand-in for extraction. Build the proposals from the
    // selected PDF excerpt seen by the planner, never the original file.
    private func proposal(_ operation:String, prompt:String, revision:CJ) throws -> CJ {
        let match = try #require(prompt.firstMatch(of:/(Cobalt invoice ([0-9]+)) - review ([0-9-]+) at ([0-9:]+) UTC - expense ([0-9.]+)/))
        let (_,label,number,date,time,amount) = match.output
        let title = CJ.string("Review "+String(label))
        let day = CJ.string(String(date))
        let row: CJ
        switch operation {
        case "calendar":
            return .object(["date":day,"time":.string(String(time)),"timeZone":.string("UTC"),"title":title])
        case "tasks":
            row = .object(["id":.string("task-"+String(number)),"title":title,"due":day,
                           "priority":.string("normal"),"status":.string("open")])
        case "ledger":
            row = .object(["id":.string("expense-"+String(number)),"description":.string(String(label)),
                           "date":day,"amount":.string("-"+String(amount)),"category":.string("office")])
        default: throw ComponentAdapterError.denied
        }
        return .object(["revision":revision,"records":.array([row])])
    }

    mutating func propose(_ copy:LibraryDocument, tasks:Destination, calendar:Destination, finance:Destination,
                          rejectCalendar:Bool) async throws {
        let targets = [tasks,calendar,finance]
        let ledgerRevision = try #require(try await read(finance)["revision"])
        let text = "Review the selected invoice. Propose the task, calendar meeting in UTC and expense one at a time."
        var claim = try await begin(text,bindings:targets.map(\.connector.id),document:copy)
        let task = claim.run.id
        var approved = [OperationDecision]()
        var denied: OperationDecision?
        for (index,target) in targets.enumerated() {
            var turn = try await session(claim)
            let prompt = try await lookup(claim,turn:&turn)
            #expect(Set(turn.catalog.operations.map(\.binding.id)) == Set(targets.map(\.connector.id)))
            #expect(!prompt.contains("a@example.net"))
            for previous in approved {
                let stamp = String(previous.id.uuidString.prefix(8))
                #expect(prompt.contains("Verified receipt " + stamp))
            }
            let revision = try #require(try await read(target)["revision"])
            let input = try proposal(target.connector.entry,prompt:prompt,revision:revision)
            let command = try command(prompt,title:target.title,input:input)
            await #expect(throws:ApprovalWait.self) { try await turn.evaluate(command,latest:latest) }
            // Reopen from disk while a separate component waits for review.
            // No second write may be authorized by the previous component.
            if index == 1 { service = try await AidesService(host:service.host) }
            if let old = approved.last {
                await #expect(throws:(any Error).self) { try await service.decide(task,input:old,device:box.device) }
            }
            let vote = try await review(claim,operation:target.operation,dataset:target.dataset,allow:index < (rejectCalendar ? 1 : 2))
            let pending = await latest().components.receipts[vote.id]
            #expect(pending?["binding"] == .id(target.connector.id))
            #expect(try await read(target)["items"]?.list.isEmpty == true)
            try await decide(claim,vote:vote)
            if vote.approve {
                approved.append(vote)
                claim = try #require(try await store.claimQueuedReply())
                #expect(claim.run.id == task)
                // Simulate repeated restoration after the first commit. Only the
                // matching waiting row is executable, earlier receipts are evidence.
                _ = try await session(claim)
                #expect(try await read(target)["items"]?.list.count == 1)
                #expect(await latest().components.receipts[vote.id]?["evidence"]?["changed"] == .int(1))
            } else {
                denied = vote
                break
            }
        }
        let rejection = try #require(denied)
        service = try await AidesService(host:service.host)
        let snapshot = await latest()
        #expect(snapshot.runs.first { $0.id == task }?.status == .cancelled)
        #expect(snapshot.consumedLookups(for:task) == approved.count + 1)
        #expect(snapshot.agentReceipts(task).count == approved.count + 1)
        for vote in approved {
            #expect(snapshot.components.receipts[vote.id]?["status"] == .string("ok"))
        }
        #expect(snapshot.components.receipts[rejection.id]?["status"] == .string("denied"))
        let forged = OperationDecision(id:rejection.id,fingerprint:rejection.fingerprint,sequence:rejection.sequence,approve:true)
        await #expect(throws:(any Error).self) { try await service.decide(task,input:forged,device:box.device) }
        #expect(try await store.claimQueuedReply() == nil)
        let finalTasks = try await read(tasks)
        let events = try await read(calendar)
        let costs = try await read(finance)
        #expect(finalTasks["items"]?.list.count == 1 && finalTasks["revision"] == .int(1))
        #expect(finalTasks["items"]?.list.first?["due"] == .string("2040-02-29"))
        if rejectCalendar {
            #expect(events["items"]?.list.isEmpty == true && events["revision"] == .int(0))
            #expect(!snapshot.agentReceipts(task).contains { $0.1["binding"] == .id(finance.connector.id) })
            try await requestOnlyFinance(copy,finance:finance,previous:rejection)
            #expect(try await read(tasks) == finalTasks)
            #expect(try await read(calendar) == events)
        } else {
            #expect(events["items"]?.list.count == 1 && events["revision"] == .int(1))
            let event = try #require(events["items"]?.list.first)
            #expect(event["date"] == .string("2040-02-29") && event["time"] == .string("15:00"))
            #expect(event["timeZone"] == .string("UTC") && event["title"] == .string("Review Cobalt invoice 87"))
        }
        #expect(costs["items"]?.list.isEmpty == true && costs["revision"] == ledgerRevision)
        #expect(snapshot.components.datasets[copy.binding]?.documentIDs == [copy.id])
        #expect(try LocalImport.digest(Data(contentsOf:registry.file(copy.id))) == copy.digest)
    }

    private func requestOnlyFinance(_ copy:LibraryDocument, finance:Destination, previous:OperationDecision) async throws {
        let claim = try await begin("Review only the expense from the selected invoice.",
                                    bindings:[finance.connector.id],document:copy)
        var turn = try await session(claim)
        let prompt = try await lookup(claim,turn:&turn)
        try #require(Set(turn.catalog.operations.map(\.binding.id)) == [finance.connector.id])
        let revision = try #require(try await read(finance)["revision"])
        let input = try proposal(finance.connector.entry,prompt:prompt,revision:revision)
        let invocation = try command(prompt,title:finance.title,input:input)
        await #expect(throws:ApprovalWait.self) { try await turn.evaluate(invocation,latest:latest) }
        let vote = try await review(claim,operation:finance.operation,dataset:finance.dataset,allow:true)
        #expect(vote.id != previous.id)
        await #expect(throws:(any Error).self) { try await service.decide(claim.run.id,input:previous,device:box.device) }
        #expect(try await read(finance)["items"]?.list.isEmpty == true)
        try await decide(claim,vote:vote)
        let resumed = try #require(try await store.claimQueuedReply())
        var recorded = try await session(resumed)
        let answer = try await finish(resumed,turn:&recorded)
        #expect(answer.contains("changed"))
        let rows = try #require(try await read(finance)["items"]?.list)
        #expect(rows.count == 1 && rows.first?["amount"] == .string("-42.30"))
    }
}
#endif
