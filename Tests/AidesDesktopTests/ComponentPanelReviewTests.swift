import AidesCore
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentPanelReviewTests {
    @Test func dismissLeavesTheReviewPendingAndOnlyExplicitDecisionsAreSent() {
        let request = ComponentJSON.object(["approval": .string("pending"), "summary": .string("Review")])
        var waiting: ComponentJSON? = request
        var decisions = [Bool]()
        let sheet = ComponentApprovalSheet(source: "Test", approval: request,
            waiting: Binding(get: { waiting }, set: { waiting = $0 })) { approval, allow in
                #expect(approval == request)
                decisions.append(allow)
            }
        sheet.decide(nil)
        #expect(waiting == nil)
        #expect(decisions.isEmpty)

        for choice in [false, true] {
            waiting = request
            sheet.decide(choice)
            sheet.decide(!choice)
            #expect(waiting == nil)
        }
        #expect(decisions == [false, true])

        let next = request.updating("approval", .string("different"))
        waiting = next
        sheet.decide(true)
        #expect(waiting == next)
        #expect(decisions == [false, true])
    }
}
