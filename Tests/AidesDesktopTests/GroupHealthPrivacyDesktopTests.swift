import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct GroupHealthPrivacyDesktopTests {
    @Test func initialConsentIsEmptyAndChangingAnyMetricRequiresRenewedConsent() {
        for (provider, choices) in [("polar", ["sleep","training"]), ("googlehealth", ["sleep","activity","weight"])] {
            #expect(GroupSourceConsent.isHealth(provider))
            #expect(GroupSourceConsent.initialScope(provider, offered: choices) == nil)
            var draft = ComponentAccountDraft(declaration: provider, method: "oauth")
            #expect(draft.scopes.isEmpty && !draft.healthDisplayConsent)
            for metric in choices {
                #expect(GroupSourceConsent.label(metric, entry: provider)?.isEmpty == false)
                draft.scopeText = metric
                #expect(!draft.healthDisplayConsent)
                draft.healthDisplayConsent = true
                draft.scopeText = choices.joined(separator: ", ")
                #expect(!draft.healthDisplayConsent)
                draft.healthDisplayConsent = true
                draft.scopeText = ""
                #expect(draft.scopes.isEmpty && !draft.healthDisplayConsent)
            }
        }
        #expect(GroupSourceConsent.label("weight", entry: "polar") == nil)
        #expect(GroupSourceConsent.label("training", entry: "googlehealth") == nil)
    }

    @Test func earliestReportPageConnectorOrAccountDeadlineClearsReadings() {
        let now = Date(timeIntervalSince1970: 100)
        func deadline(_ page: Int, _ source: Int, _ account: Int?, _ report: Int?) -> HealthDisplayDeadline {
            HealthDisplayDeadline(report.map { Date(timeIntervalSince1970: Double($0)) },
                                  binding: .object(["expires": .number(Double(page))]),
                                  connector: .object(["expires": .number(Double(source))]), accountExpiry: account)
        }
        #expect(deadline(110, 120, 130, nil).remaining(at: now) == nil)
        #expect(deadline(110, 120, 130, 140).remaining(at: now) == 10)
        #expect(deadline(120, 110, 130, 140).remaining(at: now) == 10)
        #expect(deadline(130, 120, 110, 140).remaining(at: now) == 10)
        #expect(deadline(130, 120, nil, 110).remaining(at: now) == 10)
        #expect(deadline(110, 120, 100, 110).remaining(at: now) == 0)
        #expect(deadline(110, 99, 130, 110).remaining(at: now) == 0)
    }
}
