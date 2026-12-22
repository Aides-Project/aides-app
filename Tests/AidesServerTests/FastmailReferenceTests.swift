import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct FastmailReferenceTests {
    @Test func isolation() throws {
        let context = ["area", "generation", "account"]
        let refs = try FastmailReferences(scope: context)
        let ref = try refs.issue("email", "same")
        #expect(try refs.resolve("email", ref) == "same")
        #expect(throws: ComponentAdapterError.denied) { try refs.resolve("thread", ref) }
        #expect(throws: ComponentAdapterError.denied) { try refs.resolve("email", "same") }
        #expect(throws: ComponentAdapterError.denied) { try refs.resolve("email", String(ref.dropFirst()) + "A") }
        var row: [String:CJ] = ["id":.string("same"), "threadId":.string("t"),
            "keywords":.object([:]), "mailboxIds":.object(["in":.bool(true)])]
        let version = try refs.version(.object(row))
        for i in context.indices {
            var other = context
            other[i] = "different"
            let foreign = try FastmailReferences(scope: other)
            #expect(throws: ComponentAdapterError.denied) { try foreign.resolve("email", ref) }
            #expect(try foreign.version(.object(row)) != version)
        }
        row["keywords"] = .object(["$seen":.bool(true)])
        #expect(try refs.version(.object(row)) != version)
        row["keywords"] = .object(["$seen":.bool(false)])
        #expect(throws: ComponentAdapterError.invalid) { try refs.version(.object(row)) }
    }
}
