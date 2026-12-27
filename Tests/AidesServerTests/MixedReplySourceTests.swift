import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct MixedReplySourceTests {
    struct Fixture {
        var state: ServerState
        let source: LookupFixture
        let request: ContextRequest
        let claim: ClaimedReply
        let plan: ContextPlan
        let other: LibraryDocument
        let root: URL

        init(_ root: URL, question: String, csv: String = "day,minutes\nMonday,20\nTuesday,30",
             secondCSV: Bool = false) async throws {
            let f = try LookupFixture(root, question: question, file: "Practice.csv", contents: csv, chooseBoth: true)
            var state = f.state
            let bytes = Data((secondCSV ? "day,minutes\nMonday,5\nTuesday,5" : "Second document.").utf8)
            let other = LibraryDocument(binding: f.first.binding, name: secondCSV ? "Other.csv" : "Notes.md",
                                        digest: LocalImport.digest(bytes), version: 1)
            try bytes.write(to: f.registry.file(other.id))
            state.documents?.append(other)
            var request = f.pin
            request.basis = nil
            request.basisVersion = nil
            request.selection?.documents = [f.first.id, other.id]
            try request.freeze(work: f.work, model: f.model, in: state)
            state.context.requests[request.taskID] = request
            let token = AttemptToken(workspaceID: request.scope.workspaceID, taskID: request.taskID,
                                     attemptID: try #require(request.attemptID))
            let base = try ChatContextPreparation.prepare(work: f.work, model: f.model, snapshot: state)
            var session = try await TurnSession(request, latest: fixedState(state), work: f.work, model: f.model,
                                                registry: f.registry, base: base)
            let plan = try session.plan(.reply, model: f.model)
            try plan.dependencies.validate(request, state: state, registry: f.registry)
            self.state = state
            self.root = root
            self.source = f
            self.request = request
            self.claim = .init(owner: token, run: f.work, reviewModelID: nil)
            self.plan = plan
            self.other = other
        }

        mutating func complete(_ answer: String) throws -> Message {
            let result = CallResult(id: UUID(), output: .init(text: answer, inputTokens: 5, outputTokens: 2))
            try state.reserveCall(result.id, for: claim, purpose: .reply, modelID: source.model.id)
            state.context.calls[result.id]?.dispatchedAt = .now
            let prepared = state.prepareReply(claim: claim, result: result, plan: plan, workspace: root)
            try state.completeReply(claim, model: source.model, result: result, trace: plan.trace, prepared: prepared)
            return try #require(state.app.chats.first?.messages.last)
        }
    }

    @Test func accompanyingNoteDoesNotPoisonHostSumAndRevocationIsLocal() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var fixture = try await Fixture(root, question: "Show a line chart and export CSV. Sum the practice minutes for both days.")
        let reply = try fixture.complete("The fabricated total is 777 minutes.")
        let chat = fixture.claim.chatID
        let device = fixture.request.deviceID
        let original = ChatProjection.$enabled.withValue(true) {
            fixture.state.projectedMessage(reply, chatID: chat, deviceID: device)
        }
        #expect(original.text == "Total for both days is 50 minutes.")
        #expect(original.presentation?.blocks.map(\.kind) == ["markdown", "chart", "file", "citation", "citation"])
        let id = fixture.source.first.id
        fixture.state.documents?.removeAll { $0.id == id }
        let legacy = fixture.state.projectedMessage(reply, chatID: chat, deviceID: device)
        #expect(!legacy.text.contains("50"))
        let denied = ChatProjection.$enabled.withValue(true) {
            fixture.state.projectedMessage(reply, chatID: chat, deviceID: device)
        }
        #expect(denied.presentation?.blocks.filter { $0.kind == "citation" }.count == 1)
        #expect(denied.presentation?.blocks.compactMap(\.artifact).isEmpty == true)
        #expect(denied.presentation?.blocks.first?.text == nil)
        #expect(!denied.text.contains("50") && !denied.text.contains("777"))
    }

    @Test func ambiguousTableDoesNotSupplyAnImplicitTotalOrExport() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var fixture = try await Fixture(root, question: "Export CSV. Sum minutes.", secondCSV: true)
        let reply = try fixture.complete("777")
        #expect(!reply.text.contains("777"))
        #expect(fixture.state.artifacts.isEmpty)
        #expect(reply.presentation?.blocks.filter { $0.kind == "citation" }.count == 2)
    }
}
