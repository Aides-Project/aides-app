import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ContextScopeTests {
    @Test func auxiliaryRequestsHaveNoAmbientMemoryOrSkills() throws {
        #expect(ContextPurpose.reply.allowed.count == 7)
        #expect(!ContextPurpose.lookup.allowed.contains(.memory))
        for purpose in [ContextPurpose.title, .summary, .extraction, .review] {
            #expect(purpose.allowed.isDisjoint(with: [.skill, .reference, .memory]))
        }
        let id = UUID()
        let block = ContextBlock(.reference, citation: "R1", label: "Page 1", text: "Only evidence")
        let data = try AppJSON.encoder().encode(block)
        #expect(!String(decoding: data, as: UTF8.self).contains(id.uuidString))
        #expect(try AppJSON.decoder().decode(ContextBlock.self, from: data) == block)
    }
}
