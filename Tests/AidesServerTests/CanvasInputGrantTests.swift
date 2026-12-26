import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct CanvasInputGrantTests {
    private func session(_ f: LookupFixture, export: Bool, state: ServerState) async throws
        -> (TurnSession, ServerState, ClaimedReply) {
        var current = state
        var pin = f.pin
        var selection = TurnSelection(revision: pin.scope.revision)
        selection.modelID = f.model.id
        selection.documents = [f.first.id]
        selection.approved = [f.first.id]
        selection.canvasSummary = .init(documentID: f.first.id, version: f.first.version,
                                         bindingID: f.first.binding, allowExport: export)
        try current.validateSelection(selection, chat: current.app.chats[0], model: f.model)
        pin.selection = selection
        pin.basis = nil
        pin.basisVersion = nil
        try pin.freeze(work: f.work, model: f.model, in: current)
        current.context.requests[f.work.id] = pin
        let base = try ChatContextPreparation.prepare(work: f.work, model: f.model, snapshot: current)
        let turn = try await TurnSession(pin, latest: fixedState(current), work: f.work,
                                         model: f.model, registry: f.registry, base: base)
        let owner = AttemptToken(workspaceID: pin.scope.workspaceID, taskID: f.work.id,
                                 attemptID: try #require(pin.attemptID))
        return (turn, current, ClaimedReply(owner: owner, run: f.work, reviewModelID: nil))
    }

    @Test(arguments: [false, true])
    func summaryFollowsTheDocumentThroughGenerationCommitAndRevocation(export: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let csv = "category,total\nBookGroup,123.75\nBookGroup,2.25\nWalkGroup,4"
        let f = try LookupFixture(root, question: "Make an interactive dashboard from this approved summary.",
                                  file: "HiddenTitle.csv", contents: csv)
        var (turn, state, claim) = try await session(f, export: export, state: f.state)
        #expect(!turn.needsLookup)
        let plan = try turn.plan(.reply, model: f.model)
        let offer = try #require(plan.presentationOffer)
        let key = try #require(plan.canvasInput?.key)
        #expect(offer.kinds.contains("canvas") && offer.sources == [key])
        let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: f.registry)
        try policy.validate(state)
        var retry = plan
        #expect(try retry.trimOptional())
        #expect(retry.presentationOffer == nil && retry.canvasInput == nil)
        for attempt in [plan, retry] {
            let request = try attempt.input.reviewableText()
            #expect(request.contains("Values withheld"))
            for fragment in ["HiddenTitle", "BookGroup", "123.75", "WalkGroup", f.first.binding.uuidString] {
                #expect(!request.contains(fragment))
            }
        }
        let body = #"""
        {"summary":"Filter the totals.","blocks":[
          {"kind":"canvas","source":"\#(key)","fallback":"Untrusted title","payload":{
           "version":1,"title":"Summary","purpose":"Compare","summary":"Select a threshold",
           "interaction":"Drag to filter","controls":[{"id":"n","kind":"slider","label":"Threshold","min":0,"max":100}],
           "initialState":{"n":0,"count":0},
           "script":"if(event)state.n=event.value;state.count=input.rows.filter(row=>row[1]>=state.n).length;return {state};"}}
        ]}
        """#
        let result = CallResult(id: UUID(), output: .init(text: offer.header + "\n" + body, inputTokens: 12, outputTokens: 8))
        try state.reserveCall(result.id, for: claim, purpose: .reply, modelID: f.model.id)
        state.context.calls[result.id]?.dispatchedAt = .now
        let prepared = state.prepareReply(claim: claim, result: result, plan: plan, workspace: root)
        defer { withExtendedLifetime(prepared) {} }
        var stale = state
        stale.context.requests[f.work.id]?.selection?.canvasSummary?.allowExport.toggle()
        #expect(throws: (any Error).self) { try policy.validate(stale) }
        let projection = TrustedReplyProjection(claim: claim, plan: plan, state: state)
        #expect(!projection.isCurrent(claim: claim, trace: plan.trace, state: stale))
        try state.completeReply(claim, model: f.model, result: result, trace: plan.trace, prepared: prepared)
        let message = try #require(state.app.chats.first?.messages.last)
        let ref = try #require(message.presentation?.blocks.first(where: { $0.kind == "canvas" })?.artifact)
        let wire = String(decoding: try JSONEncoder().encode(message), as: UTF8.self)
        #expect(!wire.contains("Untrusted title") && !wire.contains("BookGroup") && !wire.contains("input.rows"))
        let peer = PairedDevice(name: "Second")
        state.app.devices.append(peer)
        func access(_ purpose: ArtifactPurpose) -> ArtifactAccess {
            ArtifactAccess(workspaceID: f.pin.scope.workspaceID, areaID: f.pin.scope.areaID,
                           chatID: f.pin.scope.chatID, messageID: message.id, reference: ref, purpose: purpose)
        }
        let record = try state.requireArtifact(access(.display), deviceID: peer.id)
        #expect(try state.requireArtifact(access(.run), deviceID: peer.id) == record)
        #expect(((try? state.requireArtifact(access(.export), deviceID: peer.id)) != nil) == export)
        let data = try ArtifactFiles(directory: root).read(record)
        let document = try CanvasDocument.decode(data, validators: .standard)
        #expect(document.snapshot.basis == .verified)
        #expect(document.snapshot.input["rows"] == .array([
            .array([.string("BookGroup"), .number(126)]), .array([.string("WalkGroup"), .number(4)])]))
        for purpose in [ArtifactPurpose.copy, .edit, .model, .cite, .saveAs] {
            #expect(throws: (any Error).self) { try state.requireArtifact(access(purpose), deviceID: peer.id) }
        }
        #expect(throws: (any Error).self) { try state.requireArtifact(access(.run), deviceID: UUID()) }
        var expired = state
        expired.components.settings[f.first.binding] = .object(["expires": .number(1)])
        #expect(throws: (any Error).self) { try expired.requireArtifact(access(.run), deviceID: peer.id) }
        expired.pruneUnownedArtifacts()
        #expect(expired.artifacts.isEmpty)
        var withdrawn = state
        withdrawn.app.devices.removeAll { $0.id == f.pin.deviceID }
        #expect(throws: (any Error).self) { try withdrawn.requireArtifact(access(.display), deviceID: peer.id) }
        var archived = state
        archived.app.chats[0].archivedAt = .now
        archived.pruneUnownedArtifacts()
        #expect(archived.artifacts.count == 1)
        #expect(throws: (any Error).self) { try archived.requireArtifact(access(.run), deviceID: peer.id) }
        state.bindings?.removeAll { $0.id == f.first.binding }
        for purpose in [ArtifactPurpose.display, .export, .run] {
            #expect(throws: (any Error).self) { try state.requireArtifact(access(purpose), deviceID: peer.id) }
        }
        state.pruneUnownedArtifacts()
        #expect(state.artifacts.isEmpty)
    }

    @Test func approvalDoesNotFollowMixedOrTransientSources() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try LookupFixture(root, question: "请根据这份汇总制作交互式看板。", file: "合成.csv",
                                  contents: "分类,合计\n学习,4\n运动,6")
        let (initial, state, _) = try await session(f, export: false, state: f.state)
        var turn = initial
        #expect(try turn.plan(.reply, model: f.model).canvasInput != nil)
        #expect(throws: (any Error).self) { try turn.plan(.reply, model: f.model, privateTurn: true) }
        var selection = try #require(turn.request.selection)
        selection.canvasSummary = .init(documentID: f.first.id, version: 2, bindingID: f.first.binding)
        #expect(!state.hasCanvasSelection(selection, chat: state.app.chats[0], model: f.model))
        selection.canvasSummary = .init(documentID: f.first.id, version: 1, bindingID: UUID())
        #expect(!state.hasCanvasSelection(selection, chat: state.app.chats[0], model: f.model))
        selection.record = UUID()
        #expect(selection.scopedCanvasSummary == nil)
        var ordinary = try await f.session()
        #expect(try ordinary.plan(.reply, model: f.model).presentationOffer == nil)
    }

    @Test func refuseExtraColumnsRawDetailsAndMalformedTotals() throws {
        for csv in ["category,total,secret\nA,15,text", "name,total\nAlice,2", "category,total\nA,NaN",
                    "category,total\nA,1e9", "category,total\n/users/test,2", "category,total\nA,1234567890123"] {
            let table = try #require(VerifiedReplyTable(csv: csv))
            #expect(CanvasInputGrant.aggregate(table) == nil)
        }
    }
}
