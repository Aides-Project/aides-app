import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct RuleHandoffPresentationTests {
    private let id = UUID()
    private let now = Date(timeIntervalSince1970: 40_000)

    private func page(_ action: String = "pauseRule", enabled: Bool = false,
                      display: String = "每日提醒") -> OperationDetails {
        let change = "enabled = " + String(enabled)
        let detail = ComponentJSON.object([
            "operation": .string("Pause automation"), "effects": .array([.string("update")]),
            "target": .string("工作"), "resources": .array([.string("每日提醒")]),
            "account": .string(""), "arguments": .string(change), "management": .string(action)
        ])
        let row = ComponentJSON.object([
            "review": detail, "operationID": .string(id.uuidString),
            "summary": .string(["Pause automation", "update", "工作", "", display, change].joined(separator: "\n")),
            "digest": .string(String(repeating: "b", count: 64)), "timestamp": .number(now.timeIntervalSince1970)
        ])
        return OperationDetails(entries: [], sequence: 4, componentReview: row)
    }

    @Test func sharesSettingsConfirmationAndSubmitsTheReviewedDecisionOnly() async throws {
        let details = page()
        var votes = [OperationDecision]()
        let confirmation = try #require(details.pauseRuleConfirmation {
            if let vote = details.decision(approve: true, at: now) { votes.append(vote) }
        })
        #expect(confirmation.title == L10n.text("Automations"))
        #expect(confirmation.button == L10n.text("Pause"))
        #expect(confirmation.summary == "每日提醒\n工作 · " + L10n.text("Pause"))
        #expect(votes.isEmpty)
        try await confirmation.perform()
        #expect(votes.count == 1 && votes.first?.id == id && votes.first?.approve == true)
        #expect(details.decision(approve: false, at: now)?.approve == false)
        #expect(details.decision(approve: true, at: now.addingTimeInterval(300)) == nil)
    }

    @Test func cannotMislabelAnotherOperationAsAPause() {
        #expect(page("removeRule").pauseRuleConfirmation {} == nil)
        #expect(page(enabled: true).pauseRuleConfirmation {} == nil)
        let stale = page(display: "Other rule")
        #expect(stale.pauseRuleConfirmation {} == nil)
        #expect(stale.control(at: now) == .stop)
    }
}
