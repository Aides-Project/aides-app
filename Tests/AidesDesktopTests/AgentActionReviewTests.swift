import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct AgentActionReviewTests {
    @Test func hostReviewFlagTakesPrecedenceOverLegacyToolFlags() throws {
        var task = RunSummary(title: "Fixture", chatID: UUID(), modelID: UUID(), inputMessageID: UUID())
        task.status = .running
        let flags: [Bool?] = [nil, false, true]
        for web in flags {
            for terminal in flags {
                task.agentWeb = web
                task.agentTerminal = terminal
                for review in flags {
                    task.agentActionReview = review
                    let data = try JSONEncoder().encode(task)
                    let fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
                    #expect(fields.keys.contains("agentActionReview") == (review != nil))
                    let restored = try JSONDecoder().decode(RunSummary.self, from: data)
                    #expect(restored.agentActionReview == review)
                    if let review {
                        #expect(restored.shouldMonitorAgentActions == review)
                    } else {
                        #expect(restored.shouldMonitorAgentActions == (web == true && terminal == true))
                    }
                }
            }
        }
    }

    @Test func reviewStopsOnWithdrawalOrWhenTaskIsNoLongerRunning() {
        var task = RunSummary(title: "Fixture", chatID: UUID(), modelID: UUID(), inputMessageID: UUID())
        task.agentWeb = true
        task.agentTerminal = true
        task.status = .running
        task.agentActionReview = true
        #expect(task.shouldMonitorAgentActions)
        task.agentActionReview = false
        #expect(!task.shouldMonitorAgentActions)
        for status: WorkStatus in [.queued, .scheduled, .waiting, .waitingApproval, .completed, .failed, .cancelled] {
            task.status = status
            task.agentActionReview = true
            #expect(!task.shouldMonitorAgentActions)
            task.agentActionReview = nil
            #expect(!task.shouldMonitorAgentActions)
        }
    }

    private func prompt(_ action: String, value: String = "sample", session: String? = nil,
                        offset: Int? = nil) -> AgentActionPrompt {
        let offer = AgentToolOffer(host: UUID(), account: "fixture", searchProvider: "test", workspace: UUID())
        return AgentActionPrompt(task: UUID(), action: action, value: value, offset: offset,
                                 session: session, offer: offer, modelID: UUID())
    }

    @Test func onlyKnownActionsWithTheirOwnArguments() {
        #expect(prompt("search_web").reviewableAction)
        #expect(prompt("open_url", offset: 512).reviewableAction)
        #expect(prompt("terminal_start").reviewableAction)
        #expect(prompt("terminal_write", value: "\r", session: "T12").reviewableAction)
        #expect(prompt("terminal_stop", value: "T101", session: "T101").reviewableAction)
        #expect(!prompt("terminal_stop", value: "T2", session: "T1").reviewableAction)
        #expect(!prompt("terminal_stop", value: "T0", session: "T0").reviewableAction)
        #expect(!prompt("terminal_stop", value: "T1", session: "T1", offset: 1).reviewableAction)
        #expect(!prompt("terminal_write").reviewableAction)
        #expect(!prompt("terminal_write", session: "T1\nT2").reviewableAction)
        #expect(!prompt("terminal_start", session: "T2").reviewableAction)
        #expect(!prompt("search_web", offset: 1).reviewableAction)
        #expect(!prompt("open_url", offset: -1).reviewableAction)
        #expect(!prompt("unknown").reviewableAction)
    }

    @Test func windowReviewBindsLiteralCommandAndActiveSession() {
        let spec = #"{"columns":120,"rows":36,"directory":"/tmp/a b","command":"printf '\n'"}"#
        let start = prompt("terminal_start_in", value: spec)
        #expect(start.reviewableAction)
        #expect(start.terminalWindow?.directory == "/tmp/a b")
        #expect(!prompt("terminal_start_in", value: spec, session: "T1").reviewableAction)
        #expect(!prompt("terminal_resize", value: spec, session: "T1").reviewableAction)
        let size = #"{"columns":120,"rows":36}"#
        #expect(prompt("terminal_resize", value: size, session: "T1").reviewableAction)
        #expect(!prompt("terminal_resize", value: size).reviewableAction)
        #expect(!prompt("terminal_resize", value: size.replacing("36", with: "0"), session: "T1").reviewableAction)
    }

    @Test func escapedCopyKeepsLiteralBackslashesAndHiddenInputDistinct() {
        let original = "头\\n\n\t \r\u{1B}\u{200B}\u{202E}尾"
        let shown = prompt("terminal_write", value: original, session: "T1")
        #expect(shown.visibleActionValue == #"头\\n\n\t\u{20}\r\u{1B}\u{200B}\u{202E}尾"#)
        #expect(shown.value.utf8.elementsEqual(original.utf8))
    }

    @Test func reviewRequiresExactIDSessionBytesRecipientAndTask() throws {
        let shown = prompt("terminal_write", value: "é\n", session: "T1")
        let data = try JSONEncoder().encode(shown)
        let fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let changes = ["session": "T2", "value": "e\u{301}\n", "id": UUID().uuidString,
                       "task": UUID().uuidString, "modelID": UUID().uuidString,
                       "requester": UUID().uuidString, "attempt": UUID().uuidString]
        #expect(shown.matchesReview(shown))
        #expect(!shown.matchesReview(nil))
        for (key, value) in changes {
            var changed = fields
            changed[key] = value
            let encoded = try JSONSerialization.data(withJSONObject: changed)
            let other = try JSONDecoder().decode(AgentActionPrompt.self, from: encoded)
            if key == "value" { #expect(shown.value == other.value) }
            #expect(!shown.matchesReview(other))
        }
        let offer = try #require(fields["offer"] as? [String: Any])
        for key in ["host", "account", "workspace", "searchProvider", "executionRevision"] {
            var changed = fields
            var newOffer = offer
            newOffer[key] = UUID().uuidString
            changed["offer"] = newOffer
            let data = try JSONSerialization.data(withJSONObject: changed)
            let other = try JSONDecoder().decode(AgentActionPrompt.self, from: data)
            #expect(!shown.matchesReview(other))
        }
    }
}
