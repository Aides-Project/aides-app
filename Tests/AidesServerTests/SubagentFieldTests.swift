#if DEBUG
import AidesCore
@testable import AidesServer
import Foundation
import Testing

@Suite(.serialized, .enabled(if: RealComponentFixture.enabled))
struct SubagentFieldTests {
    @Test(arguments:["Kite","Lake","Unknown"], [false,true])
    func emptyAndExactResultsRemainDistinct(_ title: String, _ solo: Bool) async throws {
        let check = ColumnChecks([.tasks:"status",.notes:"body"],grants:[.tasks,.notes],solo:solo,
                                 names:[.tasks:title,.notes:title])
        let report = try await SubagentFixture.run("Check the two selected lists.",solo:solo) {
            try await check.receive($0)
        }
        #expect(report.status == .completed && report.receipts.map(\.package).sorted() == ["notes","tasks"])
        let actual = await check.delivered
        #expect(actual.count == 2)
        #expect(actual[.tasks] == (title == "Kite" ? [.string("open")] : []))
        #expect(actual[.notes] == (title == "Kite" ? [.string("Quartz")] : title == "Lake" ? [.string("Drift")] : []))
        let children = await check.child
        #expect(solo ? children.isEmpty : children == actual)
    }
}
#endif
