#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

@Suite(.serialized, .enabled(if: RealComponentFixture.enabled))
struct SubagentSelectorTests {
    private static let question = "只用已经选中的任务和笔记。请两位助手分头查标题「Kite」，分别告诉我有没有。"

    @Test(arguments: [false, true], [false, true])
    func copyMinimumReadFromOfferedData(_ solo: Bool, invalid: Bool) async throws {
        for route in [SubagentFixture.Route.subscription, .openai] {
            let report = try await SubagentFixture.observe(Self.question, grants: "both", solo: solo,
                                                           clock: .init(), billing: route) { body, _ in
                let obj = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
                let rules = try #require(obj["instructions"] as? String)
                let input = try #require(obj["input"] as? [[String: Any]])
                var blocks = [ContextBlock]()
                for message in input {
                    for item in message["content"] as? [[String: String]] ?? [] {
                        guard let text = item["text"], text.hasPrefix("Context data") else { continue }
                        let raw = try #require(text.split(separator: "\n", maxSplits: 1).last)
                        blocks.append(try JSONDecoder().decode(ContextBlock.self, from: Data(raw.utf8)))
                    }
                }
                #expect(!rules.contains("Kite"))
                let refs = blocks.filter { $0.kind == .reference }
                let wire = String(decoding: body, as: UTF8.self)
                for literal in ["Quartz", "Cedar", "Lake", "2027-04", "T17", "N17"] {
                    #expect(!wire.contains(literal))
                }
                let offers = blocks.flatMap { $0.offers ?? [] }.filter { $0.op == "read_operation" }
                if rules.contains("Next step only.") {
                    guard rules.contains("titleReads") else { return .text(#"{"action":"answer"}"#) }
                    #expect(rules.contains(#""filter":{"title":"<copy exact title>"},"limit":1"#))
                    #expect(!rules.contains(#""input":{"limit":N}"#))
                    #expect(rules.contains(#""spawn""#) != solo)
                    let line = try #require(blocks.flatMap { $0.text.split(separator: "\n") }.first {
                        $0.hasPrefix(#"{"titleReads":"#)
                    })
                    let data = try JSONDecoder().decode(CJ.self, from: Data(line.utf8))
                    let entries = try #require(data["titleReads"]?.arrayValue)
                    try #require(entries.count == 2 && Set(entries.compactMap { $0["handle"]?.stringValue }) == Set(offers.map(\.handle)))
                    let jobs = try entries.map { entry -> CJ in
                        let handle = try #require(entry["handle"]?.stringValue)
                        let example = try #require(entry["input"])
                        #expect(example == .object(["filter": .object(["title": .string("Kite")]), "limit": .int(1)]))
                        let title = try #require(offers.first { $0.handle == handle }).name
                        let goal = "检查标题完全为 Kite 的" + (title.contains("Notes") ? "笔记" : "任务")
                        return .object(["handle": .string(handle), "input": invalid ? .object(["limit": .int(100)]) : example,
                                        solo ? "op" : "goal": .string(solo ? "read_operation" : goal)])
                    }
                    return .text(try SubagentProtocol.json(CJ.object([solo ? "requests" : "spawn": .array(jobs)])))
                }
                #expect(!wire.contains("titleReads"))
                if rules.contains("Subagent coordinator") { return .text(#"{"action":"wait"}"#) }
                if rules.contains("Read-only subagent") {
                    try #require(!invalid && !solo && refs.count == 1 && refs[0].text == #"{"matched":true}"#)
                    return .text(#"{"report":"Found","quotes":["true"]}"#)
                }
                #expect(refs.count == (invalid ? 0 : 2))
                #expect(refs.allSatisfy { $0.text == #"{"matched":true}"# })
                return .text(invalid ? "No checks completed." : "Both matched.")
            }
            #expect(report.status == .completed)
            #expect(report.receipts.count == (invalid ? 0 : 2))
            #expect(report.calls.compactMap { $0.subagent?.id }.count == (invalid || solo ? 0 : 2))
        }
    }
}
#endif
