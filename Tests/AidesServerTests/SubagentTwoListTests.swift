#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

@Suite(.enabled(if: RealComponentFixture.enabled))
struct SubagentTwoListTests {
    @Test func bothChildrenContinueIndependently() async throws {
        let report = try await SubagentFixture.run("List every title once.", grants: "both") { body in
            let payload = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let rules = try #require(payload["instructions"] as? String)
            var request = URLRequest(url: URL(fileURLWithPath: "/"))
            request.httpBody = body
            let frame = try Flagship.Frame(request)
            let wire = String(decoding: body, as: UTF8.self)
            #expect(frame.pages.isEmpty && !wire.contains("Quartz") && !wire.contains("2027-04-"))
            if !frame.reads.isEmpty {
                let jobs = try ["Tasks", "Notes"].map { source in
                    let handle = try #require(frame.reads.first(where: { $0.name.contains(source) })).handle
                    return ["goal": "Verify \(source) coverage", "handle": handle, "input": ["limit": 2]] as [String: Any]
                }
                return String(decoding: try JSONSerialization.data(withJSONObject: ["spawn": jobs]), as: UTF8.self)
            }
            let pages = frame.titleReferences
            if rules.contains("Read-only subagent") {
                let task = wire.contains("Verify Tasks coverage")
                let first = task ? ["Kite", "Cedar"] : ["Kite", "Lake"]
                let next = task ? "Pine" : "Orchid"
                #expect(pages.first == first)
                #expect(!wire.contains(task ? "Lake" : "Cedar") && !wire.contains(task ? "Orchid" : "Pine"))
                if pages.count == 1 {
                    try #require(rules.contains(#"{"read":"next"}"#))
                    return #"{"read":"next"}"#
                }
                #expect(pages == [first, [next]])
                #expect(!rules.contains(#"{"read":"next"}"#))
                return #"{"report":"Final page checked","quotes":["\#(next)"]}"#
            }
            if rules.contains("Subagent coordinator") { return #"{"action":"wait"}"# }
            #expect(pages.count == 4)
            return Set(pages.flatMap { $0 }).sorted().joined(separator: ", ")
        }
        let rows = try #require(report.events.last?.subagents)
        #expect(rows.map(\.round) == [2, 2])
        #expect(rows.map(\.stage) == [.completed, .completed])
        #expect(rows.map(\.continuation) == [.page, .page])
        #expect(report.status == .completed && report.answer == "Cedar, Kite, Lake, Orchid, Pine")
        #expect(report.receipts.count == 4 && Set(report.receipts.map(\.id)).count == 4)
        #expect(report.calls.compactMap { $0.subagent?.id }.count == 4)
    }
}
#endif
