import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ResourceChoicePresentationTests {
    @Test func malformedRequestsAreNotAnEmptyQueue() throws {
        let host = UUID()
        let scope = ResourceScope(target: host, project: UUID(), area: UUID(), previous: nil,
                                  platform: .trustedMac, canReport: false)
        let prompt = scope.fields.updating("id", .string(UUID().uuidString))
            .updating("status", .string("pending")).updating("requester", .string(UUID().uuidString))
        func list(_ items: [ComponentJSON]) -> ComponentJSON { .object(["items": .array(items)]) }
        #expect(try ResourceNotice.prompts(list([]), host: host).isEmpty)
        #expect(try ResourceNotice.prompts(list([prompt]), host: host).count == 1)
        for response in [ComponentJSON.object([:]), list([prompt, prompt]), list([prompt.updating("target", nil)])] {
            #expect(throws: ServerError.self) { try ResourceNotice.prompts(response, host: host) }
        }
        #expect(throws: ServerError.self) { try ResourceNotice.options(list([prompt]), scope: scope) }
    }

    @Test func authorizedChoicesUseCodesOnlyForCollisions() throws {
        let scope = ResourceScope(target: UUID(), project: UUID(), area: UUID(), previous: nil,
                                  platform: .trustedMac, canReport: false)
        let rows = ["AAAAAAAA-1000-0000-0000-000000000000", "AAAAAAAA-2000-0000-0000-000000000000"].map { id in
            ComponentJSON.object(["reuse": .string(id), "name": .string("B · A"), "folder": .bool(true)])
        }
        let choices = try ResourceNotice.options(.object(["items": .array(rows)]), scope: scope)
        #expect(ResourceNotice.title(choices[0], among: [choices[0]]) == "B · A")
        #expect(ResourceNotice.title(choices[0], among: choices) != ResourceNotice.title(choices[1], among: choices))
    }
}
