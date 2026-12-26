import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct LegacyChatProjectionTests {
    @Test func unnegotiatedHostCanOnlySupplyDurableText() throws {
        let secret = Message("Expired", role: .assistant)
            .displaying("Temporary answer", until: Date.now.addingTimeInterval(60))
        let block = MessageBlock(id: "b1", kind: "code", fallback: "Example", text: "let x = 0")
        let rich = Message("Summary", role: .assistant, presentation: .init(blocks: [block]))
        let payload = try AppJSON.encoder().encode([secret, rich])
        let decoder = AppJSON.decoder()
        decoder.userInfo[.legacyChatProjection] = true
        let old = try decoder.decode([Message].self, from: payload)
        #expect(old.map(\.text) == ["Expired", "Summary"])
        #expect(old.allSatisfy { $0.privateReplyExpiry == nil && $0.presentation == nil })
        let current = try AppJSON.decoder().decode([Message].self, from: payload)
        #expect(current[0].text == "Temporary answer")
        #expect(current[1].presentation == rich.presentation)
    }
}
