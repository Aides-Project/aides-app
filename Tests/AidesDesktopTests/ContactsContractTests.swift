import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct ContactsFixture {
    let workspace = UUID(), target = UUID(), area = UUID(), installation = UUID()
    let binding = UUID(), generation = UUID(), origin = UUID()
    let source = ContactSource(identifier: "private-container", name: "Synthetic", kind: "local")

    func call(_ operation: String, _ input: [String: ComponentJSON], resource: String? = nil,
              approved: Bool = true, generation: UUID? = nil) -> AppleInvocation {
        let mutation = ["create", "update"].contains(operation)
        return AppleInvocation(workspace: workspace, origin: origin, host: nil,
                               approver: approved && mutation ? origin : nil, target: target,
                               area: area, project: nil, component: "synthetic", installation: installation,
                               binding: binding, generation: generation ?? self.generation,
                               resource: resource ?? "", profile: "apple.contacts", operation: operation,
                               input: .object(input), mutation: mutation, authorization: operation == "selectSource")
    }
}

struct ContactsContractTests {
    @Test func grantsAreScopedToSourceBindingGenerationAndAction() {
        let context = ContactsFixture()
        let reference = context.source.reference(context.call("selectSource", [:]), actions: ["search"])
        #expect(!reference.contains(context.source.identifier))
        #expect(context.source.permits(context.call("search", [:], resource: reference)))
        #expect(!context.source.permits(context.call("get", [:], resource: reference)))
        #expect(!context.source.permits(context.call("search", [:], resource: reference, generation: UUID())))
        let other = ContactSource(identifier: "other", name: "Synthetic", kind: "local")
        #expect(!other.permits(context.call("search", [:], resource: reference)))
    }

    @Test func closedInputsAndExplicitApproval() throws {
        let context = ContactsFixture()
        _ = try ContactOperation(context.call("search", ["query": .string("王")]))
        _ = try ContactOperation(context.call("duplicates", ["organization": .string("Example")]))
        let invalid: [(String, [String: ComponentJSON])] = [
            ("search", ["query": .string(" ")]),
            ("search", ["query": .string("Example"), "offset": .number(1.2)]),
            ("search", ["query": .string("Example"), "limit": .number(51)]),
            ("search", ["query": .string("Example"), "note": .bool(true)]),
            ("get", ["id": .string("X"), "field": .string("all")]),
            ("duplicates", ["email": .string("sample@example.org")]),
            ("create", ["givenName": .string("Sam")]),
            ("update", ["id": .string("X"), "selectedName": .string("Sam"), "revision": .string("Y"),
                        "field": .string("email"), "entry": .string("Z"), "value": .string("new@example.org")])
        ]
        for (operation, values) in invalid {
            #expect(throws: AppleFailure.invalid) { try ContactOperation(context.call(operation, values)) }
        }
        #expect(throws: AppleFailure.unauthorized) { try ContactOperation(context.call("create", [:], approved: false)) }
    }

    @Test func handoffBindsOnlyOneFreshMailboxAndNeverARecipientList() throws {
        func select(_ value: String, entry: String = "B", revision: String = "R") throws -> String {
            let result = ComponentJSON.object([
                "contact": .object(["id": .string("C")]), "field": .string("email"), "revision": .string("R"),
                "items": .array([.object(["id": .string("A"), "value": .string("other@example.com")]),
                                 .object(["id": .string("B"), "value": .string(value)])])])
            return try ContactHandoff.selectedEmail(from: result, contact: "C", revision: revision,
                                                    entry: entry, expected: value)
        }
        let email = "one+test@example.org"
        #expect(try select(email) == email)
        #expect(throws: AppleFailure.conflict) { try select(email, entry: "A") }
        #expect(throws: AppleFailure.conflict) { try select(email, revision: "old") }
        for value in [email + ",two@example.org", email + "\nBcc:evil", "mailto:" + email,
                      "a;b@example.org", "a<b@example.org", "a@b@c.org", "x@-bad.example"] {
            #expect(throws: AppleFailure.conflict) { try select(value) }
        }
    }
}
