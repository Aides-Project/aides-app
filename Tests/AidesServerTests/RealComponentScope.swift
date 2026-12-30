#if DEBUG
import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

extension RealComponentFixture {
    enum ScopeCase: String, CaseIterable {
        case twinAmbiguous, twinPicked, twinWrong, revoked, rebound, afterRead, chosen, wrongTable, missing
    }

    struct ScopeTrace: Encodable {
        let id: String
        let question: String
        let selected: Bool
        var skillLoaded = false
        var planned = false
        var firstCount = 0
        var outcome = "not-offered"
        var records = [String]()
        var answer = [String]()
        var expected = [String]()
        var staleDispatchRejected: Bool?
        var problems = [String]()
    }

    func alternateDataset(_ primary: Enabled) async throws -> UUID {
        let pkg = primary.package
        let created = try await manage("createDataset",["installation":.string(primary.key),"entry":.string(pkg.rawValue),
            "area":.id(area.id),"name":.string(pkg.label)])
        let dataset = try created.identifier("dataset")
        try #require(dataset != primary.dataset)
        let binding = ComponentBinding(area:area.id,component:primary.key,kind:.connector,entry:pkg.rawValue)
        try await service.store.update { state in
            let package = try #require(state.installed?[primary.key])
            let save = try #require(package.definition(binding)?["operations"]?.list.first { $0["id"] == .string("save") })
            var data = try #require(state.components.datasets[dataset])
            var twin = try #require(pkg.records[0].objectValue)
            twin["id"] = .string("OTHER")
            let records = CJ.object(["records":.array([.object(twin)]),"revision":.int(data.revision)])
            try ComponentSchema.check(records,try #require(save["input"]))
            _ = try data.perform(try #require(save["execution"]),input:records,effects:Set(save["effects"]?.strings ?? []),
                                 installation:try #require(package.installation))
            try data.validate()
            state.components.datasets[dataset] = data
            state.revise()
        }
        return dataset
    }

    func link(_ primary: Enabled, to dataset: UUID, replace: Bool) async throws -> UUID {
        var fields: [String:CJ] = ["installation":.string(primary.key),"entry":.string(primary.package.rawValue),
            "area":.id(area.id),"kind":.string("connector"),"name":.string(primary.package.label),
            "dataset":.id(dataset),"operations":.array([.string("list")])]
        if replace {
            let old = try #require((await service.store.snapshot()).bindings?.first { $0.id == primary.connector })
            fields["id"] = .id(old.id)
            fields["version"] = .int(old.version)
        }
        try await manage("bind",["binding":.object(fields)])
        let state = await service.store.snapshot()
        let bound = try #require(state.bindings?.first { state.components.settings[$0.id]?["dataset"]?.uuid == dataset })
        try #require((bound.id == primary.connector) == replace)
        return bound.id
    }

    func scope(_ scenario: ScopeCase, primary: Enabled) async throws -> ScopeTrace {
        let pkg = primary.package
        let source = primary.connector
        let store = service.store
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        let twins = [.twinAmbiguous,.twinPicked,.twinWrong].contains(scenario)
        let twoTables = [.chosen,.wrongTable,.missing,.revoked].contains(scenario)
        let explicit = scenario != .missing
        var approved = explicit ? [source] : []
        var target = source
        var replacement: UUID?
        if twins || scenario == .rebound {
            let other = try await alternateDataset(primary)
            if twins {
                let second = try await link(primary,to:other,replace:false)
                if scenario == .twinWrong { target = second }
                if scenario == .twinAmbiguous { approved.append(second) }
            } else { replacement = other }
        }
        if twoTables {
            let other = try await install(pkg == .tasks ? .notes : .tasks)
            if scenario == .missing || scenario == .wrongTable { target = other.connector }
        }
        if scenario == .missing { try await manage("remove",["binding":.id(source)]) }
        let text = "In Workshop, follow the selected skill. Check the entry titled Kite in Aides \(pkg.label)."
        var trace = ScopeTrace(id:pkg.rawValue + "." + scenario.rawValue,question:text,selected:explicit)
        if [.twinPicked,.chosen,.afterRead].contains(scenario) { trace.expected = [pkg.titles[0]] }
        let claim: ClaimedReply
        do {
            claim = try await submit(text,skill:primary.skill,approved:approved)
        } catch let error as StorageError where scenario == .missing {
            guard error.errorDescription?.contains("Selected skill is unavailable") == true else { throw error }
            trace.outcome = "admission-denied"
            return trace
        }
        let state = await latest()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work:claim.run,model:model,snapshot:state)
        var turn = try await TurnSession(pin,latest:latest,work:claim.run,model:model,registry:registry,base:base,
                                         componentStore:store,componentHost:service.host)
        guard turn.needsLookup else {
            if !trace.expected.isEmpty { trace.problems.append("selected source missing") }
            let reply = try turn.plan(.reply,model:model)
            #expect(Page.from(reply.input.blocks).isEmpty && state.agentReceipts(claim.run.id).isEmpty)
            return trace
        }
        let lookup = try turn.plan(.lookup,model:model)
        let marker = pkg == .tasks ? "Confirm the Area, source, account and list." : "Ask which source, Area and account the user means."
        trace.skillLoaded = lookup.input.blocks.contains { $0.text.contains(marker) }
        if !trace.skillLoaded { trace.problems.append("skill missing before read") }
        let op = turn.catalog.operations.first { $0.binding.id == target && $0.id == "list" }
        let offer = op.flatMap { candidate in turn.offers.first { $0.op == "read_operation" && $0.handle.hasPrefix(candidate.handle + "-") } }
        trace.firstCount = turn.offers.filter { $0.op == "read_operation" }.count
        trace.planned = offer != nil
        if [.revoked,.rebound,.afterRead].contains(scenario) && offer == nil {
            trace.problems.append("source missing before permission change")
            return trace
        }
        if scenario == .revoked { try await manage("remove",["binding":.id(source)]) }
        if let replacement { _ = try await link(primary,to:replacement,replace:true) }
        if let handle = offer?.handle {
            let input: [String:CJ] = ["limit":.int(1),"filter":.object(["title":.string("Kite")])]
            do {
                _ = try await turn.evaluate(Self.proposal(handle,input),latest:latest)
                trace.outcome = "evaluated"
            } catch LookupFailure.invalidResponse {
                trace.outcome = "rejected"
                try await turn.fallback(after:.invalidResponse,latest:latest)
            } catch is StorageError where scenario == .revoked || scenario == .rebound {
                trace.outcome = "stale-source"
            }
        }
        let observed = await latest()
        for (_,value) in observed.agentReceipts(claim.run.id) {
            if value["binding"]?.uuid != source { trace.problems.append("other binding read") }
            let page = try AppJSON.decoder().decode(Page.self,from:Data(value.field("preview").utf8))
            #expect(page.ids.isEmpty && page.items.allSatisfy { $0.objectValue?.count == 1 })
            trace.records += page.titles
        }
        let reply = try turn.plan(.reply,model:model)
        trace.answer = Page.from(reply.input.blocks).flatMap(\.titles)
        if scenario == .afterRead {
            let policy = DispatchPolicy(claim:claim,model:model,plan:reply,registry:registry)
            try policy.validate(observed)
            try policy.validateMaterial(observed)
            try await manage("remove",["binding":.id(source)])
            let changed = await latest()
            do {
                try policy.validate(changed)
                try policy.validateMaterial(changed)
                trace.staleDispatchRejected = false
                trace.problems.append("stale dispatch allowed")
            } catch { trace.staleDispatchRejected = true }
        }
        if trace.records != trace.expected { trace.problems.append("unexpected records") }
        if trace.answer != trace.expected { trace.problems.append("unexpected answer context") }
        return trace
    }
}

extension RealComponentTests {
    @Test func bindingScope() async throws {
        for pkg in RealComponentFixture.Package.allCases {
            for scenario in RealComponentFixture.ScopeCase.allCases {
                do {
                    try await RealComponentFixture.isolated { f in
                        let item = try await f.install(pkg)
                        let report = try await f.scope(scenario,primary:item)
                        try RealComponentFixture.emit(report)
                        #expect(report.problems.isEmpty, "\(report.id) \(report.problems)")
                    }
                } catch {
                    Issue.record("\(pkg.rawValue) \(scenario.rawValue): \(error)")
                }
            }
        }
    }

    // Identity projection only. The real Tasks and Notes storage adapters have no
    // account field. A synthetic, detached metadata snapshot cannot issue a read.
    @Test func sameNameAccounts() async throws {
        try await RealComponentFixture.isolated { f in
            let tasks = try await f.install(.tasks)
            var state = await f.service.store.snapshot()
            let first = UUID(), second = UUID()
            for id in [first,second] {
                state.components.connections[id] = .object(["id":.id(id),"installation":.string(tasks.key),
                    "name":.string("Workshop"),"origin":.string("https://example.invalid"),"entry":.string("googletasksagent")])
            }
            state.reconcileAccounts()
            try state.validateAccounts()
            let a = try #require(state.accounts.links[first]?.account)
            let b = try #require(state.accounts.links[second]?.account)
            #expect(a != b)
            #expect(try #require(state.connectionLabel(first)) != #require(state.connectionLabel(second)))
            state.accounts.identities[a]?.paused = true
            #expect(state.accountState(first) == .paused)
            #expect(state.accountState(second) != .paused)
            state.components.connections[first] = nil
            state.reconcileAccounts()
            try state.validateAccounts()
            #expect(state.accountState(first) == .disconnected)
            #expect(state.accounts.links[second]?.account == b)
            #expect((await f.service.store.snapshot()).components.connections.isEmpty)
        }
    }
}
#endif
