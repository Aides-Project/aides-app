#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

@Suite(.serialized, .enabled(if: RealComponentFixture.enabled))
struct SubagentAPITests {
    /// Only the mock transport sees these bytes. It receives exactly the
    /// non-streaming OpenAI body. Dedicated grants retain their output cap.
    private static func instructions(_ body: Data, fixed: Bool = true) throws -> String {
        let fields = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let instructions = try #require(fields["instructions"] as? String)
        let lookup = Flagship.Frame.isLookup(instructions) || instructions.contains("Read-only subagent")
            || instructions.contains("Subagent coordinator")
        let purpose: ContextPurpose = lookup ? .lookup : .reply
        if fixed { #expect(fields["max_output_tokens"] as? Int == purpose.outputLimit) }
        else { #expect(fields["max_output_tokens"] == nil) }
        #expect(fields["store"] as? Bool == false)
        #expect(fields["model"] as? String == "gpt-6.3-astra")
        #expect(fields["stream"] == nil && fields["reasoning"] == nil)
        return instructions
    }

    enum Scope: CaseIterable, Sendable { case ordinary, lookup, messageOnly }

    @Test(arguments: [true, false], Scope.allCases)
    func completedEnvelopeAndLengthStop(_ complete: Bool, scope: Scope) async throws {
        let envelope = complete
            ? #"{"status":"completed","output":[{"type":"reasoning"},{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Good morning!"}]}],"usage":{"input_tokens":83,"output_tokens":11,"output_tokens_details":{"reasoning_tokens":7}}}"#
            : #"{"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Unfinished partial reply"}]}],"usage":{"input_tokens":83,"output_tokens":2048,"output_tokens_details":{"reasoning_tokens":2044}}}"#
        let data = Data((" \n" + envelope + "\n").utf8)
        let receipt = try JSONDecoder().decode(SubagentAPI.Receipt.self, from: data)
        #expect(receipt.providerStatus == (complete ? "completed" : "incomplete"))
        #expect(receipt.incompleteReason == (complete ? nil : "max_output_tokens"))
        #expect(receipt.usage?.output_tokens_details?.reasoning_tokens == (complete ? 7 : 2044))
        #expect(try SubagentAPI.Reply.json(data).payload().body == data)
        // noLookup alone omits the selection. Only messageOnly excludes
        // the two installed, eligible Area bindings from the frozen menu.
        let isolated = scope == .messageOnly
        let report = try await SubagentFixture.observe("Hello", grants: "none", solo: true, clock: .init(),
            billing: .openai, noLookup: scope != .lookup, messageOnly: isolated, setup: { fixture, claim in
                let state = await fixture.service.store.snapshot()
                let pin = try #require(state.context.requests[claim.run.id])
                let basis = try #require(pin.basis)
                #expect((pin.selection == nil) == (scope == .ordinary))
                #expect(!pin.permitsSubagents && basis.selectedConnectors == nil)
                let connectors = (state.bindings ?? []).filter {
                    $0.kind == .connector && $0.area == fixture.area.id && $0.enabled && $0.eligible
                }
                try #require(connectors.count == RealComponentFixture.Package.allCases.count)
                for binding in connectors {
                    #expect(basis.permitsAreaTool(binding.id) == !isolated)
                }
            }) { body, _ in
            let rules = try Self.instructions(body, fixed: isolated)
            #expect(!rules.contains("\"spawn\""))
            if Flagship.Frame.isLookup(rules) {
                try #require(!isolated)
                return .text(#"{"action":"answer"}"#)
            }
            return .json(data)
        }
        let expected: [ContextPurpose] = isolated ? [.reply] : [.lookup, .reply]
        #expect(report.calls.map(\.purpose) == expected)
        #expect(report.calls.allSatisfy { $0.subagent == nil })
        #expect(report.events.allSatisfy { $0.subagents == nil })
        #expect(report.receipts.isEmpty)
        #expect(report.status == (complete ? .completed : .failed))
        #expect(report.answer == (complete ? "Good morning!" : nil))
        if complete {
            let answer = try #require(report.calls.last)
            #expect(answer.purpose == .reply)
            #expect(answer.inputTokens == 83)
            #expect(answer.outputTokens == 11)
        }
    }

    private static let proposal = #"{"spawn":[{"source":"I1","focus":"requirements"},{"source":"I2","focus":"requirements"}]}"#

    private static func approvedRevisionChecks() throws -> ComparisonDelivery {
        try ReviewedPair.threeLines(SubagentRevisionTests.question)
    }

    @Test(arguments: [true, false])
    func typedRefusalsCannotOrderWorkOrBecomeEvidence(_ duringPlanning: Bool) async throws {
        let delivery = try Self.approvedRevisionChecks()
        let result = try await SubagentFixture.observe(delivery.question(for: .answer), grants: "none",
            solo: false, clock: .init(), billing: .openai, delivery: delivery) { body, _ in
            let rules = try Self.instructions(body)
            let plan = rules.contains("\"spawn\"")
            if plan && !duringPlanning { return .text(Self.proposal) }
            if rules.contains("Subagent coordinator") { return .text(#"{"action":"wait"}"#) }
            if !plan && !rules.contains("Read-only subagent") {
                #expect(!String(decoding: body, as: UTF8.self).contains("RefusedFinding"))
                return .text("No verified reports.")
            }
            let refusal = plan ? Self.proposal :
                #"{"report":"RefusedFinding","quotes":["posters"]}"#
            let response: [String: Any] = ["status": "completed", "output": [
                ["type": "message", "role": "assistant", "content": [["type": "refusal", "refusal": refusal]]]
            ]]
            return .json(try JSONSerialization.data(withJSONObject: response))
        }
        let children = result.calls.compactMap { $0.subagent?.id }
        #expect(children.count == (duringPlanning ? 0 : 2))
        #expect(result.receipts.isEmpty)
        if !duringPlanning {
            #expect(result.events.last?.subagents?.map(\.stage) == [.failed, .failed])
        }
    }

    @Test func plannerAndWorkersAllUseResponses() async throws {
        let delivery = try Self.approvedRevisionChecks()
        let report = try await SubagentFixture.observe(delivery.question(for: .answer), grants: "none",
            solo: false, clock: .init(), billing: .openai, delivery: delivery) { body, _ in
            let rules = try Self.instructions(body)
            if rules.contains("\"spawn\"") {
                #expect(!String(decoding: body, as: UTF8.self).contains("posters"))
                return .text(Self.proposal)
            }
            if rules.contains("Read-only subagent") {
                let wire = String(decoding: body, as: UTF8.self)
                #expect(wire.contains("Monday") != wire.contains("Tuesday"))
                return wire.contains("Monday")
                    ? .text(#"{"report":"Earlier quote checked","quotes":["80 posters"]}"#)
                    : .text(#"{"report":"Later quote checked","quotes":["90 posters"]}"#)
            }
            if rules.contains("Subagent coordinator") { return .text(#"{"action":"wait"}"#) }
            return .text("The revised quantity is sufficient.")
        }
        #expect(report.status == .completed && report.receipts.isEmpty)
        #expect(report.answer == "The revised quantity is sufficient.")
        #expect(Set(report.calls.compactMap { $0.subagent?.id }).count == 2)
        #expect(report.events.last?.subagents?.map(\.stage) == [.completed, .completed])
    }
}
#endif
