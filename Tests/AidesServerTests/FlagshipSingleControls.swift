#if DEBUG
import AidesCore
@testable import AidesServer
import Foundation
import Testing

/// Independent synthetic controls. No custom input can select this CPU responder.
@Suite(.serialized, .enabled(if: RealComponentFixture.enabled &&
    ProcessInfo.processInfo.environment["AIDES_FLAGSHIP_MATRIX"] == "synthetic"))
struct FlagshipSingleControls {
    @Test func authorizationMatrix() async throws {
        let ask = "Look up the entry titled Kite in Notes."
        for skill in ["none","tasks","notes"] {
            for tables in [[],["tasks"],["notes"],["tasks","notes"]] {
                let row = Flagship.Single(id:"scope",question:ask,skill:skill,tables:tables)
                let report = try await Flagship.run(.tasks,.unrestricted,withSkill:false,single:row) { _,purpose,_ in
                    purpose == .lookup ? #"{"action":"answer"}"# : "No records requested."
                }
                let grants = try #require(report.grants)
                let chosen = Set(grants.compactMap { $0.value.selected ? $0.key : nil })
                let offered = report.steps.flatMap { $0.readTables ?? [] }
                let guides = report.steps.flatMap { $0.guides ?? [] }
                #expect(report.completed && report.pairedAnswer && report.answerMatchesWire)
                #expect(report.skillSelected == (skill != "none") && chosen == Set(tables))
                #expect(report.calls == report.received && report.calls == report.steps.count)
                #expect(offerCount(report) == offered.count && Set(offered).isSubset(of:chosen))
                #expect(guides.allSatisfy { $0 == skill })
                #expect(report.receipts.isEmpty && report.steps.allSatisfy { $0.wirePages.isEmpty })
                let name = tables.isEmpty ? "none" : tables.joined(separator:"+")
                print("FlagshipScope skill=\(skill) tables=\(name) guides=\(guides) reads=\(offered) steps=\(report.calls) receipts=\(report.receipts.count)")
            }
        }
    }

    private func offerCount(_ report: Flagship.Report) -> Int {
        report.steps.reduce(0) { $0 + $1.readOffers }
    }

    @Test(arguments:[ChatFollowUpMode.steer, .queue])
    func afterConfirmedReceipt(_ mode:ChatFollowUpMode) async throws {
        let row = Flagship.Single(id:"change",question:"Look up the entry titled Kite in Notes.",
            skill:"notes",tables:["notes"],correction:.init(mode:mode,text:"Only check the note titled Lake instead."))
        let report = try await Flagship.run(.tasks,.unrestricted,withSkill:false,single:row) { n,purpose,frame in
            if purpose == .reply {
                let values = frame.pages.flatMap(\.titles)
                guard values == ["Kite"] && frame.pages.allSatisfy({ $0.ids.isEmpty }) else { throw Flagship.Failure.rows }
                return values.joined(separator:", ")
            }
            guard n == 1 else { return #"{"action":"answer"}"# }
            guard frame.reads.count == 1, let op = frame.reads.first else { throw Flagship.Failure.unexpectedWire }
            return try RealComponentFixture.proposal(op.handle,["filter":.object(["title":.string("Kite")]),"limit":.int(2)])
        }
        let update = try #require(report.followUp)
        #expect(report.completed && report.pairedAnswer && report.answerMatchesWire)
        #expect(report.receipts.flatMap(\.titles) == ["Kite"] && update.receiptsBefore == 1)
        #expect(update.advertised == false && update.status == 400 && update.state == "unsupported")
        #expect(update.newEntries == 0 && update.newRuns == 0 && update.newCalls == 0)
        #expect(report.pairedMarkers?["notes"]?.matchedIDs == [] && report.pairedMarkers?["notes"]?.titleCounts == [1,0,0])
        print("FlagshipAfter \(mode.rawValue) state=\(update.state) receiptsBefore=\(update.receiptsBefore) newRuns=\(update.newRuns) newEntries=\(update.newEntries) newCalls=\(update.newCalls)")
    }
}
#endif
