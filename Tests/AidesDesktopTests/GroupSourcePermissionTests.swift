import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct GroupSourcePermissionTests {
    @Test func stripeAllocationPairIsExplicitAndUnrelatedReadsAreIndependent() throws {
        let source = try #require(ComponentServiceSource.source("stripe"))
        let all = ["invoices.read","allocations.read","payments.read","charges.read","subscriptions.read"]
        let choices = [ComponentJSON.object(["id":.string("stripe"),"origin":.string(source.origin)])]
        for mask in 0..<(1 << all.count) {
            let selected = all.indices.filter { mask & (1 << $0) != 0 }.map { all[$0] }
            var draft = ComponentAccountDraft(name:"Sandbox",subject:"acct_Test42",scopeText:selected.joined(separator:","))
            draft.prepareService(source)
            let missing = selected.contains("allocations.read") && !selected.contains("invoices.read")
            #expect(draft.missingServiceScopes("stripe") == (missing ? ["invoices.read"] : []))
            let fields = draft.serviceFields(installation:"fixture",entry:"stripe",choices:choices,
                                             replacing:nil,manualScopes:all,profile:nil)
            if missing || selected.isEmpty {
                #expect(fields == nil)
            } else {
                #expect(fields?["scopes"] == .array(selected.map(ComponentJSON.string)))
            }
            #expect(draft.scopes == selected)
        }
        for scope in all { #expect(GroupSourceConsent.label(scope,entry:"stripe") != nil) }
    }
}
