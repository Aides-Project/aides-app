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
        #expect(!old.supportsCloudSubagents(in: modern))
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
            #expect(ChatSubagentProgress.summary(agents) == "3 项子任务 · 1 项失败 · 1 项超时 · 1 项已取消")
            #expect(ChatSubagentProgress.title(notes) == "2. 笔记 · 云端")
            #expect(ChatSubagentProgress.status(tasks).contains("第 2 轮"))
            localization.language = .english
            #expect(ChatSubagentProgress.summary(agents) == "3 subtasks · 1 failed · 1 timed out · 1 cancelled")
            #expect(ChatSubagentProgress.title(tasks) == "1. Tasks · Cloud")
            for scheme in [ColorScheme.light, .dark] {
                let view = ChatSubagentProgress(agents: agents) { _ in }
                    .frame(width: 176)
                    .environment(\.colorScheme, scheme)
                let image = try #require(ImageRenderer(content: view).cgImage)
                #expect(image.width == 176 && image.height > 80)
            }
        }
    }
    #endif
}
