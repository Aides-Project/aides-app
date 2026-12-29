#if DEBUG
import AidesCore
@testable import AidesServer
import Foundation
import Testing

@Suite(.serialized, .enabled(if: RealComponentFixture.enabled))
struct SubscriptionListCoverageTests {
    /// The provider keeps asking for pages, including one beyond the end if
    /// allowed. Only the real host, dataset and fitted reply can stop it.
    @Test(arguments: Flagship.Package.allCases, [false, true])
    func fullListStopsAtTheLastRetainedRow(_ table: Flagship.Package, _ guide: Bool) async throws {
        for question in [Flagship.Question.unrestricted, .perPage, .directPages] {
            let result = try await Flagship.run(table, question, withSkill: guide) { step, purpose, frame in
                if purpose == .reply {
                    return frame.pages.flatMap(\.items).compactMap { $0["title"]?.text }.joined(separator: ", ")
                }
                guard let action = frame.reads.first, frame.reads.count == 1 else { return #"{"action":"answer"}"# }
                return try RealComponentFixture.proposal(action.handle, ["offset":.int((step - 1) * 2), "limit":.int(2)])
            }
            let pages = result.steps.last?.wirePages ?? []
            let stages = result.steps.map(\.purpose)
            let events = result.events
            print("verified-list \(table.rawValue) \(question.rawValue) guide=\(guide) steps=\(stages) receipts=\(result.receipts.map { $0.ids.count }) kept=\(pages.map { $0.ids.count }) events=\(events)")
            #expect(stages == ["lookup", "lookup", "reply"])
            #expect(result.calls == 3 && result.received == 3)
            #expect(result.receipts.map(\.ids) == [Array(table.ids.prefix(2)), [table.ids[2]]])
            #expect(pages.flatMap(\.ids) == table.ids)
            #expect(pages.count == 2 && pages.allSatisfy { $0.partial && $0.total == 3 })
            #expect(result.titleCounts == [1,1,1])
            #expect(!events.contains("completed/insufficientEvidence"))
            #expect(result.completed && result.pairedAnswer && result.answerMatchesWire && !result.interrupted)
        }
    }

    @Test(arguments: ["stop", "skip", "overlap"])
    func aGapIsNotACompleteTable(_ mode: String) async throws {
        let result = try await Flagship.run(.notes, .unrestricted, withSkill: false) { step, purpose, frame in
            if purpose == .reply { return "Incomplete list." }
            guard let action = frame.reads.first, step == 1 || step == 2 && mode != "stop" else {
                return #"{"action":"answer"}"#
            }
            let offset = step == 1 ? 0 : (mode == "skip" ? 4 : 1)
            return try RealComponentFixture.proposal(action.handle, ["offset":.int(offset), "limit":.int(2)])
        }
        #expect(result.completed && result.pairedAnswer)
        #expect(result.receipts.first?.ids == ["N17","N42"])
        #expect(result.events.contains("completed/insufficientEvidence"))
    }
}
#endif
