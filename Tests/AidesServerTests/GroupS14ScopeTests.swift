import AidesCore
import Foundation
import Testing
@testable import AidesServer

enum XeroSample {
    static let tenant = "11111111-1111-1111-1111-111111111111"
    static let other = "22222222-2222-2222-2222-222222222222"
    static func scope(_ operation: String = "invoices", caller: String = "view", tenant: String? = tenant,
                      input: [String:CJ] = [:], subject: String = String(repeating: "a", count: 32),
                      scopes: Set<String> = ["invoices.read"], now: String = "2024-02-29") throws -> XeroScope {
        var fields = input
        if let tenant, fields["resource"] == nil { fields["resource"] = .string(tenant) }
        return try XeroScope(operation: operation, caller: caller, input: .object(fields), selector: tenant,
            settings: .object(["resources": .array([.string(Self.tenant)])]), subject: subject,
            scopes: scopes, now: XeroScope.date(now))
    }
}

struct GroupS14ScopeTests {
    @Test func grantsAndTenants() throws {
        for route in XeroScope.routes {
            #expect(route.action == "read")
            #expect(route.methods == ["oauth"])
            #expect(route.uses == [.display])
            #expect(throws: ComponentAdapterError.denied) { try route.requirePurposes(nil) }
            #expect(!route.callers.contains("agent"))
            #expect(route.callers.contains("widget") == (route.operation == "week"))
        }
        _ = try XeroSample.scope("organisations", tenant: nil)
        _ = try XeroSample.scope("profit", scopes: ["reports.read", "invoices.read"])
        #expect(throws: ComponentAdapterError.denied) { try XeroSample.scope("profit") }
        #expect(throws: ComponentAdapterError.denied) { try XeroSample.scope("organisations") }
        #expect(throws: ComponentAdapterError.denied) { try XeroSample.scope(tenant: nil) }
        #expect(throws: ComponentAdapterError.denied) { try XeroSample.scope(tenant: XeroSample.other) }
        #expect(throws: ComponentAdapterError.denied) { try XeroSample.scope(subject: "oauth") }
        #expect(throws: ComponentAdapterError.denied) { try XeroSample.scope(caller: "widget") }
        #expect(throws: ComponentAdapterError.denied) { try XeroSample.scope(caller: "agent") }
        #expect(throws: ComponentAdapterError.denied) { try XeroSample.scope("void") }
        #expect(throws: ComponentAdapterError.denied) { try XeroSample.scope(scopes: ["invoices.read", "write"]) }
        for field in ["resource", "headers", "url", "where", "order", "Statuses"] {
            #expect(throws: ComponentAdapterError.denied) { try XeroSample.scope(input: [field: .string(XeroSample.other)]) }
        }
    }

    @Test func datesAndParameters() throws {
        let month = try XeroSample.scope("payables")
        #expect(month.from == "2024-02-01" && month.to == "2024-02-29")
        let week = try XeroSample.scope("week", caller: "widget", now: "2025-01-01")
        #expect(week.from == "2024-12-30" && week.to == "2025-01-05")
        for pair in [("from","2025-02-29"), ("to","2023-02-01"), ("to","2025-02-01"),
                     ("side","all"), ("page","01"), ("page","41"), ("page","0"), ("from","2024-02-01 and true")] {
            #expect(throws: ComponentAdapterError.invalid) { try XeroSample.scope(input: [pair.0: .string(pair.1)]) }
        }
        #expect(throws: ComponentAdapterError.invalid) { try XeroSample.scope("invoice", input: ["id": .string("../")]) }
    }
}
