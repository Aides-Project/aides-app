#if DEBUG
import AidesCore
@testable import AidesServer
import Foundation
import Testing

/// Both signed packages are cloud-eligible. Eligibility alone is never
/// permission. Each turn still approves its own Skill and connector bindings.
@Suite(.serialized, .enabled(if: RealComponentFixture.enabled))
struct SubscriptionGuideScopeTests {
    typealias Package = RealComponentFixture.Package
    enum Variation: String, CaseIterable {
        case otherOnly, both, opposite, missingSkillApproval, revokedSkill, revokedConnector
        case secondBinding, ambiguousBindings, writing, presence, absent
    }

    private func writingGuide(_ f: RealComponentFixture) async throws -> UUID {
        // An unrelated synthetic Skill with no connector requirements. Never
        // change either signed package to obtain this control.
        let manifest = """
        {"id":"stylefixture","name":"Style","schemaVersion":1,"minAidesVersion":"0.7.0","version":"1.0.0",
         "skills":[{"id":"style","name":"Style","description":"Writing style.","entry":"skills/style/SKILL.md"}]}
        """
        let text = "---\nname: style\ndescription: Writing style.\n---\nUse concise sentences and plain language."
        try await f.service.store.update { state in
            try f.registry.install(LocalImport(source:"stylefixture",files:[
                "component.json":Data(manifest.utf8),"skills/style/SKILL.md":Data(text.utf8)
            ]),state:&state)
            let item = try #require(state.installed?.values.first { $0.manifest.id == "stylefixture" })
            state.components.areaMembers?[f.area.id,default:[]].append(item.storageKey)
            var binding = ComponentBinding(area:f.area.id,component:item.storageKey,kind:.skill,entry:"style")
            binding.eligible = true
            try state.bind(binding)
            state.revise()
        }
        return try #require((await f.service.store.snapshot()).bindings?.first { $0.entry == "style" }?.id)
    }

    // Storage lists have no external accounts. Use a second real binding
    // with the same installation, entry and display name but distinct rows.
    private func twin(_ f: RealComponentFixture, _ primary: RealComponentFixture.Enabled) async throws -> UUID {
        let dataset = try await f.alternateDataset(primary)
        try await f.manage("bind", ["binding":.object([
            "installation":.string(primary.key), "area":.id(f.area.id), "eligible":.bool(true),
            "kind":.string("connector"), "entry":.string(primary.package.rawValue),
            "name":.string(primary.package.label), "dataset":.id(dataset), "operations":.array([.string("list")])
        ])])
        let state = await f.service.store.snapshot()
        return try #require(state.bindings?.first { state.components.settings[$0.id]?["dataset"]?.uuid == dataset }?.id)
    }

    @Test(arguments: Package.allCases, Variation.allCases)
    func sameListOrNothing(_ table: Package, _ variation: Variation) async throws {
        try await RealComponentFixture.isolated(syntheticSubscription:true) { f in
            let selected = try await f.install(table,eligibleForSubscription:true)
            let other = try await f.install(table == .tasks ? .notes : .tasks,eligibleForSubscription:true)
            let method = variation == .writing ? try await writingGuide(f) : selected.skill
            let hasTwin = variation == .secondBinding || variation == .ambiguousBindings
            let target = hasTwin ? try await twin(f,selected) : selected.connector
            let service = f.service, store = service.store
            let profile = try await SubscriptionBudgetTests.authorize(service,device:f.owner)
            let id = try #require(profile.connectionID)
            let enabled = try await service.enableCloudConnection(id,deviceID:f.owner)
            let model = try #require(enabled.chatModels.first { $0.id == profile.id && $0.kind == .chatGPT })
            let latest: @Sendable () async -> ServerState = { await store.snapshot() }
            var selection = TurnSelection(revision:await latest().contextRevision ?? 0)
            selection.lookup = true
            selection.modelID = model.id
            selection.credentialRevision = enabled.cloudConnection(for:model)?.credentialRevision
            selection.connectionID = id
            selection.skill = method
            selection.approved = variation == .missingSkillApproval ? [] : [method]
            if variation != .otherOnly { selection.approved.append(target) }
            if variation == .ambiguousBindings { selection.approved.append(selected.connector) }
            if [.otherOnly,.both,.opposite].contains(variation) { selection.approved.append(other.connector) }
            let checking = variation == .presence || variation == .absent
            let literal = variation == .absent ? "Absent" : table.titles[0]
            let noun = table == .tasks ? "任务" : "笔记"
            let question = checking ? "\(noun)里有没有一条叫 \(literal) 的？" :
                Flagship.Question.unrestricted.text(variation == .opposite ? other.package : table)
            let input = NewMessage(text:question,modelID:model.id,approveCloud:true,cloudPreferenceRevision:nil,
                computerObservation:nil,attachments:nil,toolkitResourceID:nil,toolkitMailAccountID:nil,selection:selection)
            let prefix = "GuideScope \(table.rawValue) \(variation.rawValue)"
            func open(_ claim: ClaimedReply, recovering: Bool = false) async throws -> TurnSession {
                let initial = await latest()
                let request = try #require(initial.context.requests[claim.run.id])
                let base = try ChatContextPreparation.prepare(work:claim.run,model:model,snapshot:initial)
                return try await TurnSession(request,latest:latest,work:claim.run,model:model,
                    registry:f.registry,base:base,recovering:recovering,componentStore:store,componentHost:service.host)
            }
            let claim: ClaimedReply
            var turn: TurnSession
            do {
                _ = try await service.message(in:f.chat.id,input:input,deviceID:f.peer)
                claim = try #require(try await store.claimQueuedReply())
                turn = try await open(claim)
            } catch let error as StorageError where variation == .missingSkillApproval {
                guard error.errorDescription?.contains("Selected skill is unavailable") == true else { throw error }
                let stopped = await latest()
                #expect(stopped.context.calls.isEmpty)
                #expect(stopped.runs.allSatisfy { stopped.agentReceipts($0.id).isEmpty })
                print("\(prefix) refused before dispatch")
                return
            }
            guard variation != .missingSkillApproval else {
                Issue.record("Missing cloud skill permission was silently dropped")
                return
            }
            func reads(_ session: inout TurnSession) throws -> [ContextBlock.Offer] {
                if session.needsLookup, case let .request(plan) = try session.prepareLookup(model:model) {
                    return plan.input.blocks.flatMap { $0.offers ?? [] }.filter { $0.op == "read_operation" }
                }
                return []
            }
            let offers = try reads(&turn)
            let keys = turn.catalog.operations.filter { op in
                offers.contains { $0.handle.hasPrefix(op.handle + "-") }
            }.map(\.binding.id)
            #expect(keys.count == offers.count)
            #expect(!keys.contains(other.connector))
            if [.otherOnly,.opposite,.ambiguousBindings].contains(variation) {
                #expect(offers.isEmpty)
                var reopened = try await open(claim,recovering:true)
                try await reopened.restore(try turn.evidence(),latest:latest)
                let again = try reads(&reopened)
                #expect(again.isEmpty)
                #expect(await latest().agentReceipts(claim.run.id).isEmpty)
                print("\(prefix) offers=\(offers.count) reopened=\(again.count) receipts=0")
                return
            }
            let offer = try #require(offers.count == 1 && keys == [target] ? offers.first : nil)
            let shouldRevoke = variation == .revokedSkill || variation == .revokedConnector
            if shouldRevoke {
                let source = variation == .revokedSkill ? selected.skill : selected.connector
                try await f.manage("remove",["binding":.id(source)])
            }
            var args: [String:CJ] = ["offset":.int(0),"limit":.int(2)]
            if checking { args["filter"] = .object(["title":.string(literal)]) }
            let output = try RealComponentFixture.proposal(offer.handle,args)
            do {
                _ = try await turn.evaluate(output,latest:latest)
                if shouldRevoke { Issue.record("A stale proposal was not rejected") }
            } catch is StorageError where shouldRevoke {
                // The original source no longer passes validation.
            }
            let rows = await latest().agentReceipts(claim.run.id)
            #expect(rows.count == (shouldRevoke ? 0 : 1))
            #expect(rows.allSatisfy { $0.1["binding"]?.uuid == target })
            for (_,row) in rows {
                let page = try AppJSON.decoder().decode(RealComponentFixture.Page.self,from:Data(row.field("preview").utf8))
                if checking { #expect(page.ids == (variation == .absent ? [] : [table.ids[0]])) }
                else { #expect(page.ids == (hasTwin ? ["OTHER"] : Array(table.ids.prefix(2)))) }
            }
            if !shouldRevoke {
                let bytes = try AppJSON.encoder().encode(turn.evidence())
                let saved = try AppJSON.decoder().decode(VerifiedEvidence.self,from:bytes)
                var restored = try await open(claim,recovering:true)
                try await restored.restore(saved,latest:latest)
                let reply = try restored.plan(.reply,model:model)
                let recovered = try #require(rows.first?.1["preview"]?.text)
                let page = try AppJSON.decoder().decode(RealComponentFixture.Page.self,from:Data(recovered.utf8))
                let titles = page.items.compactMap { $0["title"]?.text }
                let references = reply.input.blocks.filter { $0.kind == .reference }
                #expect(references.count == 1)
                #expect(!reply.input.blocks.contains { $0.text == recovered })
                if checking {
                    #expect(restored.missingCount == 0 && reply.unresolved == 0)
                    #expect(references.first?.text == (variation == .absent ? #"{"matched":false}"# : #"{"matched":true}"#))
                    // A stale value or unverified page must never become a
                    // positive/negative answer or a fallback raw preview.
                    let list = try #require(turn.catalog.operations.first { $0.binding.id == target })
                    let predicate = try #require(RecordRestriction(question,direct:question,operations:[list]))
                    let record = try saved.checked(for:turn.request)
                    var evidence = try #require(record.operations.first { $0.operation == .read_operation })
                    let view = CloudListView.presence(predicate)
                    let missing = #"{"evidence":"incomplete"}"#
                    let truncated = try view.render(evidence,text:recovered + " ",op:list,planning:false)
                    #expect(truncated == missing)
                    evidence.titleRestriction = nil
                    let unverified = try view.render(evidence,text:recovered,op:list,planning:true)
                    #expect(unverified == missing)
                } else {
                    let visible = try JSONDecoder().decode([String:[String]].self,from:Data(try #require(references.first).text.utf8))
                    #expect(!titles.isEmpty && visible == ["titles":titles])
                }
                #expect(await latest().agentReceipts(claim.run.id).count == 1)
                print("\(prefix) restored=true")
            }
            print("\(prefix) offers=\(offers.count) target=\(keys == [target]) receipts=\(rows.count)")
        }
    }

    @Test(arguments: Package.allCases)
    func mismatchedRelay(_ table: Package) async throws {
        let result = try await Flagship.run(table,.unrestricted,otherConnector:true) { _,purpose,frame in
            #expect(frame.reads.isEmpty && frame.pages.isEmpty)
            return purpose == .reply ? "No evidence received." : #"{"action":"answer"}"#
        }
        #expect(result.skillSelected && result.otherConnectorFrozen == true)
        #expect(!result.selected && !result.frozenGrant)
        #expect(result.receipts.isEmpty && !result.interrupted)
        #expect(result.calls == result.received && result.calls == result.steps.count)
        #expect(result.completed && result.answerMatchesWire && result.pairedAnswer)
        #expect(!result.otherTableMarker && result.titleCounts == [0,0,0])
        print("GuideMismatch \(table.rawValue) stages=\(result.steps.map(\.purpose)) readMenus=\(result.steps.map(\.readOffers)) receipts=\(result.receipts.count) titles=\(result.titleCounts)")
    }
}
#endif
