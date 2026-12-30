import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct VerifiedCSVSumTests {
    @Test func unselectedOrMissingCSVNeverSuppliesAVerifiedSum() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try LookupFixture(root, question: "Sum minutes.", file: "Unknown.csv",
                                  contents: "day,minutes\nMonday,20\nTuesday,30")
        var turn = try await f.session()
        var plan = try turn.plan(.reply, model: f.model)
        plan.selectPresentation(for: f.model)
        #expect(plan.presentationOffer?.sources.isEmpty != false)
        #expect(f.audit.opened.isEmpty)
    }

    @Test(arguments: ["Sum the practice minutes for both days.", "请导出明细，计算两天共练习几分钟。", "Do not add the columns."])
    func plainTextStaysProseAndRevokedEvidenceCannotBeAdopted(_ question: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try LookupFixture(root, question: question, file: "Practice.csv",
                                  contents: "day,minutes\nMonday,20\nTuesday,30", chooseBoth: true)
        let owner = AttemptToken(workspaceID: f.pin.scope.workspaceID, taskID: f.pin.taskID,
                                 attemptID: try #require(f.pin.attemptID))
        let claim = ClaimedReply(owner: owner, run: f.work, reviewModelID: nil)
        var turn = try await f.session()
        var plan = try turn.plan(.reply, model: f.model)
        plan.selectPresentation(for: f.model)
        let result = CallResult(id: UUID(), output: .init(text:"两天共练习了20分钟。", inputTokens: 5, outputTokens: 8))
        let prepared = f.state.prepareReply(claim: claim, result: result, plan: plan, workspace: root)
        defer { withExtendedLifetime(prepared) {} }
        #expect(prepared.validatedText(claim: claim, trace: plan.trace, state: f.state) == result.output.text)
        var revoked = f.state
        revoked.bindings?.removeAll { $0.id == f.first.binding }
        #expect(prepared.validatedText(claim: claim, trace: plan.trace, state: revoked) != result.output.text)
        #expect(prepared.validatedText(claim: claim, trace: .init(), state: f.state) != result.output.text)
    }

    @Test func exactColumnOnlyWithoutGuessingUnitsOrRoundingValues() throws {
        let clean = try #require(VerifiedReplyTable(csv:"day,minutes\nMon,0.11\nTue,0.2"))
        #expect(clean.checkedSum(column:"minutes", chinese:false)?.contains("0.31") == true)
        #expect(clean.checkedSum(column:"分钟", chinese:true) == nil)
        for csv in ["day,minutes\nMon,2\nTue,", "day,minutes\nMon,20\nSubtotal,20",
                    "unit,minutes\nminutes,20\nhours,20", "minutes,Minutes\n2,4", "other,minutes\n?,2"] {
            let table = try #require(VerifiedReplyTable(csv:csv))
            #expect(table.checkedSum(column:"minutes", chinese:true) == nil)
        }
    }

    @Test(arguments: ["minutes", "wrong", "forged", "another"])
    func aProposalCanOnlyNameAnExistingColumnAndASingleSelectedTable(_ selector: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var f = try await MixedReplySourceTests.Fixture(root, question:"Review my selection.")
        let offer = try #require(f.plan.presentationOffer)
        let document = selector == "another" ? f.other.id : f.source.first.id
        let key = try #require(f.plan.trace.sources.first { $0.location.id == document }?.id)
        let payload = selector == "forged" ? #"{"column":"minutes","total":999}"#
            : #"{"column":"\#(selector == "wrong" ? "wrong" : "minutes")"}"#
        let request = offer.header + "\n" + #"{"summary":"Held separate","blocks":[{"kind":"sum","source":"\#(key)","fallback":"999","payload":\#(payload)}]}"#
        let reply = try f.complete(request)
        #expect(reply.text == "Held separate")
        let block = try #require(reply.presentation?.blocks.first)
        #expect(!block.fallback.contains("999") && f.state.artifacts.isEmpty)
        if selector == "minutes" {
            #expect(block.text?.contains("50") == true && block.id.hasPrefix("src1:\(key):"))
            let chat = f.claim.chatID
            #expect(f.state.canDisplayReplySource(block, chat: chat, task: reply.id, device: f.request.deviceID))
            f.state.documents?.removeAll { $0.id == document }
            #expect(!f.state.canDisplayReplySource(block, chat: chat, task: reply.id, device: f.request.deviceID))
        } else {
            #expect(block.kind == "fallback" && block.text == nil)
        }
    }
}
