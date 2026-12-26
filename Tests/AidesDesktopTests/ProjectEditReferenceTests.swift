import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct ProjectEditReferenceTests {
    @Test(arguments: [false, true])
    func requesterAndHostVerifyTheExactTurnAndSelectionType(_ folder: Bool) throws {
        let host = UUID(), requester = UUID(), ticket = UUID()
        let scope = ResourceScope(target: host, project: UUID(), area: UUID(), binding: UUID(),
                                  run: UUID(), folder: folder)
        let pending = scope.fields.updating("status", .string("pending"))
            .updating("id", .string(ticket.uuidString)).updating("requester", .string(requester.uuidString))
        let prompt = try #require(ResourcePrompt(pending, host: host))
        #expect(prompt.folder == folder && scope.folder == folder)
        #expect(prompt.requester == requester && prompt.target == host)
        #expect(ResourcePrompt(pending, host: requester) == nil)
        #expect(ResourcePrompt(pending.updating("run", nil), host: host) == nil)
        let ready = pending.updating("status", .string("ready")).updating("name", .string("example.md"))
        let response = try ReadyResource(ready, scope: scope, requester: requester, expected: ticket)
        #expect(response.name == "example.md")
        for field in ["project", "binding", "run", "area", "target", "requester", "purpose", "folder", "path", "id"] {
            let replaced = ready.updating(field, field == "folder" ? .bool(!folder) : .string(UUID().uuidString))
            #expect(throws: (any Error).self) {
                try ReadyResource(replaced, scope: scope, requester: requester, expected: ticket)
            }
        }
        #expect(throws: (any Error).self) {
            try ReadyResource(ready.updating("name", .string("../other")), scope: scope, requester: requester)
        }
    }
}
