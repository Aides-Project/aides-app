@testable import AidesServer
import Foundation
import Testing

struct CanvasEventGuidanceTests {
    @Test func localCreationUsesTheSameEventRulesForUnrelatedTasks() throws {
        let offer = PresentationOffer(kinds: ["canvas", "markdown"])
        let header = try #require(offer.creationHeader)
        func guidance(local: Bool) -> String {
            CanvasAuthoringGuidance.creation(offer: offer, grant: nil, prefilling: local)
        }
        let local = guidance(local: true)
        let remote = guidance(local: false)
        #expect(local.contains(CanvasAuthoringGuidance.schema))
        for rule in ["\"step\":1", "state[event.id]=event.value", "if(event && event.id===",
                     "No action on initial render."] {
            #expect(local.contains(rule))
            #expect(!remote.contains(rule))
        }
        #expect(local.components(separatedBy: header.canvasPrefix).count == 2)
        #expect(local.components(separatedBy: offer.header).last == remote.components(separatedBy: offer.header).last)
        #expect(!local.contains("knitting"))
        #expect(!remote.contains("prefilled"))
    }
}
