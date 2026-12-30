import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct HomeOverviewFilterTests {
    private func ask(_ question: String, on service: AidesService, as device: UUID, zh: Bool = false,
                     conversation: UUID = UUID(), item: HomeAgentItem? = nil) async throws -> HomeAgentConversation.Turn {
        let snapshot = try await service.homeSnapshot(device)
        var action = HomeAgentAction(workspaceID: snapshot.workspaceID, action: .ask, item: item)
        action.conversationID = conversation
        action.question = question
        action.language = zh ? "zh" : "en"
        let result = try await service.homeAction(action, device: device)
        return try #require(result.conversations.first { $0.id == conversation }?.turns.last)
    }

    @Test func verifiedCalendarLinkHasBothInstantsAndElapsedTimeOnlyForItsAudience() async throws {
        let f = try await HomeLinksTests.Fixture(localOnly: true)
        defer { f.approval.base.cleanup() }
        let missing = try await ask("有哪些跨领域依赖？", on: f.service, as: f.owner, zh: true)
        #expect(missing.itemVersions == nil && !missing.answer.contains("15:30"))
        _ = try await f.service.linkHomeEvent(.init(target: f.target, change: .link(f.selected.source)), device: f.owner)
        try await f.move("pinned", time: "15:30")
        let snapshot = try await f.service.homeSnapshot(f.owner)
        let event = try #require(snapshot.items.first { $0.kind == .meeting })
        let id = UUID()
        let links = try await ask("有哪些跨领域依赖？", on: f.service, as: f.owner, zh: true, conversation: id, item: event)
        #expect(links.itemVersions == [event.version] && links.answer.contains("审批"))
        let delta = try await ask("提前了多久？", on: f.service, as: f.owner, zh: true, conversation: id, item: event)
        #expect(delta.itemVersions == [event.version] && delta.answer.contains("1 小时 30 分钟"))
        #expect(delta.answer.contains("17:00") && delta.answer.contains("15:30"))
        let length = try await ask("这次提前了多少分钟？", on: f.service, as: f.owner, zh: true, conversation: id, item: event)
        #expect(length.itemVersions == [event.version] && !length.answer.contains("匹配项"))
        #expect(length.answer.contains("1 小时 30 分钟"))
        let details = try await ask("How much earlier is the event?", on: f.service, as: f.owner, item: event)
        #expect(details.answer.contains("1 hour 30 minutes") && !details.answer.contains("Presentation"))
        let peer = try await ask("Which dependencies span multiple areas?", on: f.service, as: f.peer)
        #expect(peer.itemVersions == nil && !peer.answer.contains("15:30"))
        let owner = try await ask("What are the cross-area dependencies?", on: f.service, as: f.owner)
        #expect(owner.itemVersions == nil && !owner.answer.contains("15:30"))
        try await f.move("pinned", time: "18:00", version: 2)
        let changed = try await f.service.homeSnapshot(f.owner)
        #expect(!changed.conversations.contains { $0.id == id })
        let gone = try await ask("日程提前了多久？", on: f.service, as: f.owner, zh: true)
        #expect(gone.itemVersions == nil && !gone.answer.contains("15:30"))
    }
}
