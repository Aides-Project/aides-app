import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct OperationPresentationTests {
    private let now = Date(timeIntervalSince1970: 5_000)

    private func detail(_ status: OperationStatus, action: ProjectAction = .validate,
                        reason: String = "ask", changes: String? = nil) -> OperationDetail {
        OperationDetail(id: UUID(), action: action, target: "check.sh", environment: .seatbelt, status: status,
                        fingerprint: "bound", expires: now.addingTimeInterval(60), reason: reason,
                        exitCode: nil, sequence: 7, deviceName: "Fixture", scriptDigest: "digest",
                        payloadBytes: 30, changes: changes)
    }

    @Test func reviewOnlyUsesPendingAuthoritativeSequenceAndExpiry() throws {
        let item = detail(.pending, reason: "reviewUnavailable")
        let page = OperationDetails(entries: [detail(.verified, action: .inspect), item], sequence: 7)
        #expect(page.control(at: now) == .review)
        let once = try #require(page.decision(approve: true, at: now))
        #expect(once.id == item.id && once.fingerprint == item.fingerprint && once.sequence == 7 && once.approve)
        #expect(page.decision(approve: false, at: now)?.approve == false)
        #expect(page.control(at: now.addingTimeInterval(60)) == .expired)
        #expect(page.decision(approve: true, at: now.addingTimeInterval(61)) == nil)
        #expect(OperationDetails(entries: [item], sequence: 6).control(at: now) == .stop)
        #expect(OperationDetails(entries: [item]).control(at: now) == .stop)
        #expect(OperationDetails(entries: [item, item], sequence: 7).control(at: now) == .stop)
        let hiddenReport = detail(.pending, action: .createReport)
        #expect(OperationDetails(entries: [hiddenReport], sequence: 7).control(at: now) == .stop)
        let report = detail(.pending, action: .createReport, changes: "# Fixture")
        #expect(OperationDetails(entries: [report], sequence: 7).control(at: now) == .review)
    }

    @Test func waitingAfterDispatchUsesVerificationAndCannotApproveOrRepeatUnknownExecution() {
        for (item, action) in [(detail(.denied), OperationDetails.Control.stop), (detail(.failed), .stop),
                               (detail(.pending, reason: "blocked"), .stop), (detail(.unknown), .stop),
                               (detail(.unknown, action: .createReport), .verify),
                               (detail(.dispatched), .verify), (detail(.verified), .resume),
                               (detail(.approved), .resume)] {
            let page = OperationDetails(entries: [item], sequence: 7)
            #expect(page.control(at: now) == action)
            #expect(page.decision(approve: true, at: now) == nil)
        }
        #expect(OperationDetails(entries: [], sequence: 7).control(at: now) == .resume)
        #expect(OperationDetails(entries: []).control(at: now) == .stop)
    }

    @Test func projectHistoryRemainsAtOriginalMessageWithoutIncrementalSync() {
        var chat = Chat(title: "Synthetic", role: .task)
        let user = Message("Request", role: .user)
        var task = RunSummary(title: "Reply", chatID: chat.id, inputMessageID: user.id)
        task.hasOperations = true
        chat.messages = [user, Message("Done", role: .assistant, id: task.id)]
        for status in [WorkStatus.waiting, .failed, .cancelled, .completed] {
            task.status = status
            let rows = ChatReplyRows(chat: chat, tasks: [task], origins: nil)
            #expect(rows.byOrigin[user.id]?.id == task.id && rows.legacyErrors.isEmpty)
        }
        task.hasOperations = nil
        #expect(ChatReplyRows(chat: chat, tasks: [task], origins: nil).byOrigin.isEmpty)
    }

    @Test func approvalLabelsAndOperationReasonsAreLocalized() {
        for reason in ["ask", "manual", "reviewUnavailable", "reviewSuggested", "blocked", "denied",
                       "interrupted", "unavailable", "unknown", "verified", "failed", "approved", "dispatched"] {
            let key = detail(.pending, reason: reason).reasonLabel.key
            #expect(L10n.lookup(key, language: .simplifiedChinese) != key)
        }
    }
}
