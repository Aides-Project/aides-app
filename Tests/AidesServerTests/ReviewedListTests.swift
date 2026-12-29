#if DEBUG
import AidesCore
@testable import AidesServer
import Foundation
import Testing

/// The model proposes a read against a menu that has actually reached the
/// subscription receiver. It gets no other credential, table or operation.
@Suite(.serialized, .enabled(if: RealComponentFixture.enabled))
struct ReviewedListTests {
    enum Change: CaseIterable, Sendable { case none, jump, overLimit, filter, wrongTitle, missingTitle }

    @Test(arguments: Flagship.Package.allCases, Change.allCases)
    func theNextPageInheritsOnlyTheVerifiedRead(_ table: Flagship.Package, _ change: Change) async throws {
        let named = change == .wrongTitle || change == .missingTitle
        let result = try await Flagship.run(table, named ? .named : .perPage) { index, purpose, frame in
            // Workshop was explicitly typed in the user question. The host
            // must not add the private area name to any reference or menu.
            #expect(!frame.blocks.contains { $0.text.contains("Workshop") })
            if purpose == .reply {
                let text = frame.pages.flatMap(\.items).compactMap { $0["title"]?.text }.joined(separator: ", ")
                return text.isEmpty ? "Evidence unavailable." : text
            }
            let stop = #"{"action":"answer"}"#
            guard index == 1 || (index == 2 && !named) else { return stop }
            let offer = try #require(frame.reads.count == 1 ? frame.reads.first : nil)
            var fields: [String: CJ] = ["limit": .int(2)]
            if change == .wrongTitle { fields["filter"] = .object(["title": .string(table.titles[1])]) }
            if index == 2 {
                fields["offset"] = .int(change == .jump ? 3 : 2)
                if change == .overLimit { fields["limit"] = .int(3) }
                if change == .filter { fields["filter"] = .object(["title": .string(table.titles[2])]) }
            }
            return try RealComponentFixture.proposal(offer.handle, fields)
        }
        let ids = named ? [] : Array(table.ids.prefix(change == .none ? 3 : 2))
        #expect(result.completed && result.pairedAnswer && result.answerMatchesWire)
        #expect(result.steps.first?.purpose == "lookup" && result.steps.first?.guidance == true)
        #expect(result.receipts.flatMap(\.ids) == ids)
        #expect(result.receipts.allSatisfy { $0.table == table.rawValue })
        #expect(result.steps.last?.wirePages.flatMap(\.ids) == ids)
        #expect(!result.otherTableMarker && !result.wrongPageMarker)
        if change != .none {
            #expect(result.steps.contains { $0.host.contains("selector-rejected") })
        }
    }
}
#endif
