#if DEBUG
import AidesCore
@testable import AidesServer
import Foundation
import Testing

/// The provider can request an additional page but cannot choose a new
/// selector. Verify the receiver, the dispatch ledger and the paired answer.
@Suite(.serialized, .enabled(if: RealComponentFixture.enabled))
struct SubagentPagingTests {
    enum Request: CaseIterable, Sendable {
        case next, stop, capped, cappedStop, exhausted, changeTool, extraField, repeated

        // The user's output length is not a host-side read permission.
        // Exercise both choices on exactly the same request and grant.
        var shortAnswer: Bool { self == .capped || self == .cappedStop }
        var stopsEarly: Bool { self == .stop || self == .cappedStop }
        var pages: Int { self == .next || self == .capped || self == .repeated ? 2 : 1 }
        var expectedStage: SubagentProgress.Stage {
            self == .next || self == .capped || stopsEarly ? .completed : .failed
        }
    }

    private actor Receiver {
        let mode: Request
        var planned = false
        var children = 0
        var final = false

        init(_ mode: Request) { self.mode = mode }

        func respond(_ body: Data) throws -> String {
            var request = URLRequest(url: URL(fileURLWithPath: "/"))
            request.httpBody = body
            let frame = try Flagship.Frame(request)
            let object = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let instructions = try #require(object["instructions"] as? String)
            let wire = String(decoding: body, as: UTF8.self)
            // Only approved title projections may travel. A private receipt
            // cannot expand either the original or the second child request.
            let references = frame.blocks.filter { $0.kind == .reference }
            #expect(frame.pages.count == references.count)
            #expect(Set(frame.pages.map(\.revision)).count <= 1)
            for page in frame.pages {
                #expect(page.ids.isEmpty && page.total == 3 && page.partial == (mode != .exhausted))
                #expect(page.items.allSatisfy { $0.objectValue?.count == 1 && $0["title"]?.stringValue != nil })
            }
            for (index, ref) in references.enumerated() {
                let object = try JSONDecoder().decode(CJ.self, from: Data(ref.text.utf8))
                let fields = try #require(object.objectValue)
                if mode == .exhausted {
                    #expect(Set(fields.keys) == ["items", "total", "revision", "partial"])
                } else {
                    #expect(Set(fields.keys) == ["items", "total", "revision", "partial", "applied"])
                    let applied = CJ.object(["filtered": .bool(false), "limit": .int(2), "offset": .int(index * 2)])
                    #expect(fields["applied"] == applied)
                }
            }
            #expect(!wire.contains("exactTitleFilter") && !instructions.contains("Host verification:"))
            for marker in ["Lake", "Orchid", "Quartz", "2027-04-0", "T17", "T42", "T93"] {
                #expect(!wire.contains(marker))
            }
            if !planned {
                #expect(references.isEmpty)
                planned = true
                try #require(instructions.contains("\"spawn\"") && frame.reads.count == 1)
                let offer = try #require(frame.reads.first)
                #expect(offer.name.contains("Tasks"))
                let assignment: [String: Any] = ["goal": "Verify coverage", "handle": offer.handle, "input": ["limit": mode == .exhausted ? 3 : 2]]
                return String(decoding: try JSONSerialization.data(withJSONObject: ["spawn": [assignment]]), as: UTF8.self)
            }
            #expect(frame.offers.isEmpty)
            if instructions.contains("Subagent coordinator") {
                #expect(references.isEmpty)
                return #"{"action":"wait"}"#
            }

            let first = mode == .exhausted ? [["Kite", "Cedar", "Pine"]] : [["Kite", "Cedar"]]
            let both = first + [["Pine"]]
            if instructions.contains("Read-only subagent") {
                children += 1
                try #require(children <= mode.pages)
                let canContinue = instructions.filter { !$0.isWhitespace }.contains(#"{"read":"next"}"#)
                #expect(canContinue == (children == 1 && mode != .exhausted))
                #expect(frame.blocks.allSatisfy { $0.kind == .reference || $0.kind == .progress })
                #expect(frame.titleReferences == (children == 1 ? first : both))
                #expect(references.count == children)
                #expect(Set(references.map(\.citation)).count == children)
                if children == 2 {
                    if mode == .repeated { return #"{"read":"next"}"# }
                    return #"{"report":"CoverageChecked","quotes":["Pine"]}"#
                }
                #expect(wire.contains("Pine") == (mode == .exhausted))
                switch mode {
                case .stop, .cappedStop: return #"{"report":"FirstPageOnly","quotes":["Cedar"]}"#
                case .changeTool: return #"{"requests":[{"op":"read_operation","handle":"other","input":{"limit":2}}]}"#
                case .extraField: return #"{"read":"next","offset":1}"#
                case .next, .repeated, .capped, .exhausted: return #"{"read":"next"}"#
                }
            }

            try #require(!final)
            final = true
            #expect(frame.titleReferences == (mode.pages == 2 ? both : first))
            #expect(references.count == mode.pages)
            if mode == .next || mode == .capped {
                #expect(wire.contains("CoverageChecked"))
            } else if mode.stopsEarly {
                #expect(wire.contains("FirstPageOnly"))
            } else {
                #expect(!wire.contains("CoverageChecked") && !wire.contains("FirstPageOnly"))
            }
            let visible = frame.titleReferences.flatMap { $0 }
            return visible.prefix(mode.shortAnswer ? 2 : visible.count).joined(separator: ", ")
        }
    }

    @Test(arguments: Request.allCases)
    func childControlsOnlyTheNextAuthorizedPage(_ mode: Request) async throws {
        let receiver = Receiver(mode)
        let question: Flagship.Question = mode.shortAnswer ? .directCap : .directPages
        let result = try await SubagentFixture.run(question.text(.tasks), grants: "tasks") {
            try await receiver.respond($0)
        }
        #expect(await receiver.final)
        #expect(await receiver.children == mode.pages)
        #expect(result.status == .completed)
        #expect(result.answer == ((mode.pages == 2 || mode == .exhausted) && !mode.shortAnswer ? "Kite, Cedar, Pine" : "Kite, Cedar"))
        #expect(result.receipts.count == mode.pages)
        #expect(Set(result.receipts.map(\.id)).count == mode.pages)
        #expect(result.receipts.allSatisfy { $0.package == "tasks" && $0.status == "excerpt" })
        let rows = try #require(result.events.last?.subagents)
        try #require(rows.count == 1)
        let job = rows[0]
        #expect(job.source == .tasks && !job.local)
        #expect(job.stage == mode.expectedStage)
        let children = result.calls.compactMap(\.subagent).filter { $0.id != nil }
        #expect(children.count == mode.pages)
        #expect(children.allSatisfy { $0.id == job.id })
        #expect(Set(children.map(\.digest)).count == mode.pages)
        #expect(result.calls.filter { $0.purpose == .reply }.count == 1)
        #expect(result.calls.filter { $0.purpose == .lookup && $0.subagent == nil }.count == 1)
        #expect(result.snapshot.subagentCalls(result.taskID) <= SubagentDispatch.callsPerRun)
    }
}
#endif
