import Foundation
import NIOHTTP1
import Testing
@testable import AidesServer

struct GroupH02StripeTests {
    @Test func onlyVersionPinnedSandboxGETs() throws {
        let api = try ServiceEndpoint(official: "https://api.stripe.com")
        let authorization = ["Authorization": "Bearer rk_test_fixture-example"]
        for path in [["account"], ["invoices", "in_X3"], ["payment_intents"], ["invoices"],
                     ["invoice_payments"], ["subscriptions"], ["charges"]] {
            let url = try api.url(segments: ["v1"] + path)
            let fields = try ServiceTransport.fields(api, url: url, method: "GET", headers: authorization, size: nil)
            #expect(fields["Stripe-Version"] == ["2026-12-16.endive"])
        }
        for path in [["invoices", "in_X3", "pay"], ["refunds"], ["account", "people"], ["charges", "ch_x", "capture"]] {
            let url = try api.url(segments: ["v1"] + path)
            #expect(throws: ServiceTransportError.request) {
                try ServiceTransport.fields(api, url: url, method: "GET", headers: authorization, size: nil)
            }
        }
        let read = try api.url(segments: ["v1", "invoices"])
        for extra in [["Stripe-Version": GroupHTTP.stripeVersion], ["stripe-account": "acct_obsolete"],
                      ["sTRIPe-context": "invalid"], ["Authorization": "Bearer sk_test_fixture"],
                      ["Authorization": "Bearer rk_live_fixture"]] {
            let injected = authorization.merging(extra) { _, replacement in replacement }
            #expect(throws: ServiceTransportError.request) {
                try ServiceTransport.fields(api, url: read, method: "GET", headers: injected, size: nil)
            }
        }
        #expect(throws: ServiceTransportError.request) {
            try ServiceTransport.fields(api, url: read, method: "POST", headers: authorization, size: 0)
        }
    }
}
