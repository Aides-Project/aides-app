#if DEBUG
import AidesCore
@testable import AidesExecution
import Foundation
import Testing
@testable import AidesServer

extension RealComponentFixture {
    struct Correction: Encodable {
        let id: String
        let question: String
        let amendment: String
        var observed = [String]()
        var live = [String]()
        var recovered = [String]()
        var fittedBlocked = false
        var problems = [String]()
    }

    func correct(_ item: Enabled, withdraw: Bool) async throws -> Correction {
        let pkg = item.package
        let query = "Check the entry titled Kite in \(pkg.label)."
        let text = withdraw ? "No tools. Don't use the previous results." :
            "Read only the entry titled \(pkg.titles[1]) in \(pkg.label)."
        var report = Correction(id:pkg.rawValue + (withdraw ? ".withdraw" : ".retitle"),
                                question:query,amendment:text)
        let claim = try await submit(query,skill:item.skill,approved:[item.connector])
        let store = service.store
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        let state = await latest()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work:claim.run,model:model,snapshot:state)
        var turn = try await TurnSession(pin,latest:latest,work:claim.run,model:model,registry:registry,base:base,
                                         componentStore:store,componentHost:service.host)
        let initial = turn
        _ = try turn.plan(.lookup,model:model)
        guard let offer = turn.offers.first(where:{ $0.op == "read_operation" }) else {
            report.problems.append("no original title lookup")
            return report
        }
        _ = try await turn.evaluate(Self.proposal(offer.handle,Proposal.exact.input(pkg)),latest:latest)
        let evidence = try turn.evidence()
        let plan = try turn.plan(.reply,model:model)
        report.observed = Page.from(plan.input.blocks).flatMap(\.titles)
        if report.observed != [pkg.titles[0]] { report.problems.append("original record missing") }
        let snapshot = await latest()
        let other = snapshot.chatState(for:owner)
        let run = try #require(other.tasks.first { $0.id == claim.run.id })
        let profile = try #require(other.models.first { $0.id == run.modelID })
        let route = try #require(ChatModelRoute(profile,in:other))
        let request = ChatFollowUpRequest(workspaceID:try #require(snapshot.workspaceID),chatID:chat.id,taskID:run.id,
            originMessageID:claim.origin,attemptID:run.followUpAttemptID,requestID:UUID(),
            mode:.steer,text:text,expectedRoute:route,approveCloud:false)
        let ack = try await service.followUp(in:chat.id,input:request,deviceID:owner)
        let row = try #require(ack.chatFollowUps.first { $0.taskID == run.id && $0.text == text })
        try #require(row.mode == .steer)
        let retry = try await service.followUp(in:chat.id,input:request,deviceID:owner)
        try #require(retry.chatFollowUps.filter { $0.taskID == run.id && $0.text == text } == [row])
        let update = try turn.syncSteering(in:await latest())
        try #require(!update.entries.isEmpty)
        do { try plan.fittedReads?.validate(update) }
        catch is ApprovalExpired { report.fittedBlocked = true }
        var recovered = initial
        try await recovered.restore(evidence,latest:latest)
        report.live = Page.from(try turn.plan(.reply,model:model).input.blocks).flatMap(\.titles)
        report.recovered = Page.from(try recovered.plan(.reply,model:model).input.blocks).flatMap(\.titles)
        if !report.fittedBlocked { report.problems.append("old fitted read not rejected") }
        if !report.live.isEmpty || !report.recovered.isEmpty { report.problems.append("previous result reused") }
        if (await latest()).agentReceipts(run.id).count != 1 { report.problems.append("unexpected receipt count") }
        return report
    }
}

extension RealComponentTests {
    @Test func qualifySourceWithoutGuessing() async throws {
        for pkg in RealComponentFixture.Package.allCases {
            let positive = RealComponentFixture.Proposal.exact.input(pkg)
            for (id, qualifier, useMethod) in [("label","",true), ("wrong-prefix","Team ",true),
                                                ("label-direct","",false), ("wrong-prefix-direct","Team ",false)] {
                try await RealComponentFixture.isolated { f in
                    let item = try await f.install(pkg)
                    let question = "In Workshop, look up the entry titled Kite in \(qualifier)\(pkg.label)."
                    let trial = RealComponentFixture.Trial(id:id,question:question,args:[positive],
                        rows:[[0]],total:1,selected:useMethod)
                    let trace = try await f.probe(trial,item)
                    #expect(trace.issues.isEmpty, "\(trace.id) \(trace.issues)")
                }
            }
        }
    }

    @Test func acrossClients() async throws {
        for pkg in RealComponentFixture.Package.allCases {
            for withdraw in [false,true] {
                try await RealComponentFixture.isolated { f in
                    let item = try await f.install(pkg)
                    let report = try await f.correct(item,withdraw:withdraw)
                    try RealComponentFixture.emit(report)
                    #expect(report.problems.isEmpty, "\(report.id) \(report.problems)")
                }
            }
        }
    }

    // Exercise the single-turn observation seam on CPU without MLX or model files.
    @Test func interventionRequiresAnActualOfferAndProposal() async throws {
        for propose in [false,true] {
            try await RealComponentFixture.isolated { f in
                let item = try await f.install(.tasks)
                let fixture = try await ReviewTestLibrary(root:f.service.host.directory.deletingLastPathComponent(),store:f.service.store)
                let model = try #require((await f.service.store.snapshot()).app.models.first { $0.kind == .mlx && $0.downloadAvailable == true })
                let result = try await f.worker(item,goal:.named,model:model,library:fixture.library,proposal:.broad) { request,_,_ in
                    let lookup = request.maxOutputTokens == ContextPurpose.lookup.outputLimit
                    var output = lookup ? #"{"action":"answer"}"# : "Synthetic response."
                    if lookup && propose, let offered = request.context.blocks.flatMap({ $0.offers ?? [] }).first(where:{ $0.op == "read_operation" }) {
                        output = try RealComponentFixture.proposal(offered.handle,RealComponentFixture.Proposal.exact.input(.tasks))
                    }
                    return ModelOutput(text:output,inputTokens:10,outputTokens:1)
                }
                if propose && result.requests.contains(where:{ $0.listOffers > 0 }) {
                    #expect(result.substitutions > 0)
                    #expect(result.plannedByModel.first == ["read_operation limit=2 filter title-match"])
                    #expect(result.proposals.first == ["read_operation limit=2"])
                } else {
                    #expect(result.substitutions == 0 && result.receipts.isEmpty)
                }
                let bytes = try JSONEncoder().encode(result)
                #expect(!String(decoding:bytes,as:UTF8.self).contains("Synthetic response."))
            }
        }
    }
}
#endif
