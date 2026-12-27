import AidesCore
import Foundation
import Testing

struct ReservationChangeTests {
    @Test func changesKeepLiteralValuesAndNeverInferFieldsFromPunctuation() throws {
        let trip = UUID().uuidString
        let oldTitle = "A · B → C"
        let newTitle = "周末 · 甲 → 乙"
        let booking = "Booking: AB-444\nTitle: \(oldTitle)\nStatus: Confirmed"
        let draft = try ReservationCandidate(booking, source: .independentCopy).preview(trip: trip, items: [])
        #expect(draft.changes.map(\.field) == [.code, .title, .status])
        #expect(draft.changes.allSatisfy { $0.before == nil })
        var original = try #require(try draft.input(revision: 0)["records"]?.arrayValue?.first?.objectValue)
        original["version"] = .number(3)

        let replacement = "预订号：AB-444\n行程：\(newTitle)\n状态：已取消"
        for source in [ReservationCandidate.Source.independentCopy, .privatePreview] {
            let update = try ReservationCandidate(replacement, source: source)
                .preview(trip: trip, items: [.object(original)])
            #expect(update.changes.map(\.field) == [.title, .status])
            #expect(update.changes.compactMap(\.before) == [oldTitle, "confirmed"])
            #expect(update.changes.map(\.after) == [newTitle, "cancelled"])
            switch source {
            case .independentCopy:
                let row = try #require(try update.input(revision: 1)["records"]?.arrayValue?.first)
                #expect(row["title"] == .string(newTitle))
                #expect(row["version"] == original["version"])
            case .privatePreview:
                #expect(throws: ReservationCandidate.Problem.privateOnly) { try update.input(revision: 1) }
            }
        }
    }
}
