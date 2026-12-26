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
        let f = try LookupFixture(root, question: "Export CSV", file: "Expenses.csv", contents: "type,n\nBooks,1")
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
