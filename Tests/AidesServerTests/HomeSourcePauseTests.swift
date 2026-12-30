import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct HomeSourcePauseTests {
    private func change(_ service: AidesService, _ scope: ContextScope, enabled: Bool, by device: UUID) async throws {
        try await service.store.update { state in
            try state.editMemory(.init(state.contextRevision ?? 0, .automatic(scope, enabled)), device: device)
        }
    }

    @Test func aPeerCanPauseAProjectAndProgressWithoutExposingItsHistoryUntilEveryScopeResumes() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let active = try await ContinuityConversation(fixture: f).submit("Make a short outline", peer: true)
        var ask = HomeAgentAction(workspaceID: active.owner.workspaceID, action: .ask)
        ask.question = "哪些任务在运行？"
        ask.language = "zh"
        ask.conversationID = UUID()
        let first = try await f.service.fixtureHomeHistory(ask, device: f.owner)
        let turn = try #require(first.conversations.first?.turns.first)
        try #require(turn.tasks?.first?.taskID == active.run.id)
        try await change(f.service, .project(f.project.id), enabled: false, by: f.peer)
        #expect(try await f.service.homeSnapshot(f.owner).conversations.isEmpty)
        ask.question = "第一个现在呢？"
        await #expect(throws: (any Error).self) { try await f.service.homeAction(ask, device: f.owner) }
        let paused = await f.service.store.snapshot()
        #expect(paused.homeAgent?.conversations.first?.value.turns.first == turn)
        #expect(!paused.homeOverviewValid(turn.tasks ?? [], device: f.owner, now: .now))
        try await change(f.service, .chat(f.chat.id), enabled: false, by: f.owner)
        _ = try await f.service.cancelTask(active.run.id, deviceID: f.peer)
        try await change(f.service, .project(f.project.id), enabled: true, by: f.peer)
        let reopened = try await AidesService(host: f.service.host)
        #expect(try await reopened.homeSnapshot(f.owner).conversations.isEmpty)
        try await change(reopened, .chat(f.chat.id), enabled: true, by: f.peer)
        let current = try await reopened.homeSnapshot(f.owner)
        let history = try #require(current.conversations.first?.turns.first)
        #expect(history.answer == turn.answer && history.updatedTaskIDs == [active.run.id])
        #expect(try await reopened.homeSnapshot(f.peer).conversations.isEmpty)
        let result = try await reopened.homeAction(ask, device: f.owner)
        let answer = try #require(result.conversations.first?.turns.last)
        #expect(answer.tasks == nil && answer.itemVersions == nil)
    }

    @Test func rapidResumeInvalidatesOnlyAnInFlightReplyThatUsedThePausedPath() async throws {
        // An explicitly selected waiting item is the only route that supplies
        // its task evidence to a live Home model.
        let approval = try await ActionFixture(cloud: false, storageOnly: true)
        defer { approval.base.cleanup() }
        try await approval.proposeChange()
        let snapshot = try await approval.service.homeSnapshot(approval.base.owner)
        let item = try #require(snapshot.items.first)
        var ask = HomeAgentAction(workspaceID: snapshot.workspaceID, action: .ask, item: item)
        ask.question = "Which tasks are running?"
        ask.conversationID = UUID()
        let f = approval.base
        var state = await f.service.store.snapshot()
        let lookup = try HomeReplyPlan(ask, in: state, device: f.owner, now: .now)
        try #require(lookup.items == [item.version])
        ask = .init(workspaceID: snapshot.workspaceID, action: .ask)
        ask.question = "Write a birthday card."
        ask.conversationID = UUID()
        let free = try HomeReplyPlan(ask, in: state, device: f.owner, now: .now)
        try #require(free.tasks.isEmpty && free.items.isEmpty)
        let extra = Chat(title: "Other", role: .task)
        state.app.chats.append(extra)
        for id in [extra.id, f.chat.id] {
            for enabled in [false, true] {
                let edit = MemoryEdit(state.contextRevision ?? 0, .automatic(.chat(id), enabled))
                try state.editMemory(edit, device: f.peer)
                state.reconcileHome(now: .now, force: true)
            }
            try free.check(state, now: .now)
            if id == extra.id { try lookup.check(state, now: .now) }
        }
        #expect(state.homeOverviewValid(lookup.tasks, device: f.owner, now: .now))
        #expect(throws: (any Error).self) { try lookup.save("obsolete", in: &state, now: .now) }
        #expect(state.homeAgent?.conversations.isEmpty != false)
    }

    @Test func revokedPinsAreRetiredEvenIfRestoredBeforeResume() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let active = try await ContinuityConversation(fixture: f).submit("Write a draft", peer: true)
        var ask = HomeAgentAction(workspaceID: active.owner.workspaceID, action: .ask)
        ask.question = "Which tasks are running?"
        ask.conversationID = UUID()
        _ = try await f.service.fixtureHomeHistory(ask, device: f.owner)
        try await change(f.service, .global, enabled: false, by: f.peer)
        let paused = await f.service.store.snapshot()
        try #require(paused.homeAgent?.conversations.count == 1)
        func retired(_ revoke: (inout ServerState) -> Void) -> Bool {
            var state = paused
            revoke(&state)
            state.reconcileHome(now: .now, force: true)
            var resumed = paused
            resumed.homeAgent = state.homeAgent
            resumed.disabledMemory = nil
            resumed.reconcileHome(now: .now, force: true)
            return resumed.homeAgent?.conversations.isEmpty == true
        }
        #expect(retired { $0.app.chats[0].archivedAt = .now })
        #expect(retired { $0.app.chats[0].messages.removeAll { $0.id == active.origin } })
        #expect(retired { $0.app.devices.removeAll { $0.id == f.peer } })
        #expect(retired { $0.app.projects.removeAll { $0.id == f.project.id } })
        try await f.service.store.update {
            $0.context.forgotten[active.origin] = true
            $0.revise()
        }
        try await f.service.store.update {
            $0.context.forgotten[active.origin] = nil
            $0.revise()
        }
        try await change(f.service, .global, enabled: true, by: f.owner)
        #expect(try await f.service.homeSnapshot(f.owner).conversations.isEmpty)
    }

    @Test func pausedWaitingTaskHidesLinkedEventAndRestoresReadFollowSnoozeAndConversation() async throws {
        let f = try await HomeLinksTests.Fixture()
        defer { f.approval.base.cleanup() }
        let linked = try await f.service.linkHomeEvent(.init(target: f.target, change: .link(f.selected.source)), device: f.owner)
        try await f.move("pinned", time: "12:00")
        let initial = try await f.service.homeSnapshot(f.owner)
        let item = try #require(initial.items.first { $0.kind == .meeting })
        let chat = try #require(item.chatID)
        let id = initial.workspaceID
        var ask = HomeAgentAction(workspaceID: id, action: .ask, item: item)
        ask.question = "Why now?"
        ask.conversationID = UUID()
        _ = try await f.service.homeAction(ask, device: f.owner)
        _ = try await f.service.homeAction(.init(workspaceID: id, action: .read, item: item), device: f.peer)
        var follow = HomeAgentAction(workspaceID: id, action: .follow, item: item)
        follow.until = Date(timeIntervalSince1970: floor(Date.now.timeIntervalSince1970) + 210)
        _ = try await f.service.homeAction(follow, device: f.owner)
        var later = HomeAgentAction(workspaceID: id, action: .snooze, item: item)
        later.until = follow.until?.addingTimeInterval(-70)
        _ = try await f.service.homeAction(later, device: f.peer)
        try await change(f.service, .chat(chat), enabled: false, by: f.peer)
        for device in [f.owner, f.peer] {
            let hidden = try await f.service.homeSnapshot(device)
            #expect(hidden.items.isEmpty && hidden.snoozed.isEmpty && hidden.conversations.isEmpty)
        }
        let claim = HomeAgentAction(workspaceID: id, action: .claim, item: item)
        await #expect(throws: (any Error).self) { try await f.service.homeClaim(claim, device: f.owner) }
        let paused = await f.service.store.snapshot()
        #expect(paused.homeEventLinks?[f.target.task]?.id == linked.linked)
        #expect(paused.components.receipts[f.target.receipt]?["status"] == .string("waiting"))
        #expect(paused.homeCandidates(for: f.owner, now: .now).isEmpty)
        let details = try await f.service.operationDetails(f.target.task, device: f.owner)
        #expect(details.componentReview != nil && details.homeEvent == nil)
        await #expect(throws: (any Error).self) {
            try await f.service.homeEvents(.init(target: linked, query: "Presentation"), device: f.owner)
        }
        let taskBinding = try #require(paused.bindings?.firstIndex { $0.id == f.approval.binding.id })
        let origin = try #require(paused.context.requests[f.target.task]?.origin)
        let index = try #require(paused.app.chats.firstIndex { $0.id == chat })
        func revoked(stopped: Bool = false, _ revoke: (inout ServerState) -> Void) -> Bool {
            var state = paused
            state.homeAgent?.settings.enabled = !stopped
            revoke(&state)
            state.pruneHomeEventLinks()
            state.reconcileHome(now: .now, force: true)
            return state.homeEventLinks == nil && state.homeAgent?.entries[item.version] == nil
                && state.homeAgent?.conversations.isEmpty == true && state.homeAgent?.following[item.id] == nil
        }
        for stopped in [false, true] {
            #expect(revoked(stopped: stopped) { $0.app.chats[index].archivedAt = .now })
            #expect(revoked(stopped: stopped) { $0.context.forgotten[origin] = true })
            #expect(revoked(stopped: stopped) { $0.bindings?[taskBinding].generation = UUID() })
            #expect(revoked(stopped: stopped) { $0.components.settings[f.binding] = nil })
            #expect(revoked(stopped: stopped) {
                $0.components.datasets[f.dataset]?.records["events"]?.removeLast()
                $0.components.datasets[f.dataset]?.revision += 1
            })
        }
        let reopened = try await AidesService(host: f.service.host)
        #expect(try await reopened.homeSnapshot(f.peer).snoozed.isEmpty)
        try await change(reopened, .chat(chat), enabled: true, by: f.owner)
        let restored = try await reopened.homeSnapshot(f.peer)
        let meeting = try #require(restored.snoozed.first)
        #expect(meeting.version == item.version && meeting.isRead)
        #expect(meeting.followUntil == follow.until && meeting.snoozedUntil == later.until)
        let resume = HomeAgentAction(workspaceID: id, action: .resume, item: meeting)
        let result = try await reopened.homeAction(resume, device: f.owner)
        #expect(result.conversations.first?.id == ask.conversationID)
        #expect(try await reopened.homeSnapshot(f.peer).conversations.isEmpty)
    }

    @Test func independentlyAuthorizedCalendarCanMoveButNotLoseItsGrantDuringTaskPause() async throws {
        let f = try await HomeLinksTests.Fixture(localOnly: true)
        defer { f.approval.base.cleanup() }
        let linked = try await f.service.linkHomeEvent(.init(target: f.target, change: .link(f.selected.source)), device: f.owner)
        let scope = ContextScope.chat(f.approval.base.chat.id)
        try await change(f.service, scope, enabled: false, by: f.owner)
        try await f.move("pinned", time: "12:00")
        #expect(try await f.service.homeSnapshot(f.owner).items.isEmpty)
        try await change(f.service, scope, enabled: true, by: f.peer)
        let resumed = await f.service.store.snapshot()
        #expect(resumed.homeEventLinks?[f.target.task]?.id == linked.linked)
        #expect(f.projected(in: resumed, for: f.owner)?.kind == .meeting)
        #expect(f.projected(in: resumed, for: f.peer)?.kind == .approval)
        try await change(f.service, scope, enabled: false, by: f.peer)
        for enabled in [false, true] {
            try await f.service.store.update { state in
                let index = try #require(state.bindings?.firstIndex { $0.id == f.binding })
                state.bindings?[index].enabled = enabled
                state.revise()
            }
        }
        try await change(f.service, scope, enabled: true, by: f.owner)
        let after = await f.service.store.snapshot()
        #expect(after.homeEventLinks == nil)
        #expect(f.projected(in: after, for: f.owner)?.kind == .approval)
    }
}
