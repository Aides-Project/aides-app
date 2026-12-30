#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing
import struct Vapor.Abort

@Suite(.serialized, .enabled(if: RealComponentFixture.enabled))
struct TitleProofBoundaryTests {
    private static func list(_ handle: String, title: String, column: String) -> String {
        #"{"requests":[{"op":"read_operation","handle":"\#(handle)","column":"\#(column)","input":{"filter":{"title":"\#(title)"},"limit":1}}]}"#
    }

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

    @Test(arguments: ["What is the current status of the task titled Kite?",
                      "任务「Kite」的优先级和状态是什么？", "Compare it with everything in Notes."])
    func onlyTheApprovedBindingAndProposedColumnReachTheReply(_ question: String) async throws {
        try await RealComponentFixture.isolated(syntheticSubscription:true) { f in
            let (claim,sources,_) = try await SubagentFixture.submit(question,fixture:f,grants:"tasks",solo:true)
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
            let table = try #require(sources.first { $0.package == .tasks })
            let action = try #require(turn.catalog.operations.first {
                $0.binding.id == table.connector && ReadConditions.list($0)
            })
            let notes = try #require(sources.first { $0.package == .notes })
            let other = try #require(turn.catalog.operations.first {
                $0.binding.id == notes.connector && ReadConditions.list($0)
            })
            let basis = try #require(request.basis)
            #expect(basis.defaultTools && basis.permitsAreaTool(notes.connector))
            #expect(action.explicit && !other.explicit)
            #expect(ReadConditions(request).permits(action) && ReadConditions(request).permits(other))
            var revoked = request
            revoked.selection?.approved = []
            #expect(!ReadConditions(revoked).permits(action))
            let filter = CJ.object(["title":.string("Kite")])
            _ = try turn.prepareLookup(model:model)
            let reads = turn.offers.filter { $0.op == "read_operation" }
            let offer = try #require(reads.first { $0.handle.hasPrefix(action.handle + "-") })
            let sibling = try #require(reads.first { $0.handle.hasPrefix(other.handle + "-") })
            #expect(reads.count == 2 && offer.name.contains("Tasks") && sibling.name.contains("Notes"))
            // Both tables contain Kite. A column valid for Tasks cannot be
            // requested with the Notes handle. No record is read on failure.
            let taskOnly = try #require(action.listFieldNames.subtracting(other.listFieldNames).sorted().first)
            var cross = turn
            let unsupported = Self.list(sibling.handle,title:"Kite",column:taskOnly)
            await #expect(throws:LookupFailure.self) { try await cross.evaluate(unsupported,latest:latest) }
            let handle = offer.handle
            let good = Self.list(handle,title:"Kite",column:"status")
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
            let plan = try turn.plan(.reply,model:model)
            let projected = RealComponentFixture.Page.from(plan.input.blocks)
            #expect(projected.count == 1 && projected.first?.items == [.object(["status":.string("open")])])
            let fitted = try #require(plan.fittedReads)
            #expect(fitted.reads.compactMap(\.target) == [action.location])
            let queries: [[String:CJ]] = [
                ["filter":filter], ["filter":filter,"limit":.int(101)],
                ["filter":filter,"limit":.int(1),"fields":.array([.string("title"),.string("priority")])],
                ["filter":filter,"limit":.int(1),"offset":.int(100)],
                ["filter":.object(["unknown":.string("Kite")]),"limit":.int(1)],
                ["filter":filter,"limit":.int(0)],
                ["filter":filter,"limit":.int(1),"revision":.int(999999)]
            ]
            let invalid = try queries.map { try RealComponentFixture.proposal(handle,$0) } +
                [Self.list(handle,title:"Kite",column:"id"),Self.list("invalid",title:"Kite",column:"status")]
            for (idx, proposal) in invalid.enumerated() {
                var copy = turn
                await #expect(throws:LookupFailure.self, "selector \(idx)") {
                    try await copy.evaluate(proposal,latest:latest)
                }
            }
            let receipts = await latest().agentReceipts(claim.run.id)
            #expect(receipts.count == 1 && receipts.first?.1["binding"]?.uuid == table.connector)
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
            try await Self.insert(table,fixture:f,fields:["id":"T94","title":"Kite"])
            await #expect(throws:(any Error).self) { try await restored.restore(saved,latest:latest) }
            await #expect(throws:(any Error).self) { try await turn.evaluate(good,latest:latest) }
            #expect(await latest().agentReceipts(claim.run.id).count == 1)
        }
    }

    /// The page metadata is the adapter's actual count, not a claim
    /// that a request for one row found a unique match.
    @Test(arguments:[0,1,2])
    func titleProjectionRequiresTheBoundResult(_ hits: Int) async throws {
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
            let contains: CJ = .object(["field":.string("unlisted"),"op":.string("contains"),"value":.string(title)])
            let wrong = try RealComponentFixture.proposal(offer.handle,["where":.array([contains]),"limit":.int(1)])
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
            let expected: [CJ] = hits == 0 ? [] : [.object(["title":.string(title)])]
            #expect(page["items"]?.arrayValue == expected)
            let original = try turn.plan(.reply,model:model).input.blocks.filter { $0.kind == .reference }
            let ref = try #require(original.first)
            #expect(original.count == 1 && ref.text == text)
            #expect(ref.label.hasPrefix("Notes"))
            var recovered = try await open(true)
            try await recovered.restore(saved,latest:latest)
            let reply = try recovered.plan(.reply,model:model).input
            #expect(reply.blocks.filter { $0.kind == .reference } == original)
            #expect(!reply.applicationInstructions.contains("exactly one matching record"))
            var read = try #require(try saved.checked(for:pin).operations.first)
            try #require(read.titleRestriction != nil)
            read.titleRestriction = nil
            let legacy = try VerifiedEvidence(pin,consulted:turn.consulted,operations:[read])
            var stale = try await open(true)
            try await stale.restore(legacy,latest:latest)
            let withheld = try stale.plan(.reply,model:model)
            #expect(withheld.fittedReads == nil)
            #expect(!withheld.input.blocks.contains { $0.kind == .reference })
            #expect(stale.verifiedCount == 0 && stale.reads == 1)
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
            _ = try await turn.evaluate(Self.list(offer.handle,title:"Blank",column:"body"),latest:latest)
            let reply = try turn.plan(.reply,model:model).input
            let pages = RealComponentFixture.Page.from(reply.blocks)
            #expect(pages.count == 1 && pages.first?.items == [.object(["body":.string("   ")])])
            #expect(!reply.applicationInstructions.contains("Host verification for "))
            #expect(reply.blocks.filter { $0.kind == .reference }.count == 1)
            #expect(await latest().agentReceipts(claim.run.id).count == 1)
        }
    }
}
#endif
