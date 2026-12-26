import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct GroupXeroUIResourceTests {
    @Test func organisationsAreSelectedOnlyAfterChoosingAnAccount() throws {
        let connection = ComponentJSON.object(["id": .string("xero"), "origin": .string(XeroAppLink.origin)])
        let execution = ComponentJSON.object(["adapter": .string("host"), "profile": .object(["id": .string("xero")])])
        let read = ComponentJSON.object(["id": .string("organisations"), "connection": .string("xero"), "execution": execution])
        let invoices = read.updating("id", .string("invoices")).updating("resources", .array([.string("tenant")]))
        let connector = ComponentJSON.object(["operations": .array([read, invoices, invoices.updating("id", .string("profit"))]),
            "connections": .array([connection]),
            "resources": .array([.object(["id": .string("tenant"), "type": .string("resource")])])])
        let service = try #require(ServiceResourceSelection(connector: connector, entry: "xero", installation: "fixture"))
        let other = connection.updating("origin", .string("https://other.example"))
        #expect(ServiceResourceSelection(connector: connector.updating("connections", .array([other])),
                                         entry: "xero", installation: "fixture") == nil)
        let account = ComponentJSON.object(["id": .string(UUID().uuidString), "name": .string("Demo"),
            "entry": .string("xero"), "installation": .string("fixture"), "origin": .string(XeroAppLink.origin),
            "declaration": .string("xero"), "method": .string("oauth"), "scopes": .array([.string("invoices.read")]),
            "serviceOperations": .array([.string("organisations"), .string("invoices")])])
        let directory = ComponentJSON.object(["entry": .string("xero"), "installation": .string("fixture"),
            "connection": account["id"]!, "operations": .array([.string("organisations")])])
        let unbound = directory.updating("operations", account["serviceOperations"])
        #expect(service.discoveryOnly(unbound, account: account) == "organisations")
        #expect(service.discoveryOnly(unbound.updating("operations", .array([.string("invoices")])), account: account) == nil)
        #expect(!service.valid(unbound, account: account))
        #expect(service.valid(directory, account: account))
        let tenant = "acebc0a0-c07f-4f36-9b92-c83653c181cf"
        let binding = unbound.updating("resources", .array([.string(tenant)]))
        #expect(service.valid(binding, account: account))
        #expect(!service.valid(binding.updating("operations", .array([.string("profit")])), account: account))
        for malformed in [tenant.uppercased(), "00000000-0000-0000-0000-000000000000", "Demo", tenant + " ", "https://example.org"] {
            #expect(!service.validID(malformed))
        }
        let second = account.updating("id", .string(UUID().uuidString))
        #expect(!service.valid(binding, account: second))
        #expect(!service.valid(binding, account: account.updating("installation", .string("other"))))
        let switched = service.switching(binding, to: second.fieldID)
        #expect(switched.strings("resources").isEmpty && switched.strings("operations").isEmpty)
        #expect(!switched.flag("eligible"))
        #expect(!service.valid(switched, account: second))
    }

    @Test func invoiceAccessIsRequiredAndReportAccessIsOptional() {
        var draft = ComponentAccountDraft(name: "Demo", declaration: "xero", method: "oauth", scopeText: "reports.read")
        #expect(draft.missingServiceScopes("xero") == ["invoices.read"])
        draft.scopeText = "invoices.read"
        #expect(draft.missingServiceScopes("xero").isEmpty)
        #expect(draft.browserRequired(entry: "xero", choices: []))
        #expect(XeroConsent.permission("invoices.read") != XeroConsent.permission("reports.read"))
        #expect(XeroConsent.permission("write") == nil)
    }
}
