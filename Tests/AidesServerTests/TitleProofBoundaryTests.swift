#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing
import struct Vapor.Abort

@Suite(.serialized, .enabled(if: RealComponentFixture.enabled))
struct TitleProofBoundaryTests {
    private static let question = "What is the current status of the task titled Kite?"

    private static func insert(_ table: RealComponentFixture.Enabled, fixture: RealComponentFixture,
                               fields: [String:String]) async throws {
        try await fixture.service.store.update { state in
            let package = try #require(state.installed?[table.key])
            let binding = try #require(state.bindings?.first { $0.id == table.connector })
            let operations = try #require(package.definition(binding)?["operations"]?.list)
            let save = try #require(operations.first { $0["id"] == .string("save") })
            var dataset = try #require(state.components.datasets[table.dataset])
            var row = try #require(table.package.records[1].objectValue)
            for (key,value) in fields { row[key] = .string(value) }
            let input = CJ.object(["records":.array([.object(row)]), "revision":.int(dataset.revision)])
            try ComponentSchema.check(input,try #require(save["input"]))
            _ = try dataset.perform(try #require(save["execution"]),input:input,
                effects:Set(save["effects"]?.strings ?? []),installation:try #require(package.installation))
            try dataset.validate()
            state.components.datasets[table.dataset] = dataset
            state.revise()
        }
    }

    @Test func aFieldIsNotAnEditableRecordCommand() async throws {
        try await RealComponentFixture.isolated(syntheticSubscription:true) { f in
            let (claim,sources,_) = try await SubagentFixture.submit(Self.question,fixture:f,solo:true)
            let store = f.service.store
            let latest: @Sendable () async -> ServerState = { await store.snapshot() }
            let state = await latest()
            let model = try #require(state.replyProfile(for:claim.run))
            let request = try #require(state.context.requests[claim.run.id])
            let base = try ChatContextPreparation.prepare(work:claim.run,model:model,snapshot:state)
            func open(_ recovering: Bool) async throws -> TurnSession {
                try await TurnSession(request,latest:latest,work:claim.run,model:model,registry:f.registry,
                    base:base,recovering:recovering,componentStore:store,componentHost:f.service.host)
            }
            var turn = try await open(false)
            let ops = turn.catalog.operations
            let conditions = ReadConditions(Self.question,operations:ops,cloudLists:true)
            let row = try #require(conditions.recordRestriction)
            let target = try #require(row.target)
            #expect(!row.exactRecordCommand && row.titleField(for:target) == "status")
            #expect(row.canFinishFromTitle)
            let more = "任务「Kite」的优先级和状态是什么？"
            let fragment = try #require(RecordRestriction(more,direct:RecallPolicy.direct(more),
                                                          operations:ops,cloudLists:true))
            #expect(fragment.titleField(for:target) == "priority")
            #expect(!fragment.canFinishFromTitle && !fragment.exactRecordCommand)
            #expect(!fragment.acceptsReadPolicy)
            let wrong = CJ.object(["title":.string("Pine")])
            let filter = CJ.object(["title":.string("Kite")])
            _ = try turn.prepareLookup(model:model)
            let offer = try #require(turn.offers.first { $0.op == "read_operation" })
            let handle = offer.handle
            let good = try RealComponentFixture.proposal(handle,["filter":filter,"limit":.int(1)])
            // Invalid proposals in a mixed batch must not leave an orphaned
            // receipt from the valid operation, in either order.
            let valid = #"{"filter":{"title":"Kite"},"limit":1}"#
            for invalid in [#"{"filter":{"title":"Kite"},"revision":999999}"#,
                            #"{"filter":{"title":"Kite"},"limit":0}"#] {
                for pair in [[valid,invalid],[invalid,valid]] {
                    let reads = pair.map { #"{"handle":"\#(handle)","op":"read_operation","input":\#($0)}"# }
                    let batch = #"{"requests":[\#(reads.joined(separator:","))]}"#
                    var attempt = turn
                    await #expect(throws:LookupFailure.self) { try await attempt.evaluate(batch,latest:latest) }
                }
            }
            #expect(await latest().agentReceipts(claim.run.id).isEmpty)
            _ = try await turn.evaluate(good,latest:latest)
            let saved = try turn.evidence()
            let fitted = try #require(try turn.plan(.reply,model:model).fittedReads)
            let queries: [[String:CJ]] = [
                ["limit":.int(10)], ["filter":wrong],
                ["filter":filter,"fields":.array([.string("title"),.string("priority")])],
                ["filter":filter,"offset":.int(1)],
                ["filter":.object(["title":.string("Kite"),"status":.string("open")])],
                ["filter":filter,"limit":.int(0)],
                ["filter":filter,"revision":.int(999999)]
            ]
            for (idx, bad) in queries.enumerated() {
                var copy = turn
                let proposal = try RealComponentFixture.proposal(handle,bad)
                await #expect(throws:LookupFailure.self, "selector \(idx)") {
                    try await copy.evaluate(proposal,latest:latest)
                }
            }
            #expect(await latest().agentReceipts(claim.run.id).count == 1)
            // The actual cloud lookup does not allow in-flight amendments.
            #expect(request.followUpModes(in:state) == [])
            let route = try #require(ChatModelRoute(model,in:state.app))
            let edit = ChatFollowUpRequest(workspaceID:claim.owner.workspaceID, chatID:f.chat.id,
                taskID:claim.run.id, originMessageID:claim.origin, attemptID:claim.owner.attemptID,
                requestID:UUID(), mode:.steer, text:"改查「Pine」。", expectedRoute:route,
                approveCloud:true, cloudPreferenceRevision:state.app.settings.preferenceRevision)
            do {
                _ = try await f.service.followUp(in:f.chat.id,input:edit,deviceID:f.peer)
                Issue.record("A source-granted cloud request accepted an in-flight edit.")
            } catch let refusal as Abort {
                #expect(refusal.status == .badRequest)
            }
            #expect(await latest().context.requests[claim.run.id]?.steering.sequence == 0)

            // Also exercise the pre-dispatch generation check directly.
            // This hypothetical later update is never written to the store.
            let display = ChatFollowUp(id:UUID(),chatID:f.chat.id,taskID:claim.run.id,originMessageID:claim.origin,
                attemptID:claim.owner.attemptID,mode:.steer,text:edit.text,sequence:1,status:.received,queuedTaskID:nil)
            let updates = SteeringSnapshot([RunFollowUp(deviceID:f.peer,requestID:UUID(),digest:"fixture",display:display)])
            #expect(throws:ApprovalExpired.self) { try fitted.validate(updates) }
            var restored = try await open(true)
            let table = try #require(sources.first { $0.package == .tasks })
            try await Self.insert(table,fixture:f,fields:["id":"T94","title":"Kite"])
            await #expect(throws:(any Error).self) { try await restored.restore(saved,latest:latest) }
            await #expect(throws:(any Error).self) { try await turn.evaluate(good,latest:latest) }
            #expect(await latest().agentReceipts(claim.run.id).count == 1)
        }
    }

    /// The same projected bit is visible for one match and one of two
    /// matches. Preserve the predicate, never assert uniqueness or expose
    /// the stored title, content, total or unapproved fields on the wire.
    @Test(arguments:[0,1,2])
    func existenceLabelRequiresTheBoundResult(_ hits: Int) async throws {
        try await RealComponentFixture.isolated(syntheticSubscription:true,subscriptionWindow:4096) { f in
            let notes = try await f.install(.notes,eligibleForSubscription:true)
            if hits == 2 { try await Self.insert(notes,fixture:f,fields:["id":"N94","title":"Kite"]) }
            let title = hits == 0 ? "Pine" : "Kite"
            let question = "只查笔记标题有没有「\(title)」。"
            let service = f.service
            let latest: @Sendable () async -> ServerState = { await service.store.snapshot() }
            let profile = try await SubscriptionBudgetTests.authorize(service,device:f.owner)
            let enabled = try await service.enableCloudConnection(try #require(profile.connectionID),deviceID:f.owner)
            let model = try #require(enabled.chatModels.first { $0.id == profile.id && $0.kind == .chatGPT })
            let route = try #require(ChatModelRoute(model,in:enabled))
            var selection = TurnSelection(revision:await latest().contextRevision ?? 0)
            selection.modelID = route.modelID
            selection.connectionID = route.connectionID
            selection.credentialRevision = route.credentialRevision
            selection.preferenceRevision = enabled.settings.preferenceRevision
            selection.lookup = true
            selection.approved = [notes.connector]
            let message = NewMessage(text:question,modelID:model.id,approveCloud:true,cloudPreferenceRevision:nil,
                computerObservation:nil,attachments:nil,toolkitResourceID:nil,toolkitMailAccountID:nil,
                selection:selection,expectedRoute:route,requestID:UUID())
            _ = try await service.message(in:f.chat.id,input:message,deviceID:f.peer)
            let claim = try #require(try await service.store.claimQueuedReply())
            let state = await latest()
            let pin = try #require(state.context.requests[claim.run.id])
            let base = try ChatContextPreparation.prepare(work:claim.run,model:model,snapshot:state)
            func open(_ recovering: Bool) async throws -> TurnSession {
                try await TurnSession(pin,latest:latest,work:claim.run,model:model,registry:f.registry,
                    base:base,recovering:recovering,componentStore:service.store,componentHost:service.host)
            }
            var turn = try await open(false)
            _ = try turn.prepareLookup(model:model)
            let offer = try #require(turn.offers.first { $0.op == "read_operation" })
            let contains: CJ = .object(["field":.string("title"),"op":.string("contains"),"value":.string(title)])
            let wrong = try RealComponentFixture.proposal(offer.handle,["where":.array([contains])])
            var attempt = turn
            await #expect(throws:LookupFailure.self) { try await attempt.evaluate(wrong,latest:latest) }
            #expect(await latest().agentReceipts(claim.run.id).isEmpty)
            let args: [String:CJ] = ["filter":.object(["title":.string(title)]),"limit":.int(1)]
            _ = try await turn.evaluate(RealComponentFixture.proposal(offer.handle,args),latest:latest)
            let receipt = try #require(await latest().agentReceipts(claim.run.id).first)
            let text = try #require(receipt.1["preview"]?.text)
            let page = try JSONDecoder().decode(CJ.self,from:Data(text.utf8))
            #expect(page["total"]?.intValue == hits && page["partial"] == .bool(hits == 2))
            let bytes = try AppJSON.encoder().encode(turn.evidence())
            let saved = try AppJSON.decoder().decode(VerifiedEvidence.self,from:bytes)
            let expected = hits == 0 ? #"{"matched":false}"# : #"{"matched":true}"#
            let original = try turn.plan(.reply,model:model).input.blocks.filter { $0.kind == .reference }
            let ref = try #require(original.first)
            #expect(original.count == 1 && ref.text == expected)
            #expect(ref.label == "Notes · Read notes · verified exact title filter from this request")
            var recovered = try await open(true)
            try await recovered.restore(saved,latest:latest)
            let reply = try recovered.plan(.reply,model:model).input
            #expect(reply.blocks.filter { $0.kind == .reference } == original)
            #expect(recovered.titleFieldProofs.isEmpty && !reply.applicationInstructions.contains("exactly one matching record"))
            let rules = ReadConditions(question,operations:recovered.catalog.operations,cloudLists:true)
            let predicate = try #require(rules.recordRestriction)
            let op = try #require(recovered.catalog.operations.first { $0.location == predicate.target })
            var read = try #require(try saved.checked(for:pin).operations.first)
            read.titleRestriction = nil
            let stale = try CloudListView.presence(predicate).block(read,text:text,label:"Notes",op:op,planning:false)
            #expect(stale.label == "Notes" && stale.text == #"{"evidence":"incomplete"}"#)
            var retry = try await open(true)
            try await f.manage("remove",["binding":.id(notes.connector)])
            await #expect(throws:(any Error).self) { try await retry.restore(saved,latest:latest) }
            #expect(await latest().agentReceipts(claim.run.id).map(\.0) == [receipt.0])
            let blocked = ModelClient(exchange:{ _ in throw ModelExecutionError.unavailable },
                                      exchangeLines:{ _,_ in throw ModelExecutionError.unavailable })
            let host = try await SubscriptionBudgetTests.subscriptionHost(service.host,jobClient:blocked) {
                #","context_window":4096"#
            }
            let reopened = await host.store.snapshot()
            #expect(reopened.agentReceipts(claim.run.id).map(\.0) == [receipt.0])
            #expect(reopened.context.calls.isEmpty && reopened.bindings?.contains { $0.id == notes.connector && $0.enabled } != true)
        }
    }

    @Test func emptyColumnDoesNotProveAResult() async throws {
        try await RealComponentFixture.isolated(syntheticSubscription:true) { f in
            let notes = try await f.install(.notes,eligibleForSubscription:true)
            try await Self.insert(notes,fixture:f,fields:["id":"N94","title":"Blank","body":"   "])
            let service = f.service
            let latest: @Sendable () async -> ServerState = { await service.store.snapshot() }
            let profile = try await SubscriptionBudgetTests.authorize(service,device:f.owner)
            let enabled = try await service.enableCloudConnection(try #require(profile.connectionID),deviceID:f.owner)
            let model = try #require(enabled.chatModels.first { $0.id == profile.id && $0.kind == .chatGPT })
            let route = try #require(ChatModelRoute(model,in:enabled))
            var selection = TurnSelection(revision:await latest().contextRevision ?? 0)
            selection.modelID = route.modelID
            selection.connectionID = route.connectionID
            selection.credentialRevision = route.credentialRevision
            selection.preferenceRevision = enabled.settings.preferenceRevision
            selection.lookup = true
            selection.approved = [notes.connector]
            let message = NewMessage(text:"What is the body of the note titled Blank?",modelID:model.id,
                approveCloud:true,cloudPreferenceRevision:nil,computerObservation:nil,attachments:nil,
                toolkitResourceID:nil,toolkitMailAccountID:nil,selection:selection,expectedRoute:route,requestID:UUID())
            _ = try await service.message(in:f.chat.id,input:message,deviceID:f.peer)
            let claim = try #require(try await service.store.claimQueuedReply())
            let state = await latest()
            let request = try #require(state.context.requests[claim.run.id])
            let base = try ChatContextPreparation.prepare(work:claim.run,model:model,snapshot:state)
            var turn = try await TurnSession(request,latest:latest,work:claim.run,model:model,registry:f.registry,
                base:base,recovering:false,componentStore:service.store,componentHost:service.host)
            _ = try turn.prepareLookup(model:model)
            let offer = try #require(turn.offers.first { $0.op == "read_operation" })
            let args: [String:CJ] = ["filter":.object(["title":.string("Blank")]),"limit":.int(1)]
            _ = try await turn.evaluate(RealComponentFixture.proposal(offer.handle,args),latest:latest)
            let reply = try turn.plan(.reply,model:model).input
            #expect(turn.needsLookup && turn.titleFieldProofs.isEmpty && turn.missingCount > 0)
            #expect(!reply.applicationInstructions.contains("Host verification for "))
            #expect(reply.blocks.filter { $0.kind == .reference }.count == 1)
            #expect(await latest().agentReceipts(claim.run.id).count == 1)
        }
    }
}
#endif
