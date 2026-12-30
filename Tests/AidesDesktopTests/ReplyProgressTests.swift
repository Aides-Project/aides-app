import AidesCore
import Foundation
import SwiftUI
import Testing
@testable import AidesDesktop

struct ReplyProgressTests {
    private let workspace = UUID()
    private let chat = Chat(title: "Review", role: .task)
    private let user = Message("First", role: .user)
    private let second = Message("Second", role: .user)
    private let attempt = UUID()
    private let id = UUID()
    private let start = Date(timeIntervalSince1970: 1_000)

    private func work(_ status: WorkStatus) -> RunSummary {
        var value = RunSummary(title: "Reply", chatID: chat.id, now: start, id: id)
        value.status = status
        return value
    }

    private func step(_ sequence: Int, _ phase: TaskPhase, _ status: WorkStatus = .running,
                      reason: ProgressReason? = nil) -> TaskProgress {
        TaskProgress(workspaceID: workspace, taskID: id, chatID: chat.id, originMessageID: user.id,
                     attemptID: attempt, sequence: sequence, status: status, phase: phase, verified: 1,
                     missing: phase == .gap ? 1 : 0, reason: reason, date: start)
    }

    @Test(arguments: [nil, false, true] as [Bool?])
    func missingPermissionUsesOnlyTheExplicitOriginWithoutAJournal(_ hint: Bool?) throws {
        var task = RunSummary(title: "Old", chatID: chat.id, inputMessageID: user.id)
        task.status = .waiting
        task.error = RunSummary.reselectModelAndSources
        task.reselectForNewMessage = hint
        var restored = try AppJSON.decoder().decode(RunSummary.self, from: AppJSON.encoder().encode(task))
        #expect(restored.needsFreshMessage == (hint == true))
        let rows = ChatReplyRows(chat: chat, tasks: [restored], origins: [:])
        #expect(rows.byOrigin[user.id]?.id == (hint == true ? task.id : nil))
        #expect(rows.byOrigin[second.id] == nil)
        let unrelated = ChatReplyRows(chat: Chat(title: "Unrelated", role: .task), tasks: [restored], origins: [:])
        #expect(unrelated.byOrigin.isEmpty && unrelated.legacyErrors.isEmpty)
        restored.status = .completed
        #expect(!restored.needsFreshMessage)
    }

    @Test func progressAndAssistantHaveDistinctScrollTargets() {
        let taskID = UUID()
        let step = ReplyProgressView.Identity(taskID: taskID)
        #expect(AnyHashable(step) != AnyHashable(taskID))
        #expect(step == ReplyProgressView.Identity(taskID: taskID))
    }

    @Test func olderWaitingTaskAndRetriedStreamRemainAtTheirOwnOrigin() {
        let newer = RunSummary(title: "Newer", chatID: chat.id)
        let tasks = [work(.waiting), newer]
        let rows = ChatReplyRows(chat: chat, tasks: tasks, origins: [id: user.id, newer.id: second.id])
        #expect(rows.byOrigin[user.id]?.id == id && rows.byOrigin[user.id]?.status == .waiting)
        #expect(rows.byOrigin[second.id]?.id == newer.id)
        #expect(!rows.hasDetachedPending && rows.legacyErrors.isEmpty)
        let draft = ReplyPreview(id: id, attemptID: UUID(), chatID: chat.id, originMessageID: user.id,
                                 text: "In progress", ownerAttemptID: attempt, streamGeneration: 1)
        let shown = ChatReplyRows.inserting(draft, in: [user, second])
        #expect(shown.map(\.id) == [user.id, id, second.id])
        let answer = Message("Saved", role: .assistant, id: id)
        let after = ChatReplyRows.inserting(draft, in: [user, answer, second])
        #expect(after.count == 3 && after[1].text == "Saved")
        let legacy = ChatReplyRows(chat: chat, tasks: tasks, origins: nil)
        #expect(legacy.hasDetachedPending && legacy.legacyErrors.first?.id == id)
    }

    @Test func shortRepliesAvoidFlashesAndWaitingAndCompletionBypassCoalescing() {
        let gap = step(3, .gap)
        let adjusted = step(4, .adjusted)
        let interrupted = step(5, .waiting, .waiting, reason: .deliveryUnknown)
        let finished = step(6, .completed, .completed)
        #expect(!ReplyHeadline.showsSteps(work(.running), event: gap, now: start.addingTimeInterval(1)))
        #expect(ReplyHeadline.showsSteps(work(.running), event: gap, now: start.addingTimeInterval(2)))
        #expect(!ReplyHeadline.showsSteps(work(.running), event: step(2, .started), now: start.addingTimeInterval(6)))
        #expect(ReplyHeadline.showsSteps(work(.waiting), event: interrupted, now: start))
        var display = ReplyHeadline()
        let initial = display.receive(gap, now: start)
        let delay = display.receive(adjusted, now: start.addingTimeInterval(2))
        #expect(initial == nil && delay == 3 && display.current == gap)
        let resume = display.receive(interrupted, now: start.addingTimeInterval(3))
        #expect(resume == nil && display.current == interrupted && !interrupted.requiresReview)
        let end = display.receive(finished, now: start.addingTimeInterval(4))
        #expect(end == nil && display.current == finished)
        #expect(step(1, .waiting, .waiting, reason: .approvalChanged).requiresReview)
        #expect(step(1, .waiting, .waiting, reason: .invalidCheckpoint).requiresReview)
    }

    @Test func expandedHistoryRequiresContiguousAuthorizedFactsAndFallsBackToSummary() throws {
        var history = ReplyHistory()
        let final = step(4, .completed, .completed)
        let first = TaskProgressPage(summary: final, events: [step(1, .queued, .queued), step(2, .started)],
                                     reset: false, hasMore: true)
        try history.append(first, for: work(.completed), origin: user.id)
        #expect(history.after == 2)
        let tail = TaskProgressPage(summary: final, events: [final], reset: false, hasMore: false)
        #expect(throws: ServerError.self) { try history.append(tail, for: work(.completed), origin: user.id) }
        #expect(throws: ServerError.self) { try history.append(first, for: work(.completed), origin: second.id) }
        #expect(history.after == 2)
        let reset = TaskProgressPage(summary: final, events: [], reset: true, hasMore: false)
        try history.append(reset, for: work(.completed), origin: user.id)
        #expect(history.truncated && history.events == [final])
    }

    #if DEBUG
    @MainActor @Test func evidenceCountsUseTheActiveLanguageAndKeepTheMissingCountDistinct() throws {
        let name = "reply-progress-localization-" + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: name))
        defer { preferences.removePersistentDomain(forName: name) }
        let localization = DesktopLocalization(preferences: preferences)
        let checked = step(1, .verified)
        let partial = step(2, .gap)
        DesktopLocalization.$shared.withValue(localization) {
            localization.language = .english
            #expect(ReplyProgressView.coverage(checked) == "1 checked, 0 missing")
            #expect(ReplyProgressView.coverage(partial) == "1 checked, 1 missing")
            localization.language = .simplifiedChinese
            #expect(ReplyProgressView.coverage(checked) == "已核对 1 项，缺少 0 项")
            #expect(ReplyProgressView.coverage(partial) == "已核对 1 项，缺少 1 项")
        }
    }
    #endif

    @Test func allProgressTextIsAvailableInBothLanguages() {
        let phases: [TaskPhase] = [.queued, .started, .searching, .verified, .gap, .adjusted, .ready,
                                   .waiting, .resumed, .completed, .failed, .cancelled]
        var keys = phases.map { step(2, $0).headline.key }
        keys += ["Continue reply", "Review sources", "Show steps", "Hide steps",
                 "The last request may already count toward usage. Continuing may use another request.",
                 "Some evidence was missing. Check your sources or add the missing material."]
        for key in keys {
            #expect(L10n.lookup(key, language: .english) == key)
            #expect(L10n.lookup(key, language: .simplifiedChinese) != key)
        }
    }

    @MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_CONTEXT_PREVIEW"] != nil))
    func waitingWarningWrapsInNarrowLightAndDarkLayouts() throws {
        let value = step(4, .waiting, .waiting, reason: .deliveryUnknown)
        for scheme in [ColorScheme.light, .dark] {
            let view = ReplyRecovery(workspace: Workspace(), task: work(.waiting), event: value,
                                     archived: false, canReview: true, review: {})
                .frame(width: 208)
                .environment(\.colorScheme, scheme)
            let image = try #require(ImageRenderer(content: view).cgImage)
            #expect(image.width == 208 && image.height > 42)
        }
    }
}
