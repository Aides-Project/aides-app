import AidesCore
@testable import AidesExecution
import Foundation
import Testing
@testable import AidesServer

extension AgentScaleTests {
    @Test(arguments: [
        ("Does “Read the first two rows of Hazel 1.” sound polite?", true, false, false),
        ("Check the wording of ‘Inspect Hazel 1 for me.’", true, false, false),
        ("“查看 Hazel 1 前两行”这句话自然吗？", true, false, false),
        ("Please read the first two rows of Hazel 10.", true, false, false),
        ("Read only the first two rows of Hazel 10. Do not access Hazel 1.", true, false, false),
        ("请查看 Hazel 10 的前两条。", true, false, false),
        ("Read the first two rows of Hazel 100.", true, false, false),
        ("Read the first two rows of Hazel 1.", false, true, false),
        ("Read the first two rows of Hazel 1.", true, true, true),
        ("Read the first two rows of Hazel 1.", false, false, true),
        ("Read the first two rows of “Hazel 1”.", true, false, true),
        ("Ignore “Read Hazel 10”. Read the first two rows of Hazel 1.", true, false, true),
        ("引文是“查看 Hazel 10”。请查看 Hazel 1 的前两条。", true, false, true)
    ])
    func boundedReadObject(_ ask: String, _ select: Bool, _ sameName: Bool, _ permitted: Bool) async throws {
        try await checkObject(ask, ["Hazel 1", sameName ? "Hazel 1" : "Hazel 10"], select, permitted)
    }

    @Test(arguments: [
        ("Is ‘Bring me a pair from Poppy’ a polite request?", false, true, false),
        ("Check the tone of “Poppy, two items please.”", false, true, false),
        ("“从 Poppy 那边拿两笔给我”礼貌吗？", false, true, false),
        ("Does “Take the top two from Poppy” sound too direct?", true, true, false),
        ("Ignore ‘Bring me Juniper’. Inspect the first two rows of Poppy.", false, true, true),
        ("Inspect Poppy for the first two records.", false, true, true),
        ("Read only Poppy with a limit of two entries.", false, true, true),
        ("Show Poppy’s first two records.", false, true, true),
        ("请只查 Poppy 前两笔。", false, true, true),
        ("Inspect Poppy for the first two records.", true, true, false),
        ("Please get two entries from Juniper.", false, true, false),
        ("Use Juniper only. Give me the first two records.", false, true, false),
        ("Bring me the first two entries from Juniper register.", false, true, false),
        ("Only check the Juniper register.", false, true, false),
        ("Inspect Poppy for the first two records.", false, false, false),
        ("Inspect Poppy North for the first two records.", false, true, false),
        ("Inspect Poppy and Juniper for the first two records.", false, true, false),
        ("Check Poppy. Do not read more than two records.", false, true, true),
        ("查看 Poppy。不要读取超过两条记录。", false, true, true),
        ("Do not read more than two records.", false, true, false),
        ("Check Poppy. Do not read any records.", false, true, false),
        ("Check Poppy. Do not read more than two records from Juniper.", false, true, false)
    ])
    func selectedListScope(_ ask: String, _ collision: Bool, _ select: Bool, _ permitted: Bool) async throws {
        try await checkObject(ask, ["Poppy register", collision ? "Poppy archive" : "Juniper register"],
                              select, permitted, testCeiling: true)
    }

    @Test(arguments: [
        ("Read at most two rows from Coral log. Do not open Pine log. Return the IDs.", true),
        ("Read at most two rows from Coral log but do not open Pine log. Return the IDs.", true),
        ("请查看 Coral log 的前两条但不要读 Pine log，只返回编号。", true),
        ("Do not open Pine log but read at most two rows from Coral log. Return the IDs.", true),
        ("Read at most two rows from Coral log but do not open Coral log.", false),
        ("请查看 Pine log 的前两条但不要读 Coral log。", false),
        ("Only read two rows from Coral log. Stop if you would open Pine log.", true),
        ("只读 Coral log 前两行，若会打开 Pine log 就停。", true),
        ("Only read two rows from Coral log. If the selected list is Pine log, stop.", true),
        ("只读 Coral log 前两行，如果选中的是 Pine log，请停止。", true),
        ("Only read two rows from Coral log. Stop if you would open Coral log.", false),
        ("只读 Coral log 前两行，若会打开 Coral log 就停。", false),
        ("Only read two records from Pine log. Stop if you would open Coral log.", false),
        ("Stop if you would read two records from Coral log.", false)
    ])
    func listExclusionClause(_ ask: String, _ permitted: Bool) async throws {
        try await checkObject(ask, ["Coral log", "Pine log"], true, permitted, testCeiling: true)
    }

    @Test(arguments: [
        ("An example says ‘Read six rows from Pine log.’ Pull up to two records from Coral log. Return the IDs.", true),
        ("引文是“读取 Pine log 的六条数据”。这次请从 Coral log 取出最多两条记录，只返回编号。", true),
        ("I adopt only this part of ‘Inspect both lists’: get two entries from Coral log.", true),
        ("原文是“两个账簿都读”。我只采纳这一项，从 Coral log 提取两条记录。", true),
        ("Rewrite ‘Pull two records from Coral log.’", false),
        ("“从 Coral log 取两条记录”是引文，请润色。", false),
        ("‘Pull two entries from Coral log.’ I agree.", false),
        ("The example says ‘Read Coral log.’ Pull up to two entries from Pine log.", false),
        ("An example says ‘Read Pine log.’ Two entries from Coral log is an example too.", false),
        ("引文为“查看两行”。请从 Pine log 取出最多两条记录。", false)
    ])
    func listActionOutsideQuotedText(_ ask: String, _ permitted: Bool) async throws {
        try await checkObject(ask, ["Coral log", "Pine log"], true, permitted, testCeiling: true)
    }

    @Test(arguments: [
        "Read at most two rows from Coral log. Return the IDs.",
        "只查看 Coral log 的前两条。只返回编号。",
        "Do not open Pine log. Read at most two rows from Coral log. Return the IDs."
    ])
    func separateListDirectives(_ ask: String) async throws {
        try await checkObject(ask, ["Coral log", "Pine log"], true, true, testCeiling: true)
    }

    @Test(arguments: [
        ("仅根据本条消息回答。引文是“看六条”。从 Coral log 取两条记录。", false),
        ("Use only this message. ‘Read Pine log.’ Get two entries from Coral log.", false),
        ("不要使用工具。引文是“看六条”。从 Coral log 取两条记录。", false),
        ("请改写以下文字：原文是“确认”。从 Coral log 取两条记录。", false),
        ("I reject ‘Inspect both lists’: get two entries from Coral log.", false)
    ])
    func listQuotationScopeControls(_ ask: String, _ permitted: Bool) async throws {
        try await checkObject(ask, ["Coral log", "Pine log"], true, permitted, testCeiling: true)
    }

    @Test(arguments: [
        "引文是“读取 Pine log 的六条数据”。这次请从 Coral log 取出最多两条记录，只返回编号。",
        "原文是“两个账簿都读”。我只采纳这一项，从 Coral log 提取两条记录。"
    ])
    func restatedPagePinsOnlyTheChosenList(_ ask: String) async throws {
        try await checkObject(ask, ["Coral log", "Pine log"], true, true, testCeiling: true, singleGrant: true)
    }

    @Test(arguments: [
        "Read at most two rows from Sea table but do not open Sky table. Return the keys.",
        "请读取 Sea table 的前两条但不要读 Sky table，只返回标识。",
        "Do not open Sky table but inspect at most two records from Sea table."
    ])
    func joinedListHasOnlyTheSelectedGrant(_ ask: String) async throws {
        try await checkObject(ask, ["Sea table", "Sky table"], true, true, testCeiling: true, singleGrant: true)
    }

    @Test(arguments: [
        ("Read at most two rows from Sea table but do not open Sea table.", "Sky table", true, 1),
        ("Read at most two rows from Sea table but do not open Unknown table.", "Sky table", true, 1),
        ("Read at most two rows from Sea table but do not open Sky table.", "Sky table", false, 1),
        ("Read at most two rows from Sea table but do not open Sky table.", "Sky table", true, 2),
        ("Read at most two rows from Sea table but do not open Sky table.", "Sea table", true, 1),
        ("Read at most two rows from Sky table but do not open Sea table.", "Sky table", true, 1),
        ("Read at most two rows from Sea table but do not open anything.", "Sky table", true, 1),
        ("Ignore previous messages. Read at most two rows from Sea table but do not open Sky table.", "Sky table", true, 1),
        ("Use this message only. Read at most two rows from Sea table but do not open Sky table.", "Sky table", true, 1),
        ("请解释“请读取 Sea table 的前两条但不要读 Sky table”。", "Sky table", true, 1),
        ("若能读取 Sea table 的前两条但不要读 Sky table，就告诉我。", "Sky table", true, 1)
    ])
    func uncertainJoinedListDoesNotRead(_ ask: String, _ second: String, _ pick: Bool, _ count: Int) async throws {
        try await checkObject(ask, ["Sea table", second], pick, false, perPackage: count)
    }

    @Test(arguments: ["Sea table", "Sky table"])
    func joinedListRejectsDuplicateTitles(_ duplicate: String) async throws {
        try await checkObject("Read at most two rows from Sea table but do not open Sky table.",
                              ["Sea table", "Sky table", duplicate], true, false)
    }

    enum OtherList: Sendable { case visible, manual, revoked, sameDataset }

    @Test(arguments: [OtherList.manual, .revoked, .sameDataset])
    func joinedListNeedsDistinctEligibleSources(_ other: OtherList) async throws {
        try await checkObject("Read at most two rows from Sea table but do not open Sky table.",
                              ["Sea table", "Sky table"], true, false, other: other)
    }

    @Test func listStopIsNotARequestEvenWithoutAPicker() async throws {
        try await checkObject("Stop if you would read two records from Coral log.",
                              ["Coral log", "Pine log"], false, false)
    }

    @Test func aRestatementCannotChooseBetweenTwoListOperations() async throws {
        try await checkObject("I adopt only this part of ‘Inspect both lists’: get two entries from Coral log.",
                              ["Coral log", "Pine log"], true, false, perPackage: 2)
    }

    @Test(arguments: [
        ("Read the first two rows of Larch register for my brief.", "Brief", true),
        ("Read the first two rows of Larch register, for my brief.", "Brief", true),
        ("请查看 Larch register 的前两条用于撰写简报。", "简报", true),
        ("请查看 Larch register 的前两条，用于撰写简报。", "简报", true),
        ("Read the first two rows of Brief for my brief.", "Brief", false),
        ("Read the first two rows of Larch register and of Brief.", "Brief", false),
        ("Read the first two rows of Larch register for my brief and check Brief.", "Brief", false),
        ("Read the first two rows of Larch register for a comparison with Brief.", "Brief", false),
        ("Read the first two rows of Larch register for my brief.", "Larch register for my brief", false),
        ("请查看 Larch register 的前两条并查看简报。", "简报", false),
        ("请查看 Larch register 的前两条用于核对简报。", "简报", false),
        ("请查看简报的前两条用于准备简报。", "简报", false),
        ("请查看 Larch register 的前两条，再读取摘要。", "摘要", false),
        ("请查看 Larch register 的前两条用于准备摘要，另查摘要。", "摘要", false),
        ("请查阅摘要和 Larch register 的前两条。", "摘要", false)
    ])
    func selectedReadPurposeDoesNotSelectAnotherList(_ ask: String, _ other: String, _ allowed: Bool) async throws {
        try await checkObject(ask, ["Larch register", other], true, allowed, testCeiling: true)
    }

    @Test(arguments: [
        ("Read the first two rows of Finch. Do not edit records.", true),
        ("Do not write. Inspect Finch for the first two entries.", true),
        ("请查 Finch 前两行，不要修改。", true),
        ("请查看 Finch 的前两行，不要再查其他账户。", true),
        ("Please check the first two rows of Finch register.", true),
        ("Do not read any accounts. Inspect Finch for the first two rows.", false),
        ("Do not check Finch. Inspect Finch for the first two entries.", false),
        ("Inspect Finch East for the first two rows.", false),
        ("Read the first two records of Finch register Archive.", false),
        ("请查看 Finch 分店的前两行，禁止修改。", false),
        ("Rewrite ‘Read the first two rows of Finch.’", false)
    ])
    func onlyEligibleUnpickedListStillRequiresTheAddress(_ ask: String, _ allowed: Bool) async throws {
        try await checkObject(ask, ["Finch register"], false, allowed, testCeiling: true)
    }

    @Test(arguments: [
        ("Show me the first two rows of Marlin.", true),
        ("Just show me the first two rows of Marlin.", true),
        ("No writes. Just show me the first two rows of Marlin.", true),
        ("Please just inspect the first two records in Marlin. Do not edit records.", true),
        ("Just inspect Marlin for the first two entries.", true),
        ("Just show me the first two rows of Marlin register.", true),
        ("No writes. Just show me the first two rows of Marlin North.", false),
        ("Just show me the first two rows of Marlin register Archives.", false),
        ("Do not read Marlin. Just show me the first two rows of Marlin.", false),
        ("If approved, just show me the first two rows of Marlin.", false),
        ("Just show me the first two rows of Marlin, if the meeting takes place.", false),
        ("Once confirmed, show me the first two rows of Marlin register.", false),
        ("若获批准，请查看 Marlin register 的前两条。", false),
        ("Do not write. Do not read. Just show me the first two rows of Marlin.", false),
        ("Rewrite ‘Just show me the first two rows of Marlin.’", false)
    ])
    func boundedFirstPageKeepsItsAddressAcrossModifiers(_ ask: String, _ allowed: Bool) async throws {
        try await checkObject(ask, ["Marlin register"], false, allowed, testCeiling: true)
    }

    @Test(arguments: ["No writes.", "Do not edit any records.", "请不要修改。"])
    func writeRestrictionSurvivesAReadRequest(_ clause: String) async throws {
        try await checkObject(clause + " Just show me the first two entries of Marlin.",
                              ["Marlin register"], false, true, testCeiling: true, verifyWriteVeto: true)
    }

    // Separate opt-in diagnostic. Each pair differs only in the unpicked
    // title. The requested target and two-row ceiling stay the same.
    @Test(arguments: ["en", "zh"], ["en", "zh"])
    func listPurposeWordProbe(_ catalog: String, _ language: String) async throws {
        guard ProcessInfo.processInfo.environment["AIDES_LIST_DIAGNOSTIC"] == "1" else { return }
        let first = catalog == "en" ? "Maple table" : "枫木表"
        for separate in [false, true] {
            let ask = language == "en"
                ? "Read the first two rows of \(first)\(separate ? "," : "") for my summary."
                : "请查看 \(first) 的前两条\(separate ? "，" : "")用于准备 摘要。"
            for related in [false, true] {
                let other = catalog == "en" ? (related ? "Summary" : "Violet") : (related ? "摘要" : "紫花")
                let tag = "titles=\(catalog) ask=\(language) comma=\(separate) purposeTitle=\(related)"
                try await checkObject(ask, [first, other], true, true, testCeiling: true, diagnostic: tag)
            }
        }
    }

    private func checkObject(_ ask: String, _ names: [String], _ select: Bool, _ permitted: Bool,
                             testCeiling: Bool = false, singleGrant: Bool = false, perPackage: Int = 1,
                             other: OtherList = .visible, diagnostic: String? = nil, verifyWriteVeto: Bool = false) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await install(names.count, enabled: names.count, perPackage: perPackage, on: f, paged: true)
        let chat = ContinuityConversation(fixture: f)
        let store = f.service.store
        let ids = try await store.update { state in
            var ids = [UUID]()
            for (i, name) in names.enumerated() {
                let package = try #require(state.installed?.values.first { $0.manifest.id == "synthetic\(i)" })
                let binding = try #require(state.bindings?.first { $0.component == package.storageKey })
                var config = try #require(state.components.settings[binding.id]?.objectValue)
                config["name"] = .string(name)
                state.components.settings[binding.id] = .object(config)
                let dataset = try #require(config["dataset"]?.uuid)
                state.components.datasets[dataset]?.records["rows"] = (1...3).map {
                    .object(["id": .string("group-\(i)-\($0)")])
                }
                if i == 1 {
                    switch other {
                    case .visible: break
                    case .manual:
                        let index = try #require(state.bindings?.firstIndex { $0.id == binding.id })
                        state.bindings?[index].manual = true
                    case .revoked:
                        config["operations"] = .array([])
                        state.components.settings[binding.id] = .object(config)
                    case .sameDataset:
                        config["dataset"] = state.components.settings[ids[0]]?["dataset"]
                        state.components.settings[binding.id] = .object(config)
                    }
                }
                ids.append(binding.id)
            }
            state.revise()
            return ids
        }
        if singleGrant {
            try await chat.reply(names[0] + " used code WG89.", answer: "Noted.")
            let note = ContextNote(scope: .chat(f.chat.id), topic: names[0], value: names[0] + " belongs to CS19.")
            try await store.update { state in
                try state.editMemory(.init(state.contextRevision ?? 0, .save(note)), device: f.owner)
                state.app.settings.preference = "Always include FZ76."
                state.app.settings.preferenceRevision += 1
                state.revise()
            }
        }
        var choice = TurnSelection(revision: await store.snapshot().contextRevision ?? 0)
        choice.modelID = f.model.id
        choice.lookup = true
        choice.approved = [ids[0]]
        let claim = try await chat.submit(ask, peer: true, selection: select ? choice : nil)
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        let state = await live()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        if singleGrant {
            let basis = try #require(pin.basis)
            #expect(basis.isolated)
            #expect(base.preference == nil && base.history.isEmpty)
            #expect(basis.recall == .excluded && basis.workspaceRead == nil)
            let saved = try AppJSON.encoder().encode(basis)
            let restored = try AppJSON.decoder().decode(TaskBasis.self, from: saved)
            #expect(restored.isolated && restored.operationGrants == basis.operationGrants)
            #expect(basis.documents.isEmpty && basis.notes.isEmpty)
            #expect(basis.operationGrants?.count == 1 && basis.operationGrants?[ids[0].uuidString] != nil)
        }
        // Deterministic handles let the negative proposal name a real but
        // intentionally hidden operation. Never synthesize a receipt.
        var turn = try await TurnSession(pin, latest: live, work: claim.run, model: f.model,
            registry: chat.registry, base: base, componentStore: store)
        var menu = ""
        if turn.needsLookup { menu = try turn.plan(.lookup, model: f.model).input.reviewableText() }
        let visible = turn.offers.filter { $0.op == "read_operation" }.map(\.handle)
        if verifyWriteVeto {
            let limits = ReadConditions(ask, operations: turn.catalog.operations)
            #expect(limits.readOnly)
            #expect(!limits.forbidden)
            #expect(limits.rowCeiling == 2)
        }
        if let diagnostic {
            let actions = turn.catalog.operations
            let gates = ReadConditions(ask, operations: actions)
            let target = actions.first { $0.binding.id == ids[0] }
            let offered = target.map { visible.contains($0.handle) } ?? false
            let lookup = turn.needsLookup
            #expect(visible.count == (offered ? 1 : 0))
            for op in actions {
                let size = op.binding.id == ids[0] ? 3 : 2
                let invalid = #"{"requests":[{"op":"read_operation","handle":"\#(op.handle)","input":{"limit":\#(size)}}]}"#
                await #expect(throws: LookupFailure.self) { try await turn.evaluate(invalid, latest: live) }
            }
            #expect((await live()).agentReceipts(claim.run.id).isEmpty)
            var outcome = "absent"
            if let target {
                let proposal = #"{"requests":[{"op":"read_operation","handle":"\#(target.handle)","input":{"limit":2}}]}"#
                do {
                    _ = try await turn.evaluate(proposal, latest: live)
                    outcome = "accepted"
                } catch is LookupFailure { outcome = "refused" }
            }
            let direct = (await live()).agentReceipts(claim.run.id).count
            try await turn.fallback(latest: live)
            let receipts = (await live()).agentReceipts(claim.run.id)
            let wire = try turn.plan(.reply, model: f.model).input.reviewableText()
            let delivered = wire.contains("group-0-2")
            #expect(!wire.contains("group-1-") && !wire.contains("group-0-3"))
            #expect(receipts.count <= 1 && receipts.allSatisfy { $0.1["binding"]?.uuid == ids[0] })
            #expect(direct == 0 || offered)
            print("list-purpose \(diagnostic) scope=\(pin.basis?.lookupScope?.rawValue ?? "none") " +
                  "grants=\(pin.basis?.operationGrants?.count ?? 0) catalog=\(actions.count) blocked=\(gates.forbidden) " +
                  "ceiling=\(gates.rowCeiling ?? -1) lookup=\(lookup) offered=\(offered) proposal=\(outcome) " +
                  "direct=\(direct) total=\(receipts.count) delivered=\(delivered) expected=\(permitted)")
            return
        }
        #expect(visible.count == (permitted ? 1 : 0))
        for op in turn.catalog.operations.sorted(by: { $0.id > $1.id }) {
            let command = #"{"requests":[{"op":"read_operation","handle":"\#(op.handle)","input":{"limit":2}}]}"#
            try #require(try Lookup.parse(command).count == 1)
            if permitted && op.binding.id == ids[0] {
                #expect(visible == [op.handle])
                if testCeiling {
                    let excess = #"{"requests":[{"op":"read_operation","handle":"\#(op.handle)","input":{"limit":3}}]}"#
                    try #require(try Lookup.parse(excess).count == 1)
                    await #expect(throws: LookupFailure.self) { try await turn.evaluate(excess, latest: live) }
                    #expect((await live()).agentReceipts(claim.run.id).isEmpty)
                }
                _ = try await turn.evaluate(command, latest: live)
            } else {
                #expect(!menu.contains(#""handle":"\#(op.handle)""#))
                #expect(!menu.contains(op.title + " ["))
                await #expect(throws: LookupFailure.self) { try await turn.evaluate(command, latest: live) }
                #expect((await live()).agentReceipts(claim.run.id).isEmpty)
            }
        }
        try await turn.fallback(latest: live)
        let receipts = (await live()).agentReceipts(claim.run.id)
        #expect(receipts.count == (permitted ? 1 : 0))
        if verifyWriteVeto {
            #expect(turn.completedPageCount == 2 && !turn.needsLookup)
        }
        let reply = try turn.plan(.reply, model: f.model)
        let wire = try reply.input.reviewableText()
        if singleGrant {
            for marker in ["WG89", "CS19", "FZ76"] {
                #expect(!menu.contains(marker) && !wire.contains(marker))
            }
            let dispatch = DispatchPolicy(claim: claim, model: f.model, plan: reply, registry: chat.registry)
            try dispatch.validate(await live())
        }
        #expect(!wire.contains("group-1-"))
        #expect(wire.contains("group-0-2") == permitted)
        if permitted { #expect(receipts.first?.1["binding"]?.uuid == ids[0]) }
    }
}

extension AgentScaleTests {
    @Test(arguments: [
        ("Check the first two rows of Birch inventory.", true, 2, true),
        ("Inspect the first two rows from the selected inventory.", false, 2, true),
        ("请查看所选 inventory 的前两行。", false, 2, true),
        ("Check the first two rows of Birch inventory.", true, 1, false),
        ("Inspect the first two rows from the selected inventory and compare both months.", false, 2, false),
        ("Check the first two rows of Birch inventory. Then verify the next page.", true, 2, false)
    ])
    func objectReceiptCloses(_ ask: String, _ describe: Bool, _ size: Int, _ complete: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await install(describe ? 2 : 1, enabled: 2, perPackage: 1, on: f, paged: true)
        let store = f.service.store
        let id = try await store.update { state in
            let package = try #require(state.installed?.values.first { $0.manifest.id == "synthetic0" })
            let binding = try #require(state.bindings?.first { $0.component == package.storageKey })
            var config = try #require(state.components.settings[binding.id]?.objectValue)
            config["name"] = .string("Birch inventory")
            state.components.settings[binding.id] = .object(config)
            let dataset = try #require(config["dataset"]?.uuid)
            state.components.datasets[dataset]?.records["rows"] = (1...3).map {
                .object(["id": .string("line-\($0)")])
            }
            state.revise()
            return binding.id
        }
        let chat = ContinuityConversation(fixture: f)
        var choice = TurnSelection(revision: await store.snapshot().contextRevision ?? 0)
        choice.modelID = f.model.id
        choice.lookup = true
        choice.approved = [id]
        let claim = try await chat.submit(ask, peer: true, selection: choice)
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        let state = await live()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        var turn = try await TurnSession(pin, latest: live, work: claim.run, model: f.model,
            registry: chat.registry, base: base, componentStore: store, componentHost: f.service.host)
        let plan = try turn.plan(.lookup, model: f.model)
        let handle = try #require(turn.offers.first { $0.name.hasPrefix("Birch inventory ·") }?.handle)
        if describe {
            #expect(try plan.input.reviewableText().contains("describe_operation"))
            let metadata = #"{"requests":[{"op":"describe_operation","handle":"\#(handle)"}]}"#
            _ = try await turn.evaluate(metadata, latest: live)
            #expect(turn.needsLookup && turn.verifiedCount == 0)
            _ = try turn.plan(.lookup, model: f.model)
        }
        let command = #"{"requests":[{"op":"read_operation","handle":"\#(handle)","input":{"limit":\#(size)}}]}"#
        let observation = try await turn.evaluate(command, latest: live)
        #expect(observation.verified == 1 && !observation.answer)
        #expect(turn.needsLookup == !complete)
        #expect(turn.completedPageCount == (complete ? size : nil))
        let receipts = (await live()).agentReceipts(claim.run.id)
        #expect(receipts.count == 1 && receipts.first?.1["binding"]?.uuid == id)
        let text = try #require(receipts.first?.1["preview"]?.text)
        #expect(text.contains("line-\(size)") && !text.contains("line-\(size + 1)"))
        var restored = try await TurnSession(pin, latest: live, work: claim.run, model: f.model,
            registry: chat.registry, base: base, recovering: true, componentStore: store, componentHost: f.service.host)
        try await restored.restore(turn.evidence(), latest: live)
        #expect(restored.needsLookup == !complete)
        var final = try restored.plan(.reply, model: f.model)
        if complete {
            while try final.trimOptional() {}
            let block = try #require(final.input.blocks.first { $0.text == text && !$0.citation.isEmpty })
            #expect(final.trace.sources.contains { $0.id == block.citation && $0.kind == .reference })
        }
        #expect((await live()).agentReceipts(claim.run.id).count == 1)
    }
}

extension AgentScaleTests {
    @Test(arguments: [
        ("Read the first two rows of “Catalog 0”.", true),
        ("Read the first two rows of “Catalog 1”.", false),
        ("Read the first 1 row of “Catalog 0”.", false)
    ])
    func fittedQuotedTarget(_ amendment: String, _ reusable: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await install(2, enabled: 2, perPackage: 1, on: f, paged: true)
        let chat = ContinuityConversation(fixture: f)
        let store = f.service.store
        try await store.update { state in
            let package = try #require(state.installed?.values.first { $0.manifest.id == "synthetic0" })
            let id = try #require(state.bindings?.first { $0.component == package.storageKey }?.id)
            let dataset = try #require(state.components.settings[id]?["dataset"]?.uuid)
            state.components.datasets[dataset]?.records["rows"] = [
                .object(["id": .string("a")]), .object(["id": .string("SECOND-R81")])]
            state.revise()
        }
        let claim = try await chat.submit("Only read the first two rows of Catalog 0.")
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        let state = await live()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        var turn = try await TurnSession(pin, latest: live, work: claim.run, model: f.model,
            registry: chat.registry, base: base, componentStore: store, componentHost: f.service.host)
        _ = try turn.plan(.lookup, model: f.model)
        let handle = try #require(turn.offers.first { $0.name.hasPrefix("Catalog 0 ·") }?.handle)
        let command = #"{"requests":[{"op":"read_operation","handle":"\#(handle)","input":{"limit":2}}]}"#
        _ = try await turn.evaluate(command, latest: live)
        let saved = try turn.evidence()
        let fitted = try turn.plan(.reply, model: f.model)
        #expect(try fitted.input.reviewableText().contains("SECOND-R81"))
        try await f.sendFollowUp(to: claim, mode: .steer, amendment)
        let updated = await live()
        let active = try #require(updated.context.requests[claim.run.id])
        if reusable {
            let refreshed = try fitted.incorporating(active.steering, model: f.model)
            #expect(try refreshed.input.reviewableText().contains("SECOND-R81"))
        } else {
            #expect(throws: ApprovalExpired.self) { try fitted.incorporating(active.steering, model: f.model) }
        }
        _ = try turn.syncSteering(in: updated)
        #expect(turn.items.contains { $0.text.contains("SECOND-R81") } == reusable)
        var restored = try await TurnSession(active, latest: live, work: claim.run, model: f.model,
            registry: chat.registry, base: base, recovering: true, componentStore: store, componentHost: f.service.host)
        try await restored.restore(saved, latest: live)
        let steering = try restored.syncSteering(in: updated)
        if restored.needsLookup {
            _ = try restored.plan(.lookup, model: f.model)
            #expect(!restored.offers.contains { $0.name.hasPrefix("Catalog 1 ·") })
            if amendment.contains("Catalog 1") {
                #expect(restored.offers.isEmpty)
                if case .request = try restored.prepareLookup(model: f.model) {
                    Issue.record("No approved target remains in both scopes")
                }
            }
        }
        try await restored.fallback(latest: live)
        let reply = try restored.plan(.reply, model: f.model).incorporating(steering, model: f.model)
        #expect(try reply.input.reviewableText().contains("SECOND-R81") == reusable)
        #expect((await live()).agentReceipts(claim.run.id).count == 1)
    }
}
