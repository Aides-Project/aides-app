import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct TrustedReplyProjectionTests {
    private func claim(_ fixture: LookupFixture) throws -> ClaimedReply {
        let pin = fixture.pin
        let owner = AttemptToken(workspaceID: pin.scope.workspaceID, taskID: pin.taskID,
                                 attemptID: try #require(pin.attemptID))
        return ClaimedReply(owner: owner, run: fixture.work, reviewModelID: nil)
    }

    @Test func selectedDocumentProducesActualChartAndCSVThenRevocationDeniesBoth() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let contents = "month,category,amount\nJan,books,7\nFeb,books,8\nMar,books,10"
        let f = try LookupFixture(root, question: "Show a line chart and export CSV.", file: "PrivateName.csv",
                                  contents: contents, chooseBoth: true)
        let claim = try claim(f)
        var turn = try await f.session()
        var plan = try turn.plan(.reply, model: f.model)
        plan.selectPresentation(for: f.model)
        let offer = try #require(plan.presentationOffer)
        let key = try #require(plan.trace.sources.first(where: { $0.location.id == f.first.id })?.id)
        #expect(offer.kinds.isSuperset(of: ["chart","file","citation"]) && offer.sources.contains(key))
        let body = #"""
        {"summary":"Spending rose.","blocks":[
          {"kind":"markdown","text":"Spending rose."},
          {"kind":"chart","source":"\#(key)","fallback":"Fake claims","payload":{"kind":"line","title":"Fake title"}},
          {"kind":"file","source":"\#(key)","fallback":"Fake.csv"},
          {"kind":"citation","source":"\#(key)","fallback":"Fake reference"}
        ]}
        """#
        let result = CallResult(id: UUID(), output: .init(text: offer.header + "\n" + body, inputTokens: 12, outputTokens: 8))
        var state = f.state
        try state.reserveCall(result.id, for: claim, purpose: .reply, modelID: f.model.id)
        state.context.calls[result.id]?.dispatchedAt = .now
        try plan.dependencies.validate(f.pin, state: state, registry: f.registry)
        let readCount = f.audit.opened.count
        let prepared = state.prepareReply(claim: claim, result: result, plan: plan, workspace: root)
        defer { withExtendedLifetime(prepared) {} }
        try state.completeReply(claim, model: f.model, result: result, trace: plan.trace, prepared: prepared)
        let blocks = try #require(state.app.chats[0].messages.last?.presentation?.blocks)
        #expect(blocks.map(\.kind) == ["markdown","chart","file","citation"])
        #expect(blocks.last?.payload?["key"] == .string(key))
        let wire = String(decoding: try JSONEncoder().encode(blocks), as: UTF8.self)
        #expect(!wire.contains("Fake") && !wire.contains("PrivateName") && !wire.contains("books"))
        #expect(state.artifacts.count == 2 && f.audit.opened.count == readCount)
        let second = PairedDevice(name: "Second")
        state.app.devices.append(second)
        var revoked = state
        revoked.bindings?.removeAll { $0.id == f.first.binding }
        let files = ArtifactFiles(directory: root)
        for record in state.artifacts.values {
            #expect(record.source == .document(documentID: f.first.id, version: f.first.version))
            let data = try files.read(record)
            if record.format == .chart {
                let chart = try ChatChart.decode(data)
                #expect(!chart.sample && chart.points.map(\.y) == [7,8,10])
            } else {
                #expect(record.format == .csv)
                #expect(VerifiedReplyTable(csv: String(decoding: data, as: UTF8.self))?.rows ==
                        VerifiedReplyTable(csv: contents)?.rows)
            }
            let access = ArtifactAccess(workspaceID: record.workspaceID, areaID: record.areaID, chatID: record.chatID,
                                        messageID: record.messageID, reference: record.ref, purpose: .display)
            #expect(try state.requireArtifact(access, deviceID: second.id) == record)
            #expect(throws: (any Error).self) { try revoked.requireArtifact(access, deviceID: second.id) }
            #expect(throws: (any Error).self) { try state.requireArtifact(access, deviceID: UUID()) }
        }
    }

    @Test func textReplyGetsRealCitationButCannotPromoteAnExcerptOrSurviveTrim() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try LookupFixture(root, question: "Read the project archive and export CSV", file: "Expenses.csv", contents: "type,n\nBooks,1")
        var turn = try await f.session()
        _ = try turn.plan(.lookup, model: f.model)
        _ = try await turn.consume(#"{"requests":[{"op":"search_resources","handle":"r1","query":"Books"}]}"#,
                                   latest: fixedState(f.state))
        var plan = try turn.plan(.reply, model: f.model)
        plan.selectPresentation(for: f.model)
        let key = try #require(plan.trace.sources.first?.id)
        let claim = try claim(f)
        let projection = TrustedReplyProjection(claim: claim, plan: plan, state: f.state)
        let citations = projection.remaining(excluding: [])
        #expect(citations.count == 1 && citations.first?.payload?["key"] == .string(key))
        #expect(projection.remaining(excluding: citations).isEmpty)
        #expect(projection.attachment(.init(id:"b1", kind:"file", fallback:"Fake", source:key)) == nil)
        #expect(projection.resolve(.init(id:"b2", kind:"citation", fallback:"Fake", source:"R999")) == nil)
        #expect(projection.resolve(.init(id:"b3", kind:"command", fallback:"Fake", source:key)) == nil)
        var stale = f.state
        stale.context.requests[f.work.id]?.attemptID = UUID()
        #expect(!projection.isCurrent(claim: claim, trace: plan.trace, state: stale))
        var trace = plan.trace
        trace.sources.removeAll()
        #expect(!projection.isCurrent(claim: claim, trace: trace, state: f.state))
    }
}

extension TrustedReplyProjectionTests {
    enum StorageRead: CaseIterable, Sendable { case ordinary, unselected, column, totals, messageOnly }

    @Test(arguments: StorageRead.allCases)
    func actualStorageLookupCarriesItsOwnRevisionAndOperationIdentity(_ scenario: StorageRead) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = root.appending(path: "fixture")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: ComponentTests.library, to: library)
        let connector = #"""
        {"datasets":[{"id":"counts","name":"Counts","version":1,"collections":[{"id":"rows","schema":{
           "type":"object","properties":{"day":{"type":"string"},"count":{"type":"integer"}}}}]}],
         "operations":[
           {"id":"list","name":"Check counts","input":{"type":"object"},"output":{"type":"object"},
            "execution":{"adapter":"storage","action":"list","collection":"rows"},
            "effects":["read"],"availability":["agent","view"]},
           {"id":"totals","name":"Daily totals","input":{"type":"object","properties":{"groupBy":{"type":"string"}}},
            "output":{"type":"object"},"execution":{"adapter":"storage","action":"summary","collection":"rows","field":"count"},
            "effects":["read"],"availability":["agent","view"]}
         ]}
        """#
        try Data(connector.utf8).write(to: library.appending(path: "connector/documents.json"))
        let fixture = try LookupFixture(root, question: "Check counts and show a bar chart.", library: library,
                                        messageOnly: scenario == .messageOnly)
        let claim = try claim(fixture)
        var state = fixture.state
        state.documents = []
        let binding = try #require(state.bindings?.first { $0.kind == .connector })
        let package = try #require(state.installed?[binding.component])
        let schema = try #require(package.definition(binding)?["datasets"]?.list.first)
        var data = ComponentDataset(area: binding.area, name: "Counts", definition: schema, manager: package.installation)
        data.records["rows"] = [.object(["id":.string("private-id"), "day":.string("MondayBW47"), "count":.number(17)])]
        state.components.datasets[data.id] = data
        state.components.settings[binding.id] = .object(["dataset": .id(data.id), "name": .string("Local fixture"),
                                                          "operations": .array([.string("list"),.string("totals")])])
        var request = fixture.pin
        let selected = scenario == .column || scenario == .totals
        if selected { request.selection?.approved = [binding.id] }
        if scenario == .ordinary { request.selection = nil }
        request.basis = nil
        request.basisVersion = nil
        try request.freeze(work: fixture.work, model: fixture.model, in: state)
        state.context.requests[request.taskID] = request
        let store = try StateStore(directory: root, defaultState: state)
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        let base = try ChatContextPreparation.prepare(work: fixture.work, model: fixture.model, snapshot: state)
        var turn = try await TurnSession(request, latest: latest, work: fixture.work, model: fixture.model,
                                         registry: fixture.registry, base: base, componentStore: store)
        if scenario == .messageOnly {
            #expect(!turn.needsLookup && turn.catalog.operations.isEmpty && request.basis?.operationGrants == nil)
            #expect(throws: StorageError.self) { try turn.plan(.lookup, model: fixture.model) }
            let forged = #"{"requests":[{"op":"read_operation","handle":"o1","input":{}}]}"#
            await #expect(throws: LookupFailure.self) { try await turn.evaluate(forged, latest: latest) }
            #expect((await latest()).agentReceipts(request.taskID).isEmpty)
            return
        }
        let menu = try turn.plan(.lookup, model: fixture.model).input.reviewableText()
        #expect(!menu.contains("private-id") && !menu.contains("MondayBW47"))
        #expect((await latest()).agentReceipts(request.taskID).isEmpty)
        #expect(request.basis?.permitsAreaTool(binding.id) == true)
        #expect((request.basis?.selectedConnectors ?? []) == (selected ? [binding.id] : []))
        var invalid = turn
        let unknown = #"{"requests":[{"op":"read_operation","handle":"o999","input":{}}]}"#
        await #expect(throws: LookupFailure.self) { try await invalid.evaluate(unknown, latest: latest) }
        #expect((await latest()).agentReceipts(request.taskID).isEmpty)
        let offered = turn.offers.filter { $0.op == "read_operation" }
        let title = scenario == .totals ? "Daily totals" : "Check counts"
        let handle = try #require(offered.first { $0.name.contains(title) }?.handle)
        let read = scenario != .totals
            ? #"{"requests":[{"op":"read_operation","handle":"\#(handle)","column":"count","input":{}}]}"#
            : #"{"requests":[{"op":"read_operation","handle":"\#(handle)","input":{"groupBy":"day"}}]}"#
        let observed = try await turn.evaluate(read, latest: latest)
        #expect(observed.gained && observed.verified == 1)
        var plan = try turn.plan(.reply, model: fixture.model)
        plan.selectPresentation(for: fixture.model)
        let key = try #require(plan.trace.sources.first { $0.location.id == binding.id }?.id)
        let projection = TrustedReplyProjection(claim: claim, plan: plan, state: await latest())
        let block = PresentationProposal.Block(id: "b1", kind: "chart", fallback: "Wrong title",
            payload: .object(["kind":.string("bar"), "title":.string("Wrong title")]), source: key)
        let evidence = try #require(plan.input.blocks.first { $0.citation == key }?.text)
        #expect(!evidence.contains("private-id"))
        if scenario != .totals {
            // A single column remains citable but cannot supply a second axis.
            let page = try ComponentJSONDocument.decode(Data(evidence.utf8), path: "column")
            #expect(page["items"] == .array([.object(["count": .int(17)])]))
            #expect(projection.resolve(.init(id:"b3", kind:"citation", fallback:"Counts", source:key)) != nil)
            #expect(projection.attachment(block) == nil)
            return
        }
        let attachment = try #require(projection.attachment(block))
        #expect(try ChatChart.decode(attachment.data).points.first?.y == 17)
        #expect(!String(decoding: attachment.data, as: UTF8.self).contains("private-id"))
        #expect(projection.attachment(.init(id:"b2", kind:"file", fallback:"Fake", source:key)) == nil)
        guard case let .component(installationID, bindingID, operationID) = attachment.source else {
            Issue.record("Missing authority")
            return
        }
        state = await latest()
        #expect(projection.isCurrent(claim: claim, trace: plan.trace, state: state))
        state.context.traces[request.taskID] = plan.trace
        state.transitionRun(at: 0, to: .completed)
        func available(_ state: ServerState, _ operation: UUID) -> Bool {
            state.canDisplayComponentArtifact(installationID: installationID, bindingID: bindingID, operationID: operation,
                                              task: request.taskID, device: request.deviceID)
        }
        #expect(available(state, operationID))
        #expect(!available(state, UUID()))
        state.components.datasets[data.id]?.revision += 1
        #expect(!available(state, operationID))
    }
}

extension TrustedReplyProjectionTests {
    @Test func selectedCSVRequiresEveryFittedPassageBeforeAssembly() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let lines = (1...90).map { "Synthetic observation \($0),\($0)" }
        let content = (["Label,Number"] + lines).joined(separator: "\n")
        let f = try LookupFixture(root, question: "Export CSV.", file: "Counts.csv", contents: content, chooseBoth: true)
        var turn = try await f.session()
        var plan = try turn.plan(.reply, model: f.model)
        plan.selectPresentation(for: f.model)
        let keys = plan.trace.sources.filter { $0.location.id == f.first.id }.map(\.id)
        #expect(keys.count > 1)
        let claim = try claim(f)
        let file = PresentationProposal.Block(id: "b1", kind:"file", fallback:"CSV", source: keys.first)
        let projection = TrustedReplyProjection(claim: claim, plan: plan, state: f.state)
        let attachment = try #require(projection.attachment(file))
        #expect(VerifiedReplyTable(csv: String(decoding: attachment.data, as: UTF8.self))?.rows.count == lines.count)
        plan.trace.sources.removeAll { $0.id == keys.last }
        let partial = TrustedReplyProjection(claim: claim, plan: plan, state: f.state)
        #expect(partial.attachment(file) == nil)
    }
}

extension TrustedReplyProjectionTests {
    @Test func plainRepliesKeepCitationsWithoutCreatingOutputs() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try LookupFixture(root, question: "给我折线图，并导出 CSV", file: "Daily.csv",
                                  contents: "day,count\nMonday,5\nTuesday,8", chooseBoth: true)
        var turn = try await f.session()
        var plan = try turn.plan(.reply, model: f.model)
        plan.selectPresentation(for: f.model)
        let claim = try claim(f)
        let answer = "周二比周一多 3。"
        for (raw, expected) in [(answer, ["markdown","citation"]),
                                ("AIDES-PRESENTATION/1 stale\n{}", ["markdown","citation"])] {
            let result = CallResult(id: UUID(), output: .init(text: raw, inputTokens: 8, outputTokens: 5))
            var state = f.state
            try state.reserveCall(result.id, for: claim, purpose: .reply, modelID: f.model.id)
            state.context.calls[result.id]?.dispatchedAt = .now
            let prepared = state.prepareReply(claim: claim, result: result, plan: plan, workspace: root)
            defer { withExtendedLifetime(prepared) {} }
            try state.completeReply(claim, model: f.model, result: result, trace: plan.trace, prepared: prepared)
            let blocks = try #require(state.app.chats[0].messages.last?.presentation?.blocks)
            #expect(blocks.map(\.kind) == expected)
            if raw == answer {
                #expect(blocks.first?.text == answer && state.artifacts.isEmpty)
            } else {
                #expect(state.artifacts.isEmpty)
            }
        }
    }
}
