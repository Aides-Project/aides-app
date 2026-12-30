import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct HomeOverviewScopeTests {
    private func queue(_ count: Int, in f: OperationFixture, titles: [String] = []) async throws -> [UUID] {
        var ids = [UUID]()
        for index in 0..<count {
            let id = UUID()
            _ = try await f.service.createChat(.init(title: titles.indices.contains(index) ? titles[index] : "Parcel \(index)", role: .task, projectID: nil,
                                                      areaID: nil, id: id), deviceID: f.owner)
            let input = NewMessage(text: "Private body F507", modelID: f.model.id, approveCloud: false,
                                   cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                                   toolkitResourceID: nil, toolkitMailAccountID: nil)
            _ = try await f.service.message(in: id, input: input, deviceID: f.owner)
            ids.append(id)
        }
        return ids
    }

    private let queued = HomeSearchRestrictions(states: [.queued], recent: false, role: nil,
                                                device: nil, assignedTarget: nil)

    @Test func legacyAggregateWithoutMembershipKeepsOnlyVerifiableLinks() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        _ = try await queue(10, in: f)
        var state = await f.service.store.snapshot()
        let id = UUID()
        let first = try state.homeReviewedPage(queued, device: f.owner, now: .now)
        try #require(first.rows.count == 8 && first.totalMatches == 10)
        try state.fixtureHomeReceipt(first, id: id, owner: f.owner)
        let second = HomeAgentConversation.Turn(question: "What about the first one?", answer: "First displayed task")
        state.homeAgent?.conversations[0].value.turns.append(second)
        // Simulate a pre-membership ledger at the Codable boundary.
        state.homeAgent?.conversations[0].totals = nil
        let data = try AppJSON.encoder().encode(state.homeAgent)
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var records = try #require(object["conversations"] as? [[String: Any]])
        records[0].removeValue(forKey: "totals")
        object["conversations"] = records
        let legacy = try AppJSON.decoder().decode(HomeAgentLedger.self, from: JSONSerialization.data(withJSONObject: object))
        try #require(legacy.conversations.first?.totals == nil)
        state.homeAgent = legacy
        state.reconcileHome(now: .now, force: true)
        let result = try #require(state.homeSnapshot(for: f.owner, now: .now).conversations.first)
        #expect(!result.turns[0].answer.contains("10") && result.turns[0].tasks == first.rows.compactMap { $0.task?.reference })
        #expect(result.turns[1].answer == "First displayed task")
        let updated = try AppJSON.encoder().encode(state.homeAgent)
        let restored = try AppJSON.decoder().decode(HomeAgentLedger.self, from: updated)
        #expect(restored.conversations.first?.totals?.isEmpty == true)
        #expect(restored.conversations.first?.value == result)
    }
}

extension HomeOverviewScopeTests {
    @Test func repeatedCountsShareOnlySerializedMembersAndRespectLastClearAndThirdDeviceRevocation() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let third = try await f.service.pair(code: f.service.host.createInvite(), name: "Observer").deviceID
        _ = try await queue(12, in: f)
        var state = await f.service.store.snapshot()
        let workspace = try #require(state.workspaceID)
        func members(_ snapshot: ServerState) throws -> Int {
            let data = try AppJSON.encoder().encode(snapshot.homeAgent)
            let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let history = try #require(json["conversations"])
            let restored = try AppJSON.decoder().decode(HomeAgentLedger.self, from: data)
            #expect(restored == snapshot.homeAgent)
            guard let dictionary = history as? [String: Any] else { return 0 }
            let groups = try #require(dictionary["members"] as? [String: Any])
            // The earlier [Conversation] layout must fail closed, not
            // silently decode a member list as a set of empty records.
            let encoded = try JSONSerialization.data(withJSONObject: history)
            #expect(throws: (any Error).self) {
                try AppJSON.decoder().decode([HomeAgentLedger.Conversation].self, from: encoded)
            }
            var damaged = dictionary
            damaged["members"] = [:]
            let broken = try JSONSerialization.data(withJSONObject: damaged)
            #expect(throws: (any Error).self) {
                try AppJSON.decoder().decode(HomeConversationStorage.self, from: broken)
            }
            return groups.count
        }
        for device in [f.owner, f.owner, f.peer, third] {
            let page = try state.homeReviewedPage(queued, device: device, now: .now)
            try state.fixtureHomeReceipt(page, id: UUID(), owner: device)
        }
        state.prepareWorkspaceCommit()
        #expect(try members(state) == 3)
        #expect(try state.homeSnapshot(for: third, now: .now).conversations.count == 1)
        #expect(try state.homeSnapshot(for: f.owner, now: .now).conversations.count == 2)
        let committed = state
        try await f.service.store.update { db in db = committed }
        _ = try await f.service.revoke(third, deviceID: f.owner)
        state = await f.service.store.snapshot()
        #expect(try members(state) == 2)
        #expect(throws: (any Error).self) { try state.homeSnapshot(for: third, now: .now) }
        try state.applyHomeAction(.init(workspaceID: workspace, action: .clear), device: f.owner, now: .now)
        #expect(try members(state) == 1)
        #expect(try state.homeSnapshot(for: f.peer, now: .now).conversations.count == 1)
        try state.applyHomeAction(.init(workspaceID: workspace, action: .clear), device: f.peer, now: .now)
        #expect(try members(state) == 0)
    }
}
