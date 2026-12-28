import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct HomeIncrementalSyncTests {
    @Test func twoPairedCursorsReceiveOnlyPositionsAndRevisionsForPrivateHomeWrites() async throws {
        let f = try await ActionFixture(cloud: false)
        defer { f.base.cleanup() }
        try await f.proposeChange()
        let service = f.service
        let owner = f.base.owner, peer = f.base.peer
        let start = try await service.bootstrap(deviceID: owner)
        let second = try await service.bootstrap(deviceID: peer)
        let snapshot = try await service.homeSnapshot(owner)
        let item = try #require(snapshot.items.first)
        let read = HomeAgentAction(workspaceID: snapshot.workspaceID, action: .read, item: item)
        _ = try await service.homeAction(read, device: owner)
        _ = try await service.homeAction(read, device: peer)
        var ask = HomeAgentAction(workspaceID: snapshot.workspaceID, action: .ask)
        ask.question = "Private question P5W8"
        ask.conversationID = UUID()
        let saved = try await service.homeAction(ask, device: owner)
        let answer = try #require(saved.conversations.first?.turns.last?.answer)
        for (device, initial) in [(owner, start), (peer, second)] {
            let page = try await service.changes(after: initial.cursor, deviceID: device, timeout: .zero)
            #expect(!page.reset && !page.hasMore && page.commits.count == 2)
            #expect(page.cursor.position == initial.cursor.position + 2)
            #expect(page.revision == saved.revision && page.revision == initial.state.revision + 2)
            #expect(page.commits.allSatisfy {
                !$0.invalidate && $0.events.isEmpty && $0.patches.isEmpty && $0.metrics == nil &&
                $0.revision == $0.previousRevision + 1
            })
            let wire = String(decoding: try AppJSON.encoder().encode(page), as: UTF8.self)
            #expect(!wire.contains("P5W8") && !wire.contains(answer) && !wire.contains(item.version))
            let updated = try await service.homeSnapshot(device)
            #expect(updated.revision == page.revision && updated.items.first?.isRead == true)
            #expect(updated.conversations.count == (device == owner ? 1 : 0))
        }
    }

    @Test func ordinaryEditsSharingOneRevisionWithHomeAndPairingRevocationStillInvalidate() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let start = try await service.bootstrap(deviceID: f.owner)
        let clear = HomeAgentAction(workspaceID: start.cursor.workspaceID, action: .clear)
        _ = try await service.homeAction(clear, device: f.owner)
        // Simulate a larger transaction that also touches the Home ledger.
        try await service.store.update { state in
            state.app.areas.append(Area(name: "Separate business edit", icon: .hammer, sortOrder: 1))
            try state.applyHomeAction(clear, device: f.owner, now: .now)
        }
        let changes = try await service.changes(after: start.cursor, deviceID: f.owner, timeout: .zero)
        #expect(changes.commits.map(\.invalidate) == [false, true])
        _ = try await service.revoke(f.peer, deviceID: f.owner)
        let removed = try await service.changes(after: changes.cursor, deviceID: f.owner, timeout: .zero)
        #expect(removed.commits.contains { $0.invalidate })
        await #expect(throws: (any Error).self) {
            try await service.changes(after: changes.cursor, deviceID: f.peer, timeout: .zero)
        }
    }

    @Test func aReviewPrunedByTheSameHomeWriteRequiresAFreshProjection() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let start = try await service.bootstrap(deviceID: f.owner)
        try await service.store.update { state in
            state.context.appleReviews[UUID()] = .init(fields: [:], expires: .distantPast, pin: "expired")
        }
        let clear = HomeAgentAction(workspaceID: start.cursor.workspaceID, action: .clear)
        _ = try await service.homeAction(clear, device: f.owner)
        #expect(await service.store.snapshot().context.appleReviews.isEmpty)
        let page = try await service.changes(after: start.cursor, deviceID: f.owner, timeout: .zero)
        #expect(page.commits.map(\.invalidate) == [true])
    }

    @Test func retainingPrivateLeasesIsCheapButEvenPartialRevocationStillRepairs() throws {
        var before = ServerState.newWorkspace()
        let first = UUID()
        for account in [first, UUID()] {
            let key = HubSpotCounters.Key(device: UUID(), account: account, generation: UUID(), binding: UUID(),
                                          areaEpoch: nil, portal: "synthetic", sources: [], connectionLease: UUID())
            _ = try before.context.hubSpotCounters.begin(key, deadline: Date.now.addingTimeInterval(30))
        }
        var after = before
        after.app.revision += 1
        after.context.homeWriteRevision = after.app.revision
        #expect(after.canAdvanceHomeRevision(after: before))
        after.context.hubSpotCounters.cancel(first, lease: nil)
        #expect(!after.context.hubSpotCounters.isEmpty)
        #expect(!after.canAdvanceHomeRevision(after: before))
    }
}
