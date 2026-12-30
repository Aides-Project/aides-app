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
        #expect(plan.presentationOffer?.kinds.contains("sum") != true)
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
        let clean = try #require(VerifiedReplyTable(csv: "day,minutes,hours\nMonday,0.1,1\nTuesday,0.2,2"))
        #expect(clean.checkedSum(column: "minutes", chinese: false) == "Total for minutes across 2 CSV rows: 0.3.")
        #expect(clean.checkedSum(column: "minutes", chinese: true) == "所选 CSV 的 2 行 minutes 合计 0.3。")
        #expect(clean.checkedSum(column: "hours", chinese: true) == "所选 CSV 的 2 行 hours 合计 3。")
        #expect(clean.checkedSum(column: "分钟", chinese: true) == nil)
        #expect(clean.checkedSum(column: "seconds", chinese: false) == nil)
        let fractional = try #require(VerifiedReplyTable(csv: "day,minutes\nMon,0.11\nTue,0.2"))
        #expect(fractional.checkedSum(column: "minutes", chinese: false)?.contains("0.31") == true)

        // Equal meanings are not equal column identifiers. Never select both
        // columns or silently translate a requested header.
        let bilingual = try #require(VerifiedReplyTable(csv: "day,minutes,分钟\nMon,20,30\nTue,30,60"))
        #expect(bilingual.checkedSum(column: "minutes", chinese: false) == "Total for minutes across 2 CSV rows: 50.")
        #expect(bilingual.checkedSum(column: "分钟", chinese: true) == "所选 CSV 的 2 行 分钟 合计 90。")
        #expect(bilingual.checkedSum(column: "minute", chinese: true) == nil)
    }

    @Test func ambiguousMixedOrIncompleteMeasurementsAreNeverAdded() throws {
        let money = try #require(VerifiedReplyTable(csv: "day,amount,currency\nMon,20,USD\nTue,30,EUR"))
        #expect(money.checkedSum(column: "amount", chinese: false) == nil)
        for csv in ["day,minutes\nMon,20\nTue,", "day,minutes\nMon,NaN\nTue,30",
                    "day,minutes\nMon,2e10\nTue,30", "day,minutes\nMonday,30min\nTue,40",
                    "day,minutes\nMon,20\nTotal,20", "day,minutes\nMon,20\nSubtotal,20",
                    "day,minutes,unit\nMon,20,minutes\nTue,30,hours",
                    "day,minutes,unit\nMon,20,hours\nTue,30,hours",
                    "day,minutes,note\nMon,20,min\nTue,30,hr",
                    "minutes,Minutes\n2,4", "other,minutes\n?,2"] {
            let table = try #require(VerifiedReplyTable(csv: csv))
            #expect(table.checkedSum(column: "minutes", chinese: true) == nil, "\(csv)")
        }
    }

    @Test(arguments: ["-2.09,GBP", "-2.09,EUR", "NaN,GBP", "2e10,GBP", ",GBP", "-2.09,"])
    func moneyProposalPinsOnlyExactSameCurrencyTotals(_ last: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let csv = "day,amount,currency\nMon,10.53,GBP\nTue," + last
        var f = try await MixedReplySourceTests.Fixture(root, question: "Sum amount.", csv: csv)
        let offer = try #require(f.plan.presentationOffer)
        let key = try #require(f.plan.trace.sources.first { $0.location.id == f.source.first.id }?.id)
        let request = offer.header + "\n" + #"""
        {"summary":"Check the calculation.","blocks":[
          {"kind":"sum","source":"\#(key)","payload":{"column":"amount"},"fallback":"999 GBP"}
        ]}
        """#
        let reply = try f.complete(request)
        #expect(reply.text == "Check the calculation.")
        let block = try #require(reply.presentation?.blocks.first)
        #expect(!block.fallback.contains("999") && f.state.artifacts.isEmpty)
        if last == "-2.09,GBP" {
            #expect(block.text == "Total for amount (GBP) across 2 CSV rows: 8.44.")
            #expect(block.kind == "markdown" && block.id.hasPrefix("src1:\(key):"))
            #expect(f.state.canDisplayReplySource(block, chat: f.claim.chatID, task: reply.id, device: f.request.deviceID))
        } else {
            #expect(block.kind == "fallback" && block.text == nil && !block.id.hasPrefix("src1:"))
        }
    }

    @Test func wholeColumnDoesNotClaimATwoDaySubtotalOrAcceptFilters() throws {
        // A complete-column sum can prove its row count, not the number of
        // distinct days. Unsupported scope fields must not be discarded.
        for (csv, total) in [("day,minutes\nMon,20\nTue,30\nWed,40", "Total for minutes across 3 CSV rows: 90."),
                             ("day,minutes\nMon,20\nMon,30", "Total for minutes across 2 CSV rows: 50.")] {
            let table = try #require(VerifiedReplyTable(csv: csv))
            #expect(table.checkedSum(column: "minutes", chinese: false) == total)
        }
        let offer = PresentationOffer(kinds: ["sum"], sources: ["R1"])
        for option in [#""twoDays":true"#, #""groupBy":"day""#, #""filter":{"day":"Mon"}"#, #""limit":2"#] {
            let body = #"{"summary":"Review","blocks":[{"kind":"sum","source":"R1","fallback":"999","payload":{"column":"minutes",\#(option)}}]}"#
            let parsed = PresentationProposal.parse(offer.header + "\n" + body, offer: offer)
            let block = try #require(parsed.blocks.first)
            #expect(block.kind == "fallback" && block.source == nil && !block.fallback.contains("999"))
        }
        for plain in ["Compute the average minutes.", "How do I sum minutes?", "Sum minutes for Monday.",
                      "Sum minutes. Explain your reasoning.", "Sum minutes by category.", "请勿对分钟列求和",
                      "按日期分组对金额列求和", "解释如何计算合计", "Give source code to sum minutes",
                      "Sum minutes and seconds", "What’s the difference?", "Show a line chart and export CSV."] {
            let reply = PresentationProposal.parse(plain, offer: offer)
            #expect(reply.text == plain && reply.isPlainAnswer && reply.blocks.isEmpty)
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
