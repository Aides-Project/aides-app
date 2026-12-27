import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct HandoffDisplayTests {
    @Test func historicalDeliveryIsProjectedWithoutRewritingIt() {
        for (label, status) in [("Aides handoff", "Outcome unknown. Check the original first."),
                                ("Aides 转交", "结果未知，请先核对原件")] {
            let original = Message(label + " · private · text", role: .user)
            let display = ServerState.HandoffDisplay(chatID: UUID(), notice: .init(status: .unknown, incoming: true))
            let projected = display.fallback(for: original)
            #expect(projected.id == original.id && projected.createdAt == original.createdAt)
            #expect(projected.role == original.role && projected.text == label + "\n" + status)
            #expect(original.text == label + " · private · text")
        }
    }

    @Test func calendarPreviewKeepsTheDestinationTimeAndZone() throws {
        let event = try #require(TravelEvent(item: .object([
            "id": .string(UUID().uuidString), "version": .number(1), "kind": .string("booking"),
            "status": .string("confirmed"), "start": .string("2027-02-11T13:30:00+09:00"),
            "zone": .string("Asia/Tokyo"), "title": .string("Private · booking")
        ]), connector: UUID()))
        let move = CalendarHandoff(departure: event, revision: 2)
        #expect(move.preview == "＋ Travel\n2027-02-11 13:30 Asia/Tokyo")
        #expect(move.schedule == event.record)
        try move.check(operation: "commit", input: move.commit)
    }
}
