import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct HomeAgentTests {
    @Test func emptyWorkspaceNeedsNoAreaChatSubscriptionOrProvider() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try Host(environment: ["AIDES_DATA_DIR": root.appending(path: "data").path,
                                          "AIDES_MODEL_CACHE_DIR": root.appending(path: "models").path])
        let service = try await AidesService(host: host)
        let device = try await service.pair(code: host.createInvite(), name: "Test").deviceID
        let initial = try await service.homeSnapshot(device)
        #expect(initial.items.isEmpty && !initial.modelAvailable)
        var ask = HomeAgentAction(workspaceID: initial.workspaceID, action: .ask)
        ask.question = "有需要我处理的吗？"
        ask.language = "zh"
        ask.conversationID = UUID()
        let reply = try await service.homeAction(ask, device: device)
        #expect(reply.conversations.first?.turns.first?.answer.contains("本地模型") == true)
        let state = await service.store.snapshot()
        #expect(state.runs.isEmpty && state.app.chats.isEmpty && state.app.areas.isEmpty)
        #expect(state.context.calls.isEmpty)
        let second = try await service.pair(code: host.createInvite(), name: "Peer").deviceID
        #expect(try await service.homeSnapshot(second).conversations.isEmpty)
        var archive = HomeAgentAction(workspaceID: initial.workspaceID, action: .archive)
        archive.conversationID = ask.conversationID
        #expect(try await service.homeAction(archive, device: device).conversations.first?.archived == true)
        var delete = HomeAgentAction(workspaceID: initial.workspaceID, action: .delete)
        delete.conversationID = ask.conversationID
        #expect(try await service.homeAction(delete, device: device).conversations.isEmpty)
    }

    @Test func committedApprovalWithoutHomeSurvivesSnoozeAndWithdrawsOnPeerDecision() async throws {
        let f = try await ActionFixture(cloud: false)
        defer { f.base.cleanup() }
        let service = f.service
        let before = await f.latest()
        try await f.proposeChange()
        let committed = await f.latest()
        #expect(committed.homeAgent?.entries.count == 1)
        #expect(committed.app.chats.count == before.app.chats.count)
        #expect(committed.runs.count == before.runs.count)
        let snapshot = try await service.homeSnapshot(f.base.owner)
        let peer = try await service.homeSnapshot(f.base.peer)
        let item = try #require(snapshot.items.first)
        #expect(item.taskID == f.request.taskID && peer.items.first?.id == item.id)
        #expect(!item.eligible && !item.isRead)
        let id = snapshot.workspaceID
        let read = HomeAgentAction(workspaceID: id, action: .read, item: item)
        #expect(try await service.homeAction(read, device: f.base.owner).items.first?.isRead == true)
        let revision = await f.latest().app.revision
        _ = try await service.homeAction(read, device: f.base.peer)
        #expect(await f.latest().app.revision == revision)
        var ask = HomeAgentAction(workspaceID: id, action: .ask, item: item)
        ask.question = "Why now?"
        ask.conversationID = UUID()
        let answer = try await service.homeAction(ask, device: f.base.owner)
        #expect(answer.conversations.first?.itemID == item.id)
        #expect(await f.latest().app.chats.first?.messages.count == before.app.chats.first?.messages.count)
        var later = HomeAgentAction(workspaceID: id, action: .snooze, item: item)
        let due = Date.now.addingTimeInterval(90)
        later.until = due
        #expect(try await service.homeAction(later, device: f.base.owner).items.isEmpty)
        #expect(try await service.homeSnapshot(f.base.peer).items.isEmpty)
        let restored = try await AidesService(host: service.host)
        #expect(try await restored.homeSnapshot(f.base.owner).items.isEmpty)
        try await restored.homeTick(now: due.addingTimeInterval(1))
        let returned = try await restored.homeSnapshot(f.base.owner)
        #expect(returned.items.count == 1 && returned.items.first?.isRead == false)
        let deny = try await f.review(allow: false)
        _ = try await restored.decide(f.request.taskID, input: deny, device: f.base.peer)
        let withdrawn = try await restored.homeSnapshot(f.base.owner)
        #expect(withdrawn.items.isEmpty && withdrawn.conversations.isEmpty)
        #expect(await restored.store.snapshot().homeAgent?.entries.isEmpty != false)
        await #expect(throws: (any Error).self) {
            try await restored.homeAction(read, device: f.base.owner)
        }
    }

    @Test func workspaceAndModelSelectionAreCheckedBeforeChangingAnything() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let snapshot = try await f.service.homeSnapshot(f.owner)
        let wrong = HomeAgentAction(workspaceID: UUID(), action: .clear)
        await #expect(throws: (any Error).self) { try await f.service.homeAction(wrong, device: f.owner) }
        var edit = HomeAgentAction(workspaceID: snapshot.workspaceID, action: .settings)
        edit.settings = snapshot.settings
        edit.settings?.modelID = f.model.id
        await #expect(throws: (any Error).self) { try await f.service.homeAction(edit, device: f.owner) }
        edit.settings?.modelID = nil
        edit.settings?.notifications = true
        #expect(try await f.service.homeAction(edit, device: f.owner).settings.notifications)
        #expect(try await !f.service.homeSnapshot(f.peer).settings.notifications)
        await #expect(throws: (any Error).self) { try await f.service.homeAction(edit, device: f.peer) }
        _ = try await f.service.revoke(f.owner, deviceID: f.peer)
        await #expect(throws: (any Error).self) { try await f.service.homeSnapshot(f.owner) }
    }
}

extension HomeAgentTests {
    @Test func disablingIsNotErasureAndDoesNotResurrectAResolvedDecision() async throws {
        let f = try await ActionFixture(cloud: false, storageOnly: true)
        defer { f.base.cleanup() }
        try await f.proposeChange()
        let device = f.base.owner
        let initial = try await f.service.homeSnapshot(device)
        let item = try #require(initial.items.first)
        let id = initial.workspaceID
        var question = HomeAgentAction(workspaceID: id, action: .ask, item: item)
        question.conversationID = UUID()
        question.question = "Why?"
        _ = try await f.service.homeAction(question, device: device)
        var follow = HomeAgentAction(workspaceID: id, action: .follow, item: item)
        follow.until = Date.now.addingTimeInterval(210)
        _ = try await f.service.homeAction(follow, device: device)
        var snooze = HomeAgentAction(workspaceID: id, action: .snooze, item: item)
        snooze.until = Date.now.addingTimeInterval(90)
        _ = try await f.service.homeAction(snooze, device: device)
        var toggle = HomeAgentAction(workspaceID: id, action: .settings)
        toggle.settings = initial.settings
        toggle.settings?.enabled = false
        let off = try await f.service.homeAction(toggle, device: device)
        #expect(off.items.isEmpty && off.snoozed.isEmpty && off.conversations.isEmpty)
        #expect(await f.latest().homeAgent?.nextCheck == nil)
        toggle.settings = off.settings
        toggle.settings?.enabled = true
        let restored = try await f.service.homeAction(toggle, device: device)
        #expect(restored.snoozed.first?.followUntil == follow.until)
        let resume = HomeAgentAction(workspaceID: id, action: .resume, item: item)
        #expect(try await f.service.homeAction(resume, device: device).conversations.count == 1)
        toggle.settings = restored.settings
        toggle.settings?.enabled = false
        let disabled = try await f.service.homeAction(toggle, device: device)
        let decision = try await f.review(allow: false)
        _ = try await f.service.decide(f.request.taskID, input: decision, device: f.base.peer)
        toggle.settings = disabled.settings
        toggle.settings?.enabled = true
        let resolved = try await f.service.homeAction(toggle, device: device)
        #expect(resolved.items.isEmpty && resolved.conversations.isEmpty && resolved.snoozed.isEmpty)
        #expect(await f.latest().homeAgent?.following.isEmpty == true)
    }
}
