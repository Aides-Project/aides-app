import AidesCore
import Foundation
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ChatSubagentProgressTests {
    private let workspaceID = UUID(), chat = UUID(), taskID = UUID(), origin = UUID(), attempt = UUID()
    private let now = Date(timeIntervalSince1970: 10_000)

    private func task(_ status: WorkStatus) -> RunSummary {
        var value = RunSummary(title: "Reply", chatID: chat, now: now, id: taskID, inputMessageID: origin)
        value.status = status
        if status == .running { value.followUpAttemptID = attempt }
        return value
    }

    private func event(_ seq: Int, _ agents: [SubagentProgress]?, status: WorkStatus = .running,
                       owner: UUID? = nil) -> TaskProgress {
        var value = TaskProgress(workspaceID: workspaceID, taskID: taskID, chatID: chat, originMessageID: origin,
                                 attemptID: owner ?? attempt, sequence: seq, status: status,
                                 phase: status == .completed ? .completed : .searching,
                                 verified: 0, missing: 0, date: now)
        value.subagents = agents
        return value
    }

    @Test func cloudSubtasksNeedAnExplicitGrantAndASupportingHost() throws {
        let workspace = Workspace(preview: true)
        let draft = Chat(title: "Draft", role: .task, areaID: UUID())
        let subscription = try #require(workspace.state.cloudConnections?.first { $0.method == .chatGPTSubscription })
        let enabled = workspace.state.enableCloudConnection(subscription.id)
        try #require(enabled)
        let cloud = try #require(workspace.state.chatModels.first { $0.connectionID == subscription.id })
        let target = try #require(ChatTurnTarget(workspace, chat: draft, model: cloud))
        let tool = TurnOption(UUID(), .progress, "Tasks", "", eligible: true)
        let file = TurnOption(UUID(), .reference, "Memo", "", eligible: false)
        let legacy = ContextOptions(revision: 4, items: [tool, file])
        var modern = legacy
        modern.subagentVersion = 1
        modern.sharedSubagentVersion = 1
        var pick = target.initialSelection(4)
        pick.lookup = true
        pick.approved = [tool.id]
        #expect(pick.subagents == nil && target.accepts(pick, in: legacy))
        let plain = ChatReviewBaseline(pick)
        pick.subagents = true
        #expect(!plain.matches(pick))
        #expect(!target.accepts(pick, in: legacy))
        #expect(target.accepts(pick, in: modern))
        #expect(pick.excludesProjectCheck)
        #expect(workspace.selectedMaterialIssue(pick, in: draft.id, attached: true) != nil)
        #expect(workspace.selectedMaterialIssue(pick, in: draft.id, attached: false) == nil)
        workspace.files.targets[draft.id] = UUID()
        #expect(workspace.selectedMaterialIssue(pick, in: draft.id, attached: false) != nil)
        var future = modern
        future.subagentVersion = 2
        #expect(!target.accepts(pick, in: future))
        let conflicts: [(inout TurnSelection) -> Void] = [
            { $0.approved = []; $0.lookup = false }, { $0.approved.append(file.id) },
            { $0.record = UUID() }, { $0.analysisDocuments = [tool.id] },
            { $0.selectedOnly = true }, { $0.messageOnly = true }
        ]
        for change in conflicts {
            var invalid = pick
            change(&invalid)
            #expect(!target.accepts(invalid, in: modern))
        }
        var selectedOnly = pick
        selectedOnly.useOnlyMaterial(true)
        #expect(selectedOnly.subagents == nil && !selectedOnly.lookup)
        pick.remove(tool.id)
        #expect(pick.subagents == nil && pick.lookup)
        let local = try #require(workspace.state.chatModels.first { $0.kind.isLocal })
        let device = try #require(ChatTurnTarget(workspace, chat: draft, model: local))
        var wrongRoute = device.initialSelection(4)
        wrongRoute.subagents = true
        #expect(!device.accepts(wrongRoute, in: modern))
        let index = try #require(workspace.state.cloudConnections?.firstIndex { $0.id == subscription.id })
        workspace.state.cloudConnections?[index].credentialRevision = nil
        let old = try #require(ChatTurnTarget(workspace, chat: draft, model: cloud))
        #expect(!old.supportsSubagents(in: modern))
    }

    @Test func stopsTheDisplayedChildEvenIfASiblingFinishesButNeverANewRound() throws {
        let parent = task(.running)
        var one = SubagentProgress(id: UUID(), ordinal: 1, local: false, source: .tasks)
        var two = SubagentProgress(id: UUID(), ordinal: 2, local: false, source: .notes)
        one.start(at: now)
        two.start(at: now)
        let displayed = event(4, [one, two])
        #expect(ReplyHeadline.showsSteps(parent, event: displayed, now: now))
        two.finish(.completed, at: now)
        let changed = event(5, [one, two])
        let stop = try #require(changed.cancellation(of: one, displayed: displayed, task: parent, workspace: workspaceID))
        #expect(stop.attemptID == attempt && stop.round == 1)
        #expect(changed.cancellation(of: one, displayed: displayed, task: parent, workspace: UUID()) == nil)
        let first = one
        one.finish(.completed, at: now)
        let complete = event(6, [one, two])
        one.followUp()
        one.start(at: now)
        let next = event(8, [one, two])
        for invalid in [event(3, [first, two]), event(5, [first, two], owner: UUID()), event(5, nil),
                        event(5, [first, first]), complete, next] {
            #expect(invalid.cancellation(of: first, displayed: displayed, task: parent, workspace: workspaceID) == nil)
        }
        #expect(next.cancellation(of: one, displayed: next, task: parent, workspace: workspaceID)?.round == 2)
    }

    @Test func correctedReportKeepsItsDocumentAndUsageButNeedsANewStop() throws {
        let parent = task(.running)
        var item = SubagentProgress(id: UUID(), ordinal: 1, local: true, source: .document,
                                    sourceOrdinal: 2, continuing: true)
        item.start(at: now)
        item.account(modelCalls: 1, inputTokens: 367, outputTokens: 80)
        let original = item
        let first = event(2, [original])
        let pending = PendingSubagentStop(workspaceID: workspaceID, taskID: taskID, attemptID: attempt,
                                          childID: item.id, round: item.round)
        #expect(pending.isCurrent(in: first))
        item.finish(.failed, at: now, failure: .unverified)
        let failed = event(3, [item])
        #expect(failed.validatedSubagents(for: parent)?.first?.failure == .unverified)
        #expect(!pending.isCurrent(in: failed))
        item.correct()
        let queue = event(4, [item])
        let queued = try #require(queue.validatedSubagents(for: parent)?.first)
        #expect(queued.stage == .queued && queued.failure == nil && queued.round == 2)
        #expect(queued.id == original.id && queued.ordinal == 1 && queued.sourceOrdinal == 2)
        #expect(queued.modelCalls == 1 && queued.inputTokens == 367 && queued.outputTokens == 80)
        #expect(ChatSubagentProgress.title(queued) == ChatSubagentProgress.title(original))
        item.start(at: now)
        let active = event(5, [item])
        #expect(!pending.isCurrent(in: active))
        #expect(active.cancellation(of: original, displayed: first, task: parent, workspace: workspaceID) == nil)
        #expect(active.cancellation(of: queued, displayed: queue, task: parent, workspace: workspaceID)?.round == 2)
    }

    @Test func aPendingStopSurvivesSiblingProgressUntilTheHostReportsTheOutcome() {
        var one = SubagentProgress(id: UUID(), ordinal: 1, local: false, source: .tasks)
        var two = SubagentProgress(id: UUID(), ordinal: 2, local: false, source: .notes)
        one.start(at: now)
        two.start(at: now)
        let stop = PendingSubagentStop(workspaceID: workspaceID, taskID: taskID, attemptID: attempt,
                                       childID: two.id, round: two.round)
        var pending = Set([stop])
        let duplicate = pending.insert(stop)
        #expect(!duplicate.inserted)
        one.finish(.completed, at: now)
        let update = event(5, [one, two])
        #expect(stop.isCurrent(in: update))
        #expect(update.subagents?.last?.stage == .running)
        #expect(!stop.isCurrent(in: event(6, [one, two], owner: UUID())))
        #expect(!stop.isCurrent(in: nil))
        var cancelled = two
        cancelled.finish(.cancelled, at: now)
        #expect(!stop.isCurrent(in: event(6, [one, cancelled])))
        two.finish(.completed, at: now)
        #expect(!stop.isCurrent(in: event(6, [one, two])))
        two.followUp()
        #expect(!stop.isCurrent(in: event(7, [one, two])))
    }

    @Test func archivedResultsRetainChildStatusAndRejectAnEarlierAttempt() throws {
        var item = SubagentProgress(id: UUID(), ordinal: 1, local: true, source: .document)
        let parent = task(.completed)
        let turn = ChatTurnIdentity(workspaceID: workspaceID, areaID: nil, projectID: nil, chatID: chat,
                                    originMessageID: origin, taskID: taskID, attemptID: attempt)
        item.start(at: now)
        #expect(event(7, [item], status: .completed).validatedSubagents(for: parent) == nil)
        item.finish(.timedOut, at: now)
        let final = event(7, [item], status: .completed)
        var history = ReplyHistory()
        let summary = TaskProgressPage(summary: final, events: [], reset: true, hasMore: false)
        try history.append(summary, for: parent, origin: origin, turn: turn)
        #expect(history.events.last?.validatedSubagents(for: parent) == [item])
        #expect(!event(7, [item], status: .completed, owner: UUID()).isResult(for: turn))
        #expect(event(7, nil, status: .completed).validatedSubagents(for: parent) == nil)
    }

    @Test func resumedHistoryRetainsOnlyTheClosedSnapshotOfTheEarlierAttempt() throws {
        var child = SubagentProgress(id: UUID(), ordinal: 1, local: true, source: .message)
        let queued = event(1, [child])
        child.start(at: now)
        let running = event(2, [child])
        child.finish(.cancelled, at: now)
        var pause = TaskProgress(workspaceID: workspaceID, taskID: taskID, chatID: chat, originMessageID: origin,
                                 attemptID: attempt, sequence: 3, status: .waiting, phase: .waiting,
                                 verified: 0, missing: 0, date: now)
        pause.subagents = [child]
        var history = ReplyHistory()
        let page = TaskProgressPage(summary: pause, events: [queued, running, pause], reset: false, hasMore: false)
        try history.append(page, for: task(.waiting), origin: origin)
        #expect(history.activity.count == 1 && history.activity.first?.interruptedSubagents == nil)
        let later = event(4, nil, status: .completed, owner: UUID())
        try history.append(.init(summary: later, events: [later], reset: false, hasMore: false),
                           for: task(.completed), origin: origin)
        #expect(history.activity.compactMap(\.interruptedSubagents) == [[child]])
        #expect(history.events.last?.validatedSubagents(for: task(.completed)) == nil)
    }

    #if DEBUG
    @Test func numberedSourcesRetainTheirOwnOrderAndShowOnlyTheRecordedOutcome() throws {
        let item = SubagentProgress(id: UUID(), ordinal: 2, local: true, source: .message, sourceOrdinal: 1)
        let first = SubagentProgress(id: UUID(), ordinal: 1, local: false, source: .document, sourceOrdinal: 2)
        let second = SubagentProgress(id: UUID(), ordinal: 2, local: false, source: .document, sourceOrdinal: 1)
        var page = SubagentProgress(id: UUID(), ordinal: 1, local: false, source: .tasks)
        page.start(at: now)
        page.continueReading()
        page.start(at: .now)
        var follow = second
        follow.start(at: now)
        follow.finish(.completed, at: now)
        follow.followUp()
        follow.start(at: .now)
        var failed = first
        failed.start(at: now)
        failed.finish(.failed, at: now, failure: .unverified)
        var missing = first
        missing.start(at: now)
        missing.finish(.failed, at: now, failure: .missingSource)
        var interrupted = first
        interrupted.start(at: now)
        interrupted.finish(.failed, at: now, failure: .request)
        var stopped = second
        stopped.start(at: now)
        stopped.finish(.cancelled, at: now, sentToCloud: true)
        var cancelled = first
        cancelled.finish(.cancelled, at: now)
        var finished = page
        finished.finish(.completed, at: .now)
        for other in [item, page, follow, failed, missing, interrupted, cancelled, finished] {
            #expect(ChatSubagentProgress.stopNotice(other) == nil)
        }

        let suite = "subtask-sources-" + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let localization = DesktopLocalization(preferences: preferences)
        try DesktopLocalization.$shared.withValue(localization) {
            localization.language = .simplifiedChinese
            #expect(ChatSubagentProgress.title(item) == "第 2 项　本条消息中的材\u{2060}料\u{00A0}1（本机）")
            #expect(ChatSubagentProgress.title(first) == "第 1 项　所选文\u{2060}档\u{00A0}2（云端）")
            #expect(ChatSubagentProgress.title(second) == "第 2 项　所选文\u{2060}档\u{00A0}1（云端）")
            #expect(ChatSubagentProgress.status(page) == "第 2 轮，正在核对下一页")
            #expect(ChatSubagentProgress.status(follow) == "第 2 轮，正在向模型追问")
            #expect(ChatSubagentProgress.status(finished) == "第 2 轮，已完成")
            #expect(ChatSubagentProgress.status(failed) == "第 1 轮，引文未能核实")
            #expect(ChatSubagentProgress.status(missing) == "第 1 轮，没有可用材料")
            #expect(ChatSubagentProgress.status(interrupted) == "第 1 轮，请求未完成")
            #expect(ChatSubagentProgress.status(cancelled) == "第 1 轮，已取消")
            #expect(ChatSubagentProgress.status(stopped) == "第 1 轮，已停止等待")
            #expect(ChatSubagentProgress.stopNotice(stopped, subscriptionOnly: true) ==
                    "主机已停止等待此项结果。已发出的请求仍可能占用订阅额度。")
            #expect(ChatSubagentProgress.stopNotice(stopped) == "主机已停止等待此项结果。请求已发出，仍可能占用额度或产生费用。")
            #expect(ChatSubagentProgress.summary([cancelled, stopped]) == "2 项子任务，1 项已取消，1 项已停止等待")

            localization.language = .english
            #expect(ChatSubagentProgress.title(first) == "Subtask 1, selected document\u{00A0}2 (Cloud)")
            #expect(ChatSubagentProgress.title(second) == "Subtask 2, selected document\u{00A0}1 (Cloud)")
            #expect(ChatSubagentProgress.status(page) == "Round 2, Checking the next page")
            #expect(ChatSubagentProgress.status(follow) == "Round 2, Asking the model a follow-up")
            #expect(ChatSubagentProgress.status(finished) == "Round 2, Completed")
            #expect(ChatSubagentProgress.status(stopped) == "Round 1, Stopped waiting")
            let plan = try #require(ChatSubagentProgress.stopNotice(stopped, subscriptionOnly: true))
            #expect(plan.contains("subscription limit") && !plan.contains("charges"))
            let notice = try #require(ChatSubagentProgress.stopNotice(stopped))
            #expect(notice.contains("plan’s usage limit") && notice.contains("incur charges"))
            for language in [AppLanguage.english, .simplifiedChinese] {
                localization.language = language
                let type = DesktopTypography(ui: DesktopTypography.uiRange.upperBound)
                let view = VStack(alignment: .leading, spacing: 8) {
                    ChatSubagentProgress(agents: [failed, stopped], cancel: nil)
                    ChatSubagentProgress(agents: [page, follow]) { _ in }
                }
                .environment(\.desktopTypography, type)
                let narrow = try #require(ImageRenderer(content: view.frame(width: 208)).cgImage)
                let wide = try #require(ImageRenderer(content: view.frame(width: 550)).cgImage)
                #expect(narrow.width == 208 && wide.width == 550)
                #expect(narrow.height > wide.height && wide.height > 150)
            }
        }
    }

    @Test func terminalStatesAndSourceLabelsFitNarrowLayoutsInBothLanguages() throws {
        var tasks = SubagentProgress(id: UUID(), ordinal: 1, local: false, source: .tasks)
        var notes = SubagentProgress(id: UUID(), ordinal: 2, local: false, source: .notes)
        var message = SubagentProgress(id: UUID(), ordinal: 3, local: false, source: .message)
        tasks.start(at: now)
        tasks.finish(.completed, at: now)
        tasks.followUp()
        tasks.start(at: now)
        tasks.finish(.failed, at: now)
        notes.start(at: now)
        notes.finish(.timedOut, at: now)
        message.finish(.cancelled, at: now)
        let agents = [tasks, notes, message]
        let suite = "chat-subtasks-" + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let localization = DesktopLocalization(preferences: preferences)
        try DesktopLocalization.$shared.withValue(localization) {
            localization.language = .simplifiedChinese
            #expect(ChatSharedSubagentReview.scope == "最多 3 项，只使用本条消息和已选且获准发给此模型的材料。常规检索最多 3 次。所有子任务连同协调和追问，合计最多再向同一模型请求 6 次。")
            #expect(ChatSubagentProgress.summary(agents) == "3 项子任务，1 项失败，1 项超时，1 项已取消")
            #expect(ChatSubagentProgress.summary(agents, replyRunning: true).hasPrefix("正在生成回复…"))
            #expect(ChatSubagentProgress.title(notes) == "第 2 项　笔记（云端）")
            #expect(ChatSubagentProgress.status(tasks) == "第 2 轮，失败")
            #expect(ChatSubagentProgress.status(notes) == "第 1 轮，已超时")
            #expect(ChatSubagentProgress.stopLabel(notes, stopping: false) == "停止第 2 项")
            #expect(ChatSubagentProgress.stopLabel(notes, stopping: true) == "正在停止第 2 项…")
            localization.language = .english
            #expect(ChatSharedSubagentReview.scope.contains("up to 6 additional requests in total to the same model"))
            #expect(ChatSubagentProgress.summary(agents) == "3 subtasks, 1 failed, 1 timed out, 1 cancelled")
            #expect(ChatSubagentProgress.summary(agents, replyRunning: true).hasPrefix("Generating your reply…"))
            #expect(ChatSubagentProgress.title(tasks) == "Subtask 1, Tasks (Cloud)")
            #expect(ChatSubagentProgress.status(notes) == "Round 1, Timed out")
            #expect(ChatSubagentProgress.stopLabel(notes, stopping: false) == "Stop #2")
            #expect(ChatSubagentProgress.stopLabel(notes, stopping: true) == "Stopping #2…")
            var running = SubagentProgress(id: UUID(), ordinal: 2, local: false, source: .notes)
            running.start(at: .now)
            let mixed = [tasks, running, message]
            #expect(ChatSubagentProgress.summary(mixed, replyRunning: true) == "3 subtasks, 1 running, 1 failed, 1 cancelled")
            for language in [AppLanguage.simplifiedChinese, .english] {
                localization.language = language
                for scheme in [ColorScheme.light, .dark] {
                    let type = DesktopTypography(ui: DesktopTypography.uiRange.upperBound)
                    let view = VStack(alignment: .leading, spacing: 10) {
                        Text(verbatim: ChatSubagentProgress.summary(mixed, replyRunning: true))
                            .fixedSize(horizontal: false, vertical: true)
                        ChatSubagentProgress(agents: mixed) { _ in }
                        ChatSubagentProgress(agents: mixed, stopping: [running.id]) { _ in }
                        ChatSubagentProgress(agents: agents, cancel: nil)
                    }
                    .font(type.uiFont(.body))
                    .environment(\.desktopTypography, type)
                    .environment(\.colorScheme, scheme)
                    let narrow = try #require(ImageRenderer(content: view.frame(width: 208)).cgImage)
                    let wide = try #require(ImageRenderer(content: view.frame(width: 550)).cgImage)
                    #expect(narrow.width == 208 && wide.width == 550)
                    #expect(narrow.height > wide.height && wide.height > 300)
                }
            }
        }
    }
    #endif
}
