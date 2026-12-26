import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupH06TokenTests {
    @Test func stripeRejectsIncompletePairEvenWithAnotherUsableAction() throws {
        let source = try #require(ComponentServiceSource.source("stripe"))
        let operations = StripeQuery.routes.map { route in
            CJ.object(["id":.string(route.operation), "connection":.string("stripe"),
                "availability":.array([.string("view")]), "execution":.object(["adapter":.string("host"),
                    "capability":.string("service"), "action":.string("read"),
                    "profile":.object(["id":.string("stripe")])])])
        }
        let definition = CJ.object(["operations":.array(operations),
            "connections":.array([.object(["id":.string("stripe"), "origin":.string(source.origin)])])])
        let grant = try ServiceSourceGrant(source:source, component:source.component, definition:definition, catalog:StripeQuery.routes)
        func account(_ scopes: [String]) throws -> HostAccount {
            try HostAccount.decode(.object(["id":.id(UUID()), "generation":.id(UUID()), "workspace":.id(UUID()),
                "owner":.id(UUID()), "installation":.id(UUID()), "entry":.string("stripe"), "declaration":.string("stripe"),
                "origin":.string(source.origin), "name":.string("Sandbox"), "method":.string("token"),
                "subject":.string("acct_Test42"), "privateNetwork":.bool(false),
                "permissions":.array(scopes.map(CJ.string))]))
        }
        let allocations = try #require(operations.first { $0["id"] == .string("allocations") })
        try grant.validate(account(["invoices.read"]))
        try grant.validate(account(["payments.read","charges.read","subscriptions.read"]))
        try grant.validate(account(["invoices.read","allocations.read"]),operation:allocations)
        #expect(throws:ComponentAdapterError.denied) { try grant.validate(account(["invoices.read"]),operation:allocations) }
        #expect(throws:ComponentAdapterError.denied) { try grant.validate(account(["allocations.read"])) }
        #expect(throws:ComponentAdapterError.denied) { try grant.validate(account(["payments.read","allocations.read"])) }
    }
}
