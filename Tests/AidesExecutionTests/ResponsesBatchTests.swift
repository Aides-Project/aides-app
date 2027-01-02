import AidesCore
@testable import AidesExecution
import Foundation
import Testing

struct ResponsesBatchTests {
    private let context = ModelContext(applicationInstructions: "Read the requested pages.",
                                       currentMessage: .init(role: .user, text: "Inspect the two sources."))
    private let tool: ComponentJSON = .object(["type": .string("function"), "name": .string("open_url")])

    private func call(_ id: String, name: String = "open_url", status: String = "completed",
                      arguments: String = "{}") -> ComponentJSON {
        .object(["type": .string("function_call"), "status": .string(status),
                 "call_id": .string(id), "name": .string(name), "arguments": .string(arguments)])
    }

    private func frame(_ items: [ComponentJSON]) -> ComponentJSON {
        .object(["status": .string("completed"), "output": .array(items),
                 "usage": .object(["input_tokens": .number(18), "output_tokens": .number(4),
                                   "input_tokens_details": .object(["cached_tokens": .number(7)])])])
    }

    @Test func onlyPublicNamesInThisFrameCanAppearInTheDocument() {
        let menu = ResponseFunctions(tools: [
            tool, .object(["type": .string("function"), "name": .string("private_service")]),
            .object(["type": .string("other"), "name": .string("terminal_start")]),
            .object(["type": .string("function"), "name": .string("read_pages"),
                     "description": .string("Private label")]),
            .object(["type": .string("function"), "name": .string("continue_lookup")])
        ], replay: [1: .init(id: "hidden", name: "search_web", arguments: "hidden")])
        #expect(menu.publicToolNames == ["open_url", "read_pages", "continue_lookup"])
        #expect(ResponseFunctions(tools: [], replay: [:]).publicToolNames.isEmpty)
    }

    @Test func multipleActionsMustBeNegotiatedAndKeepTheirOrder() throws {
        let legacy = ResponseFunctions(tools: [tool], replay: [:])
        let current = ResponseFunctions(tools: [tool], replay: [:], multipleCalls: true)
        let final = ResponseFunctions(tools: [], replay: [:], multipleCalls: true)
        #expect(try legacy.payload(in: context)["parallel_tool_calls"] == .bool(false))
        #expect(try current.payload(in: context)["parallel_tool_calls"] == .bool(true))
        #expect(try final.payload(in: context)["parallel_tool_calls"] == .bool(false))
        let ids = (0..<15).map { "read_\($0)" }
        let batch = frame(ids.map { call($0) })
        #expect(throws: ModelExecutionError.unexpectedResponse) { try legacy.result(batch, bytes: 120) }
        #expect(throws: ModelExecutionError.unexpectedResponse) { try final.result(batch, bytes: 120) }
        let result = try current.result(batch, bytes: 120)
        #expect(result.functionCalls.map(\.id) == ids)
        #expect(result.functionCall == nil && result.text.isEmpty)
        #expect(result.inputTokens == 18 && result.outputTokens == 4 && result.networkBytes == 120)
        #expect(result.providerUsage?.cacheRead == 7)
        let single = try current.result(frame([call("same")]), bytes: 30)
        #expect(single.functionCall?.id == "same")
    }

    @Test func escapedArgumentsAreValidatedByTheHostRatherThanClippedAtFourKiB() throws {
        // A short logical argument can have a large escaped wire encoding.
        let raw = #"{"url":"https://example.org/"# + String(repeating: #"\u0061"#, count: 1000) + #"","offset":0}"#
        let batch = frame([call("page", arguments: raw)])
        let current = ResponseFunctions(tools: [tool], replay: [:], multipleCalls: true)
        let legacy = ResponseFunctions(tools: [tool], replay: [:])
        #expect(raw.utf8.count > 4096)
        #expect(try current.result(batch, bytes: 7000).functionCall?.arguments == raw)
        #expect(throws: ModelExecutionError.unexpectedResponse) { try legacy.result(batch, bytes: 7000) }
    }

    @Test func aBadSiblingRejectsTheWholeFrame() throws {
        let old = ResponseFunctionCall(id: "already_seen", name: "open_url", arguments: "{}")
        let current = ResponseFunctions(tools: [tool], replay: [1: old], multipleCalls: true)
        let message: ComponentJSON = .object([
            "type": .string("message"), "role": .string("assistant"), "status": .string("completed"),
            "content": .array([.object(["type": .string("output_text"), "text": .string("Done.")])])
        ])
        let first = call("fresh")
        for sibling in [call("fresh"), call("already_seen"), call("invalid id"), call("x", status: "incomplete"),
                        call("x", name: "terminal_start"), message] {
            for items in [[first, sibling], [sibling, first]] {
                #expect(throws: ModelExecutionError.unexpectedResponse) {
                    try current.result(frame(items), bytes: 240)
                }
            }
        }
        let refusal: ComponentJSON = .object(["type": .string("message"), "refusal": .string("No.")])
        #expect(throws: ModelExecutionError.rejected) { try current.result(frame([first, refusal]), bytes: 240) }
    }
}
