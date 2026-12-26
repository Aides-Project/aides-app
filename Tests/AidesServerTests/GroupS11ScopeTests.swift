import AidesCore
import Foundation
import Testing
@testable import AidesServer

enum StripeSample {
    static let account = "acct_Sandbox42"
    static func query(_ operation: String, _ fields: [String:CJ] = [:], caller: String = "view",
                      subject: String = account, selector: String = account,
                      scopes: Set<String>? = nil) throws -> StripeQuery {
        try StripeQuery(operation: operation, caller: caller,
                        input: .object(fields.merging(["resource": .string(account)]) { first, _ in first }),
                        selector: selector, settings: .object(["resources": .array([.string(account)])]),
                        subject: subject, scopes: scopes ?? Set(StripeQuery.routes.flatMap(\.scopes)),
                        date: Date(timeIntervalSince1970: 1_736_942_400)) // 2025-01-15 12:00 UTC
    }
}

struct GroupS11ScopeTests {
    @Test func restrictedSandboxRoutes() throws {
        let endpoint = try ServiceEndpoint(official: StripeQuery.origin)
        #expect(StripeQuery.routes.count == 6)
        for route in StripeQuery.routes {
            #expect(route.profile == "stripe" && route.action == "read" && route.methods == ["token"])
            #expect(route.requiresResource && route.uses == [.display] && !route.callers.contains("agent"))
            #expect(route.callers.contains("widget") == (route.operation == "overdue"))
            #expect(throws: ComponentAdapterError.denied) { try route.requirePurposes(nil) }
        }
        for path in [["v1","refunds"], ["v1","invoices","in_42","pay"], ["v1","subscriptions","sub_42"]] {
            for command in [ServiceCommand.post(.object([:])), .delete, .patch(.object([:]))] {
                #expect(throws: ComponentAdapterError.denied) {
                    try command.prepare(on: endpoint, path: path, action: "read", headers: [:], profile: "stripe")
                }
            }
        }
    }

    @Test func oneAccountAndExplicitCapabilities() throws {
        _ = try StripeSample.query("overdue", caller: "widget", scopes: ["invoices.read"])
        #expect(throws: ComponentAdapterError.denied) { try StripeSample.query("payments", subject: "acct_Other") }
        #expect(throws: ComponentAdapterError.denied) { try StripeSample.query("payments", selector: "acct_Else") }
        #expect(throws: ComponentAdapterError.denied) { try StripeSample.query("payments", ["resource": .string("acct_B")]) }
        #expect(throws: ComponentAdapterError.denied) { try StripeSample.query("invoices", caller: "widget") }
        #expect(throws: ComponentAdapterError.denied) { try StripeSample.query("overdue", caller: "agent") }
        #expect(throws: ComponentAdapterError.denied) { try StripeSample.query("refund") }
        #expect(throws: ComponentAdapterError.denied) { try StripeSample.query("charges", scopes: ["charges.write"]) }
        #expect(throws: ComponentAdapterError.denied) {
            try StripeSample.query("allocations", ["id": .string("in_A")], scopes: ["invoices.read"])
        }
        for key in ["expand", "url", "account", "starting_after", "limit", "customer", "livemode", "headers"] {
            #expect(throws: ComponentAdapterError.denied) { try StripeSample.query("payments", [key: .string("x")]) }
        }
        for id in ["in_A/pay", "pi_42", "", "in_..", "in_x?q=1"] {
            #expect(throws: ComponentAdapterError.invalid) { try StripeSample.query("allocations", ["id": .string(id)]) }
        }
    }

    @Test func utcWindowAndFilters() throws {
        let sample = try StripeSample.query("payments", ["currency": .string("jPy"), "state": .string("succeeded")])
        #expect(sample.currency == "JPY")
        let window = try #require(sample.window)
        #expect(window.end == sample.now)
        #expect(StripeQuery.Window.label(window.start) == "2024-12-17")
        let leap = try #require(StripeSample.query("subscriptions", ["from": .string("2024-02-29"),
                                                                    "to": .string("2024-03-01")]).window)
        #expect(leap.end - leap.start == 172799)
        for (key, value) in [("to","2024-02-30"), ("from","2025-01-16"), ("to","2026-01-01"), ("from","2023-01-01"),
                             ("state","settled"), ("currency","EU"), ("page","41"), ("page","00")] {
            #expect(throws: ComponentAdapterError.invalid) { try StripeSample.query("payments", [key: .string(value)]) }
        }
    }
}
