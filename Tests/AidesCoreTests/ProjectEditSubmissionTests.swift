import Foundation
import Testing
@testable import AidesCore

struct ProjectEditSubmissionTests {
    @Test func proposalContainsOnlyScopedReferencesAndValidatedInputs() throws {
        let item = ProjectEditInput(kind: .modify, name: "one.txt", text: "after")
        func request(_ items: [ProjectEditInput], tickets: [UUID] = [UUID()]) throws -> ProjectEditSubmission {
            try .init(binding: UUID(), target: UUID(), items: items, tickets: tickets)
        }
        let good = try request([item])
        let data = try AppJSON.encoder().encode(good)
        #expect(try AppJSON.decoder().decode(ProjectEditSubmission.self, from: data) == good)
        #expect(throws: (any Error).self) { try request([item], tickets: []) }
        #expect(throws: (any Error).self) { try request([item], tickets: [item.id]) }
        #expect(throws: (any Error).self) { try request([.init(kind: .delete, name: "../outside")]) }
        #expect(throws: (any Error).self) { try request([.init(kind: .delete, name: "Check.sh")]) }
        #expect(throws: (any Error).self) {
            try request([.init(kind: .move, name: "safe.md", destination: "other.sh")])
        }
        for key in ["path", "device", "requester", "folder", "grantor", "approver", "pins"] {
            let field = "\"\(key)\":\"bad\","
            let json = String(decoding: data, as: UTF8.self)
            for injected in ["{" + field + json.dropFirst(),
                             json.replacingOccurrences(of: "\"kind\":", with: field + "\"kind\":")] {
                #expect(throws: (any Error).self) {
                    try AppJSON.decoder().decode(ProjectEditSubmission.self, from: Data(injected.utf8))
                }
            }
        }
    }
}
