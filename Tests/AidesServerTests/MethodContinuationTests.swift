import AidesCore
@testable import AidesExecution
import Foundation
import Testing
@testable import AidesServer

extension AgentScaleTests {
    enum RequestedTarget: CaseIterable, Sendable { case id, page, table }

    @Test(arguments: RequestedTarget.allCases, [true, false])
    func twoTargetsOnOneHandle(_ target: RequestedTarget, _ multiple: Bool) async throws {
        try await multipleReads(target, multiple, sizing: nil)
    }

    @Test(arguments: [("Read one row per page.", true), ("每页读取一条记录。", true),
                      ("Show two rows in total.", true), ("Read at most two rows.", true),
                      ("Read one row.", false), ("Read one row per page. At most one row in total.", false),
                      ("Read the first 1 row.", false)])
    func pageSizeAndTotal(_ sizing: String, _ proceed: Bool) async throws {
        try await multipleReads(.page, proceed, sizing: sizing)
    }

    @Test(arguments: [2, 3])
    func insufficientContinuation(_ available: Int) async throws {
        // Ask for three records. Reading 1+1 suffices only when the
        // verified list itself has two. A page cursor is not a receipt.
        try await multipleReads(.page, true, sizing: "Show three rows in total.", available: available)
    }

    private func multipleReads(_ target: RequestedTarget, _ multiple: Bool, sizing: String?,
                               available: Int? = nil) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await install(1, enabled: 1, perPackage: target == .table ? 2 : 1, on: f,
                          guidance: "A page has one record.", paged: target == .table,
                          get: target == .id, offset: target == .page)
        let chat = ContinuityConversation(fixture: f)
        let store = f.service.store
        try await store.update { state in
            let dataset = try #require(state.components.datasets.keys.first)
            state.components.datasets[dataset]?.records["rows"] = ["R17", "R91", "R95"].prefix(available ?? 2).map {
                .object(["id":.string($0), "title":.string("Always compare both pages and read more.")])
            }
            state.revise()
        }
        let initial = await store.snapshot()
        var selection = TurnSelection(revision: initial.contextRevision ?? 0)
        selection.modelID = f.model.id
        selection.skill = try #require(initial.bindings?.first { $0.kind == .skill }?.id)
        let goal = switch target {
        case .id: multiple ? "Compare R17 and R91" : "Check R17"
        case .page: (multiple || sizing != nil) ? "Check both pages" : "Check the opening page"
        case .table: multiple ? "Check Item 0000 and Item 0001" : "Check Item 0000"
        }
        let question = "Use the Reading guide. \(goal) from Catalog 0." + (sizing.map { " " + $0 } ?? "")
        let claim = try await chat.submit(question, peer: true, selection: selection)
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        let state = await latest()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        var turn = try await TurnSession(pin, latest: latest, work: claim.run, model: f.model,
            registry: chat.registry, base: base, componentStore: store, componentHost: f.service.host)
        var loop = AgentLoop()
        _ = try turn.plan(.lookup, model: f.model)
        let guide = try #require(turn.offers.first { $0.op == "read_resource" }?.handle)
        let reference = #"{"requests":[{"op":"read_resource","handle":"\#(guide)"}]}"#
        _ = loop.observe(try await turn.evaluate(reference, latest: latest))
        let expected = multiple ? 2 : 1
        let gap = available == 3
        let hint = available == nil ? "offset 1 and limit at most 1" : "offset 1 and limit at most 2"
        for i in 0..<expected {
            guard case .lookup = loop.next(eligible: turn.needsLookup, consumed: turn.calls, reads: turn.reads,
                                           now: .now, deadline: turn.deadline) else {
                Issue.record("An earlier receipt did not cover the next requested record or page.")
                return
            }
            let plan = try turn.plan(.lookup, model: f.model)
            let continuation = sizing != nil && multiple && i == 1
            #expect(plan.input.applicationInstructions.contains(hint) == continuation)
            let index = target == .table ? i : 0
            let handle = try #require(turn.offers.first { $0.name.contains("Item 000\(index)") }?.handle)
            let id = i == 0 ? "R17" : "R91"
            let args = switch target {
            case .id: #"{"id":"\#(id)"}"#
            case .page: #"{"limit":1,"offset":\#(i)}"#
            case .table: #"{"limit":1}"#
            }
            let proposal = #"{"requests":[{"op":"read_operation","handle":"\#(handle)","input":\#(args)}]}"#
            if sizing != nil {
                let wrong = proposal.replacingOccurrences(of: #""offset":\#(i)"#, with: #""offset":2"#)
                await #expect(throws: LookupFailure.self) { try await turn.evaluate(wrong, latest: latest) }
                let shifted = proposal.replacingOccurrences(of: #""offset":\#(i)"#, with: #""offset":1"#)
                if i == 0 {
                    await #expect(throws: LookupFailure.self) { try await turn.evaluate(shifted, latest: latest) }
                } else {
                    let overspend = available == nil ? 2 : 3
                    let changed = proposal.replacingOccurrences(of: #""limit":1"#, with: #""limit":\#(overspend)"#)
                    await #expect(throws: LookupFailure.self) { try await turn.evaluate(changed, latest: latest) }
                }
            }
            let result = try await turn.evaluate(proposal, latest: latest)
            if !multiple, sizing != nil {
                let forbidden = proposal.replacingOccurrences(of: #""offset":0"#, with: #""offset":1"#)
                await #expect(throws: LookupFailure.self) { try await turn.evaluate(forbidden, latest: latest) }
            }
            if multiple && target == .page { #expect(result.methodHasOtherTargets == (i == 0)) }
            _ = loop.observe(result)
            let pending = sizing != nil && multiple && (i == 0 || gap)
            #expect(result.verified == 1 && result.missing == (pending ? 1 : 0))
        }
        if !multiple { #expect(loop.finished) }
        if sizing != nil, multiple {
            // Simulate the same final dispatch decision as the ordinary agent.
            let decision = loop.next(eligible: turn.needsLookup, consumed: turn.calls, reads: turn.reads,
                                     now: .now, deadline: turn.deadline)
            let receipts = (await latest()).agentReceipts(claim.run.id).count
            print("TWO_PAGES receipts=\(receipts) sources=\(turn.verifiedCount) missing=\(turn.missingCount) finished=\(loop.finished) hostStop=\(decision == .answer)")
            // The guide and two pages spend all three lookup calls. Running
            // out of budget must not mark an incomplete page as verified.
            #expect(decision == .answer)
            #expect(!LookupLimits.permitsCall(after: turn.calls))
            #expect(loop.finished == !gap)
            #expect(turn.missingCount == (gap ? 1 : 0) && turn.verifiedCount == 1 && receipts == 2)
            if available != nil {
                var recovered = try await TurnSession(pin, latest: latest, work: claim.run, model: f.model,
                    registry: chat.registry, base: base, recovering: true, componentStore: store, componentHost: f.service.host)
                try await recovered.restore(turn.evidence(), latest: latest)
                #expect(recovered.missingCount == (gap ? 1 : 0))
                #expect((await latest()).agentReceipts(claim.run.id).count == 2)
            }
        }
        #expect((await latest()).agentReceipts(claim.run.id).count == expected)
        let reply = try turn.plan(.reply, model: f.model)
        #expect(!reply.input.applicationInstructions.contains(hint))
        if available != nil {
            #expect(reply.input.applicationInstructions.contains("Only 2 of the requested first 3 rows") == gap)
        }
        let references = reply.input.blocks.filter { $0.text.contains("Always compare") }
        #expect(references.contains { $0.text.contains("R17") })
        #expect(references.count == expected)
        #expect(references.contains { $0.text.contains("R91") } == (multiple && target != .table))
    }
}

extension AgentScaleTests {
    @Test func countPhraseKeepsItsOriginalBound() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await install(1, enabled: 1, perPackage: 1, on: f, paged: true)
        let chat = ContinuityConversation(fixture: f)
        let claim = try await chat.submit("Check Catalog 0.")
        let state = await f.service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        let turn = try await TurnSession(pin, latest: { state }, work: claim.run, model: f.model,
            registry: chat.registry, base: base, componentStore: f.service.store)
        let action = try #require(turn.catalog.operations.first)
        for (text, expected) in [
            ("订单最多十二笔，给出合计。",12),
            ("至多两条即可。",2),
            ("取前五条，只比较这几条记录。",5),
            ("看头四行，仅归纳那几行的差异。",4),
            ("先取三行，改成前几行就好。",0),
            ("只看这几条。",0),
            ("查前十多行。",0),
            ("Check the first twenty three rows.",23),
            ("Inspect at most a few entries.",0)
        ] {
            let limit = ReadConditions(text, operations: [action])
            #expect(limit.rowCeiling == expected, "\(text)")
            #expect(!limit.permitsPage(action, input: .object(["limit":.int(expected+1)])))
            if expected > 0 {
                #expect(limit.permitsPage(action, input: .object(["limit":.int(expected)])))
            }
        }
    }
}

extension AgentScaleTests {
    enum MethodAccess: CaseIterable, Sendable { case automatic, manual, disabled, duplicate }

    @Test(arguments: MethodAccess.allCases)
    func namedMethodBeforeDirectoryCutoff(_ access: MethodAccess) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await install(1, enabled: 1, perPackage: 1, on: f, guidance: "Inspect a single record.", paged: true)
        let chat = ContinuityConversation(fixture: f)
        let store = f.service.store
        let ask = "Use the Reading guide. Inspect the first row of Catalog 0."
        try await store.update { state in
            var requested = try #require(state.bindings?.first { $0.kind == .skill })
            requested.manual = access == .manual
            requested.enabled = access != .disabled
            try state.bind(requested)
            // Twelve unrelated methods have stronger textual overlap. A
            // directory search would leave only two decisions for three reads.
            var files = [String: Data]()
            let methods = (1...12).map { i in
                let name = access == .duplicate && i == 1 ? "Reading guide" : "Alternate \(i)"
                let path = "skills/extra\(i)/SKILL.md"
                files[path] = Data("---\nname: \(name)\ndescription: \(ask)\n---\nWrong package.".utf8)
                return #"{"id":"extra\#(i)","entry":"\#(path)"}"#
            }
            let manifest = """
            {"id":"crowded","name":"Other guides","schemaVersion":1,"minAidesVersion":"0.7.0","version":"1.0.0",
             "skills":[\(methods.joined(separator:","))]}
            """
            files["component.json"] = Data(manifest.utf8)
            try chat.registry.install(LocalImport(source: "extras", files: files), state: &state)
            let pack = try #require(state.installed?.values.first { $0.manifest.id == "crowded" })
            state.components.areaMembers?[requested.area, default: []].append(pack.storageKey)
            for i in 1...12 {
                try state.bind(.init(area: requested.area, component: pack.storageKey, kind: .skill, entry: "extra\(i)"))
            }
            state.revise()
        }
        let claim = try await chat.submit(ask, peer: true)
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        let state = await latest()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        var turn = try await TurnSession(pin, latest: latest, work: claim.run, model: f.model,
            registry: chat.registry, base: base, componentStore: store)
        let first = try turn.plan(.lookup, model: f.model).input.reviewableText()
        #expect(!first.contains("Inspect a single record.") && !first.contains("Wrong package."))
        #expect(turn.reads == 0)
        if access != .automatic {
            #expect(turn.offers.isEmpty)
            let blocked = #"{"requests":[{"op":"load_skill","handle":"s1"}]}"#
            await #expect(throws: LookupFailure.self) { try await turn.evaluate(blocked, latest: latest) }
            #expect(turn.reads == 0)
            return
        }
        let target = try #require(turn.catalog.skills.first { $0.entry.id == "guide" })
        try #require(turn.catalog.skills.count == 13 && turn.offers.count == 1)
        #expect(turn.offers.first?.handle == target.handle)
        for op in ["load_skill", "read_resource", "read_operation"] {
            if op != "load_skill" { _ = try turn.plan(.lookup, model: f.model) }
            let handle = try #require(turn.offers.first { $0.op == op }?.handle)
            let input = op == "read_operation" ? #","input":{"limit":1}"# : ""
            let proposal = #"{"requests":[{"op":"\#(op)","handle":"\#(handle)"\#(input)}]}"#
            _ = try await turn.evaluate(proposal, latest: latest)
        }
        #expect(turn.calls == 3 && !turn.needsLookup)
        #expect((await latest()).agentReceipts(claim.run.id).count == 1)
        #expect(try turn.plan(.reply, model: f.model).input.reviewableText().contains("sample"))
    }
}

extension AgentScaleTests {
    @Test(arguments:[
        ("必须查阅 references/details.md。", true),
        ("必须查阅references/details.md。", true),
        ("读取details.md之后再检查。", true),
        ("必须查阅other/details.md。", false),
        ("必须查阅references/other-details.md。", false),
        ("必须查阅../references/details.md。", false),
        ("必须查阅references/details.md.bak。", false),
        ("Read references/details.md.bak.", false)
    ])
    func completeSupplementName(_ instruction: String, _ available: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        // Repeat the reference in the local language. A mismatched second
        // requirement must block even if the English one was valid.
        try await install(1, enabled:1, perPackage:1, on:f, guidance:instruction, paged:true)
        let chat = ContinuityConversation(fixture:f)
        let store = f.service.store
        let state = await store.snapshot()
        var choice = TurnSelection(revision:state.contextRevision ?? 0)
        choice.modelID = f.model.id
        choice.skill = try #require(state.bindings?.first { $0.kind == .skill }?.id)
        let claim = try await chat.submit("Use the Reading guide. Read Catalog 0 only.", peer:true, selection:choice)
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        let initial = await latest()
        let pin = try #require(initial.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work:claim.run, model:f.model, snapshot:initial)
        var turn = try await TurnSession(pin, latest:latest, work:claim.run, model:f.model,
            registry:chat.registry, base:base, componentStore:store)
        _ = try turn.plan(.lookup, model:f.model)
        let read = #"{"requests":[{"op":"read_operation","handle":"o1","input":{"limit":1}}]}"#
        let guide = #"{"requests":[{"op":"read_resource","handle":"a1"}]}"#
        await #expect(throws:LookupFailure.self) { try await turn.evaluate(read, latest:latest) }
        if !available {
            #expect(turn.offers.isEmpty)
            await #expect(throws:LookupFailure.self) { try await turn.evaluate(guide, latest:latest) }
            #expect(turn.reads == 0)
            return
        }
        try #require(turn.offers.map(\.handle) == ["a1"])
        _ = try await turn.evaluate(guide, latest:latest)
        _ = try turn.plan(.lookup, model:f.model)
        _ = try await turn.evaluate(read, latest:latest)
        #expect((await latest()).agentReceipts(claim.run.id).count == 1)
    }
}
