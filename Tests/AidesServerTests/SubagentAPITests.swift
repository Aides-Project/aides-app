#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

@Suite(.serialized, .enabled(if: RealComponentFixture.enabled))
struct SubagentAPITests {
    /// Only the mock transport sees these bytes. It receives exactly the
    /// non-streaming OpenAI body, including the live purpose-specific cap.
    private static func instructions(_ body: Data) throws -> String {
        let fields = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let instructions = try #require(fields["instructions"] as? String)
        let lookup = instructions.contains("\"spawn\"") || instructions.contains("Read-only subagent")
            || instructions.contains("Subagent coordinator")
        let purpose: ContextPurpose = lookup ? .lookup : .reply
        #expect(fields["max_output_tokens"] as? Int == purpose.outputLimit)
        #expect(fields["store"] as? Bool == false)
        #expect(fields["model"] as? String == "gpt-6.3-astra")
        #expect(fields["stream"] == nil && fields["reasoning"] == nil)
        return instructions
    }

    @Test(arguments: [true, false])
    func completedEnvelopeAndLengthStop(_ complete: Bool) async throws {
        let envelope = complete
            ? #"{"status":"completed","output":[{"type":"reasoning"},{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Good morning!"}]}],"usage":{"input_tokens":83,"output_tokens":11,"output_tokens_details":{"reasoning_tokens":7}}}"#
            : #"{"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Unfinished partial reply"}]}],"usage":{"input_tokens":83,"output_tokens":2048,"output_tokens_details":{"reasoning_tokens":2044}}}"#
        let data = Data((" \n" + envelope + "\n").utf8)
        let receipt = try JSONDecoder().decode(SubagentAPI.Receipt.self, from: data)
        #expect(receipt.providerStatus == (complete ? "completed" : "incomplete"))
        #expect(receipt.incompleteReason == (complete ? nil : "max_output_tokens"))
        #expect(receipt.usage?.output_tokens_details?.reasoning_tokens == (complete ? 7 : 2044))
        #expect(try SubagentAPI.Reply.json(data).payload().body == data)
        let report = try await SubagentFixture.observe("Hello", grants: "none", solo: true, clock: .init(),
                                                       billing: .openai) { body, _ in
            _ = try Self.instructions(body)
            return .json(data)
        }
        #expect(report.calls.map(\.purpose) == [.reply])
        #expect(report.receipts.isEmpty)
        #expect(report.status == (complete ? .completed : .failed))
        #expect(report.answer == (complete ? "Good morning!" : nil))
        if complete {
            #expect(report.calls.first?.inputTokens == 83)
            #expect(report.calls.first?.outputTokens == 11)
        }
    }

    @Test func plannerAndWorkersAllUseResponses() async throws {
        let report = try await SubagentFixture.observe(SubagentRevisionTests.question, grants: "none",
            solo: false, clock: .init(), billing: .openai) { body, _ in
            let rules = try Self.instructions(body)
            if rules.contains("\"spawn\"") { return .text(SubagentRevisionTests.proposal) }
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
