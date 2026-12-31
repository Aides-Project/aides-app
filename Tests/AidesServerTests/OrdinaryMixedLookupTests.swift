#if DEBUG
import AidesCore
@testable import AidesServer
import Foundation
import Synchronization
import Testing

/// Exercise the real loop and both provider encoders. Only responses, accounts
/// and the installed mirror datasets are synthetic.
@Suite(.serialized, .enabled(if: RealComponentFixture.enabled))
struct OrdinaryMixedLookupTests {
    enum Order: CaseIterable, Sendable { case workspaceFirst, componentFirst, stopAfterWorkspace, paired, pairedReverse }
    enum Hint: String, CaseIterable, Sendable { case none, tasks, both, guided }

    @Test(arguments: Order.allCases, [SubagentFixture.Route.subscription, .openai])
    func theModelCanUseTheRemainingOpportunity(_ order: Order, _ route: SubagentFixture.Route) async throws {
        for hint in Hint.allCases {
            let count = Mutex(0)
            // Separate requests for workspace search, opening the hit and
            // checking a table use three lookups before the model can stop.
            // A paired read (or no table read) only needs two.
            let stopStep = order == .workspaceFirst || order == .componentFirst ? 4 : 3
            let report = try await SubagentFixture.observe("Check Kite status in Tasks and the body of Lake in Notes.",
                grants: hint == .guided ? "tasks" : hint.rawValue, solo: true, clock: .init(), billing: route,
                noLookup: hint == .none, selectedGuide: hint == .guided) { bytes, _ in
                var request = URLRequest(url: URL(fileURLWithPath: "/"))
                request.httpBody = bytes
                let frame = try Flagship.Frame(request, expectsStream: route == .subscription)
                let body = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
                let instructions = try #require(body["instructions"] as? String)
                let step = count.withLock { $0 += 1; return $0 }
                let blocks = frame.blocks.map(\.text).joined(separator: "\n")
                if !Flagship.Frame.isLookup(instructions) {
                    try #require(step == stopStep + 1)
                    #expect(blocks.contains("Drift"))
                    #expect(blocks.contains(#""status":"open""#) == (order != .stopAfterWorkspace))
                    #expect(!blocks.contains("Quartz") && !blocks.contains("Spruce"))
                    return .text("Checked.")
                }
                try #require(step <= stopStep)
                #expect(blocks.contains("Selected guidance") == (hint == .guided))
                #expect(!frame.offers.contains { $0.op == "invoke_operation" })
                let active = try #require(frame.reads.first { $0.name.contains("Tasks") })
                let search = order == .componentFirst ? 2 : 1
                if step == search {
                    return .text(#"{"requests":[{"op":"search_workspace","query":"Lake"}]}"#)
                }
                let table = #"{"op":"read_operation","handle":"\#(active.handle)","input":{"filter":{"title":"Kite"},"limit":1},"column":"status"}"#
                if step == search + 1 {
                    let hit = try #require(frame.offers.first { $0.op == "read_workspace" })
                    let read = #"{"op":"read_workspace","handle":"\#(hit.handle)"}"#
                    let ops = order == .paired ? [read, table] : order == .pairedReverse ? [table, read] : [read]
                    return .text(#"{"requests":[\#(ops.joined(separator: ","))]}"#)
                }
                if step == stopStep {
                    return .text(#"{"action":"answer"}"#)
                }
                return .text(#"{"requests":[\#(table)]}"#)
            }
            #expect(report.status == .completed && report.answer == "Checked.")
            #expect(report.calls.map(\.purpose) == Array(repeating: ContextPurpose.lookup, count: stopStep) + [.reply])
            #expect(report.calls.allSatisfy { $0.dispatchedAt != nil && $0.receivedAt != nil })
            #expect(report.receipts.map(\.package) == (order == .stopAfterWorkspace ? [] : ["tasks"]))
            #expect(report.listScope?.lists == ["notes", "tasks"])
            #expect(report.calls.allSatisfy { $0.subagent == nil })
        }
    }
}
#endif
