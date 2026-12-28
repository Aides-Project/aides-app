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
             secondCSV: Bool = false, note: String = "Second document.", forecast: Bool = false) async throws {
            // A report grants both measured inputs together. Don't submit
            // the real request with an unrelated one-file + skill selection
            // before the second document exists.
            let f = try LookupFixture(root, question: question, file: forecast ? "week.csv" : "Practice.csv",
                                      contents: csv, chooseBoth: !forecast)
            var state = f.state
            let bytes = Data((secondCSV ? "day,minutes\nMonday,5\nTuesday,5" : note).utf8)
            let other = LibraryDocument(binding: f.first.binding, name: secondCSV ? "Other.csv" : "Notes.md",
                                        digest: LocalImport.digest(bytes), version: 1)
            try bytes.write(to: f.registry.file(other.id))
            state.documents?.append(other)
            var request = f.pin
            request.basis = nil
            request.basisVersion = nil
            if forecast {
                request.selection = TurnSelection(revision: state.contextRevision ?? 0)
                request.selection?.modelID = f.model.id
            }
            request.selection?.documents = [f.first.id, other.id]
            if forecast {
                request.selection?.approved = [f.first.id, other.id]
                request.selection?.skill = nil
                request.selection?.reportCanvas = .init(documentID: f.first.id, version: f.first.version,
                                                        bindingID: f.first.binding)
            }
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

extension MixedReplySourceTests {
    @Test func tableSelectorsCannotSupplyRowsOrReuseAnUnrelatedSource() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await Fixture(root, question: "Show a table and cite the notes.")
        let offer = try #require(f.plan.presentationOffer)
        let key = try #require(f.plan.trace.sources.first { $0.location.id == f.source.first.id }?.id)
        let note = try #require(f.plan.trace.sources.first { $0.location.id == f.other.id }?.id)
        let body = #"""
        {"summary":"Reading","blocks":[
          {"kind":"table","source":"\#(key)","fallback":"Fake total"},
          {"kind":"table","source":"\#(note)","fallback":"Fake total"},
          {"kind":"table","source":"\#(key)","payload":{"rows":[[999]]},"fallback":"Fake total"},
          {"kind":"citation","source":"R999","fallback":"Fake source"}]}
        """#
        let proposal = PresentationProposal.parse(offer.header + "\n" + body, offer: offer)
        let projection = TrustedReplyProjection(claim: f.claim, plan: f.plan, state: f.state)
        var calls = 0
        let result = try #require(proposal.materialize { block in
            projection.resolveTable(block) { table, id, reference, _ in
                calls += 1
                #expect(table.rows == [["Monday", "20"], ["Tuesday", "30"]])
                return MessageBlock(id: id, kind: "table", fallback: "Checked", payload: .object(["key": .string(reference)]))
            }
        })
        #expect(calls == 1)
        #expect(result.blocks.map(\.kind) == ["table", "fallback", "fallback", "fallback"])
        #expect(result.blocks.allSatisfy { !$0.fallback.contains("Fake") })
    }

    @Test func sourceOnAnotherAttemptDoesNotUnlockPinnedContent() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var f = try await Fixture(root, question: "Sum minutes.")
        let message = try f.complete("777")
        let block = try #require(message.presentation?.blocks.first)
        #expect(f.state.canDisplayReplySource(block, chat: f.claim.chatID, task: message.id, device: f.request.deviceID))
        f.state.context.requests[message.id]?.attemptID = UUID()
        #expect(!f.state.canDisplayReplySource(block, chat: f.claim.chatID, task: message.id, device: f.request.deviceID))
    }
}

extension MixedReplySourceTests {
    @Test(arguments: ["zh", "en"])
    func weeklyOutputsUseTheSameMeasuredInput(_ language: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/ReadingBaseline")
        let prompts = try JSONDecoder().decode([String: String].self,
            from: Data(contentsOf: files.appending(path: "requests.json")))
        let csv = try String(contentsOf: files.appending(path: "week.csv"), encoding: .utf8)
        let note = try String(contentsOf: files.appending(path: "notes.md"), encoding: .utf8)
        var f = try await Fixture(root, question: try #require(prompts[language]), csv: csv, note: note, forecast: true)
        let message = try f.complete("Invented result 999")
        let chat = f.claim.chatID
        let device = f.request.deviceID
        let reply = ChatProjection.$enabled.withValue(true) {
            f.state.projectedMessage(message, chatID: chat, deviceID: device)
        }
        #expect(reply.text.contains("280") && reply.text.contains("40") && reply.text.contains("110"))
        let blocks = try #require(reply.presentation?.blocks)
        #expect(blocks.filter { $0.kind == "math" }.count == 2)
        #expect(blocks.contains { $0.kind == "code" && $0.text?.contains("25, 40, 55, 20, 30, 65, 45") == true })
        #expect(blocks.contains { $0.kind == "mermaid" })
        #expect(blocks.contains { $0.text?.contains("海雾散了") == true })
        #expect(blocks.allSatisfy { !$0.fallback.contains("999") })
        let store = ArtifactFiles(directory: root)
        let canvas = try #require(blocks.first { $0.kind == "canvas" }?.artifact)
        let scope = f.request.scope
        let run = ArtifactAccess(workspaceID: scope.workspaceID, areaID: scope.areaID, chatID: chat,
                                 messageID: message.id, reference: canvas, purpose: .run)
        let export = ArtifactAccess(workspaceID: scope.workspaceID, areaID: scope.areaID, chatID: chat,
                                    messageID: message.id, reference: canvas, purpose: .export)
        let work = try f.state.requireArtifact(run, deviceID: device)
        #expect(work.format == .canvas)
        #expect(throws: (any Error).self) { try f.state.requireArtifact(export, deviceID: device) }
        let program = String(decoding: try store.read(work), as: UTF8.self)
        #expect(!program.contains("海雾散了") && !program.contains("第四章") && !program.contains("Invented result"))
        let details = try #require(blocks.first { $0.kind == "table" })
        let rows = try #require(f.state.artifacts.values.first { $0.ref == details.artifact })
        #expect(rows.format == .csv && rows.sha256 == details.payload?["sha256"]?.stringValue)
        #expect(try store.read(rows) == VerifiedReplyTable(csv: csv)?.csv)
        #expect(details.payload?["rows"] == nil)
        let chart = try #require(f.state.artifacts.values.first { $0.format == .chart })
        let report = try #require(f.state.artifacts.values.first { $0.format == .markdown })
        #expect(try ChatChart.decode(store.read(chart)).points.map(\.y) == [25, 40, 55, 20, 30, 65, 45])
        #expect(try String(decoding: store.read(report), as: UTF8.self).contains(reply.text))
        let other = f.other.id
        f.state.documents?.removeAll { $0.id == other }
        let redacted = ChatProjection.$enabled.withValue(true) {
            f.state.projectedMessage(message, chatID: chat, deviceID: device)
        }
        #expect(redacted.text == reply.text)
        #expect(redacted.presentation?.blocks.contains { $0.text?.contains("海雾散了") == true } == false)
        #expect(redacted.presentation?.blocks.contains { $0.kind == "math" } == true)
        f.state.context.requests[message.id]?.attemptID = UUID()
        for ref in blocks.compactMap(\.artifact) {
            let access = ArtifactAccess(workspaceID: scope.workspaceID, areaID: scope.areaID, chatID: chat,
                                        messageID: message.id, reference: ref, purpose: .display)
            #expect(throws: (any Error).self) { try f.state.requireArtifact(access, deviceID: device) }
        }
    }
}

extension MixedReplySourceTests {
    @Test func alteredRecordsDistinguishZeroFromUnreportedReadings() async throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/ReadingBaseline/week.csv")
        let text = try String(contentsOf: file, encoding: .utf8)
        for missing in [false, true] {
            let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let csv = missing ? text.split(separator: "\n").dropLast().joined(separator: "\n")
                : text.replacingOccurrences(of: ",45", with: ",0")
            var f = try await Fixture(root, question: "给我一份阅读周报，附上均值公式和明细。", csv: csv)
            let message = try f.complete("999")
            #expect(message.text.contains("235"))
            #expect(!message.text.contains("999"))
            let blocks = try #require(message.presentation?.blocks)
            if missing {
                #expect(message.text.contains("缺少") && !message.text.contains("33.57"))
                #expect(!blocks.contains { $0.kind == "math" })
                #expect(!blocks.contains { $0.id.hasSuffix(":groups") })
            } else {
                #expect(message.text.contains("33.57"))
                #expect(blocks.contains { $0.kind == "math" && $0.text?.contains("235") == true })
                #expect(blocks.contains { $0.id.hasSuffix(":groups") && $0.text?.contains("65") == true })
            }
        }
    }
}

extension MixedReplySourceTests {
    @Test func twoExplicitTablesKeepIndependentArtifactsAndRevokeJustOne() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var f = try await Fixture(root, question: "Show both tables as a table.", secondCSV: true)
        let offer = try #require(f.plan.presentationOffer)
        let first = try #require(f.plan.trace.sources.first { $0.location.id == f.source.first.id }?.id)
        let second = try #require(f.plan.trace.sources.first { $0.location.id == f.other.id }?.id)
        let reply = try f.complete(offer.header + "\n" + #"""
        {"summary":"Measurements","blocks":[
          {"kind":"table","source":"\#(second)","fallback":"Fake"},
          {"kind":"markdown","text":"Comparison"},
          {"kind":"table","source":"\#(first)","fallback":"Fake"}]}
        """#)
        let tables = try #require(reply.presentation?.blocks.filter { $0.kind == "table" })
        #expect(tables.compactMap { $0.payload?["key"]?.stringValue } == [second, first])
        #expect(Set(tables.compactMap { $0.artifact?.id }).count == 2)
        let revokedID = f.other.id
        f.state.documents?.removeAll { $0.id == revokedID }
        let projected = ChatProjection.$enabled.withValue(true) {
            f.state.projectedMessage(reply, chatID: f.claim.chatID, deviceID: f.request.deviceID)
        }
        let remaining = try #require(projected.presentation?.blocks)
        #expect(remaining.prefix(3).map(\.kind) == ["fallback", "markdown", "table"])
        #expect(remaining.first?.artifact == nil && remaining.first?.payload == nil)
        let kept = try #require(tables.last?.artifact)
        #expect(remaining.compactMap(\.artifact) == [kept])
    }
}

extension MixedReplySourceTests {
    @Test func forecastRequestAloneNeverGrantsInputUse() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/ReadingBaseline/week.csv")
        let csv = try String(contentsOf: file, encoding: .utf8)
        var f = try await Fixture(root, question: "写一份阅读周报，展示每日明细，并试算下周的阅读计划。", csv: csv)
        let reply = try f.complete("Reply")
        let blocks = try #require(reply.presentation?.blocks)
        #expect(blocks.contains { $0.kind == "table" })
        #expect(blocks.contains { $0.kind == "fallback" && $0.fallback.contains("试算") })
        #expect(!blocks.contains { $0.kind == "canvas" })
        #expect(!f.state.artifacts.values.contains { $0.format == .canvas })
    }
}
