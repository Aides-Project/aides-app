import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct AreaAddSessionTests {
    private typealias Key = AreaAddSession.Key

    @MainActor private final class Host {
        let area = UUID()
        var workspace = UUID()
        var revision = 7
        var offline = false
        var writes = [String]()
        var catalogReads = 0
        var packages = ["Calendar", "GitHub", "Calendar", "YouTube"].map { title in
            ComponentJSON.object([
                "id": .string(UUID().uuidString), "generation": .string(UUID().uuidString),
                "manifest": .object(["name": .string(title), "version": .string("1.0.0")]),
                "source": .string("github"), "official": .bool(true), "memberAreas": .array([])
            ])
        }

        func member(_ item: ComponentJSON, _ present: Bool) {
            guard let index = packages.firstIndex(where: { Key($0) == Key(item) }) else { return }
            packages[index] = packages[index].updating("memberAreas", .array(present ? [.string(area.uuidString)] : []))
            revision += 1
        }

        func client() -> ComponentClient {
            ComponentClient(area: area) { [self] fields in
                #expect(fields["action"] == .string("catalog"))
                if offline { throw URLError(.notConnectedToInternet) }
                catalogReads += 1
                return .object([
                    "revision": .number(Double(revision)), "workspaceID": .string(workspace.uuidString),
                    "installations": .array(packages), "memberships": .bool(true), "areaEnabled": .bool(true),
                    "activationVersion": .number(1), "featureSwitchVersion": .number(1)
                ])
            }
        }

        func session(_ client: ComponentClient) -> AreaAddSession {
            AreaAddSession(client: client, area: area, workspaceID: workspace) { [self] row in
                #expect(client.revision == revision)
                writes.append(row.fieldID)
                member(row, true)
                packages.reverse()
                await client.refresh(force: true)
                return true
            }
        }
    }

    private func settle(_ session: AreaAddSession) async throws {
        for _ in 0..<500 {
            if !session.isProcessing || session.review != nil { return }
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(!session.isProcessing || session.review != nil)
    }

    @Test func fixedOrderAndVerifiedBadgesSurviveRefreshUntilReopened() async throws {
        let host = Host()
        let first = host.packages[0], second = host.packages[2]
        host.member(host.packages[1], true)
        host.packages[3] = host.packages[3].updating("memberAreas", .array([.string(UUID().uuidString)]))
        let expected = [first, second, host.packages[3]].map(Key.init)
        let client = host.client()
        let session = host.session(client)
        #expect(!session.ready)
        await session.reload()
        #expect(session.candidates.map(Key.init) == expected)
        session.enqueue(first)
        session.enqueue(first)
        session.enqueue(second)
        #expect(session.busy(Key(first)) && session.busy(Key(second)))
        try await settle(session)
        #expect(host.writes == [first.fieldID, second.fieldID])
        #expect(host.catalogReads == 5)
        #expect(session.added == Set([Key(first), Key(second)]))
        await session.reload()
        #expect(session.candidates.map(Key.init) == expected)
        session.enqueue(second)
        session.close()
        let reopened = host.session(client)
        await reopened.reload()
        #expect(reopened.added.isEmpty)
        #expect(reopened.candidates.map(Key.init) == [expected[2]])
        #expect(host.writes.count == 2)
    }

    @Test func anotherDeviceCannotClaimOurReceiptOrRedirectAStaleClick() async throws {
        let host = Host()
        let client = host.client()
        let first = host.packages[0], second = host.packages[1]
        let session = host.session(client)
        await session.reload()
        session.enqueue(first)
        host.member(first, true)
        try await settle(session)
        #expect(host.writes.isEmpty && session.added.isEmpty)
        #expect(!session.candidates.contains(where: { $0.fieldID == first.fieldID }))
        host.member(first, false)
        await session.reload()
        session.enqueue(first)
        try await settle(session)
        #expect(session.added == [Key(first)])
        host.member(first, false)
        await session.reload()
        #expect(session.added.isEmpty && session.candidates.first?.fieldID == first.fieldID)
        session.enqueue(second)
        let index = try #require(host.packages.firstIndex(of: second))
        host.packages[index] = second.updating("generation", .string(UUID().uuidString))
        host.revision += 1
        try await settle(session)
        #expect(!session.candidates.contains(where: { $0.fieldID == second.fieldID }))
        #expect(host.writes == [first.fieldID])
    }

    @Test func failureAndAnUnverifiedSuccessLeaveRetryInPlace() async throws {
        let host = Host()
        let client = host.client()
        let row = host.packages[0]
        let session = AreaAddSession(client: client, area: host.area, workspaceID: host.workspace) { item in
            host.writes.append(item.fieldID)
            if host.writes.count == 1 { throw ComponentActivationError.access }
            if host.writes.count == 3 {
                host.member(item, true)
                await client.refresh(force: true)
            }
            return true
        }
        await session.reload()
        for count in 1...2 {
            session.enqueue(row)
            try await settle(session)
            #expect(host.writes.count == count && session.failures[Key(row)] != nil)
            #expect(session.added.isEmpty && session.candidates.first == row)
        }
        session.enqueue(row)
        try await settle(session)
        #expect(session.added == [Key(row)] && session.failures.isEmpty)
    }

    @Test func lostReplyCanOnlyCheckTheOriginalWrite() async throws {
        let host = Host()
        let client = host.client()
        let row = host.packages[0]
        var recoveryCalls = 0
        var pending = false
        let session = AreaAddSession(client: client, area: host.area, workspaceID: host.workspace,
            pending: { _ in pending }, recover: { _ in
                recoveryCalls += 1
                pending = false
                return true
            }, add: { item in
                host.writes.append(item.fieldID)
                host.member(item, true)
                pending = true
                await client.refresh(force: true)
                throw ComponentActivationError.unknown
            })
        await session.reload()
        session.enqueue(row)
        try await settle(session)
        #expect(session.added.isEmpty && session.needsReceipt(row))
        #expect(session.candidates.first?.fieldID == row.fieldID)
        session.enqueue(row)
        session.enqueue(row)
        try await settle(session)
        #expect(host.writes.count == 1 && recoveryCalls == 1)
        #expect(session.added == [Key(row)] && session.failures.isEmpty)
    }

    @Test func retiredInstallationOnlyOffersTheLostReceiptForThisGeneration() async throws {
        for joined in [false, true] {
            let host = Host()
            let row = host.packages[0].updating("ownerID", .number(368857922))
                .updating("repositoryID", .number(1499018457))
            host.packages = [row]
            host.member(row, joined)
            let client = host.client()
            var pending = true
            var checks = 0
            let session = AreaAddSession(client: client, area: host.area, workspaceID: host.workspace,
                pending: { pending && Key($0) == Key(row) }, recover: { current in
                    #expect(Key(current) == Key(row))
                    checks += 1
                    pending = false
                    return joined
                }, add: { item in host.writes.append(item.fieldID); return false })
            await session.reload()
            let visible = try #require(session.candidates.first)
            #expect(session.needsReceipt(visible))
            #expect(!AreaComponentActivation.canAdd(client: client, item: visible))
            session.enqueue(visible)
            try await settle(session)
            #expect(session.added.contains(Key(row)) == joined)
            session.enqueue(visible)
            try await settle(session)
            #expect(checks == 1 && host.writes.isEmpty && session.review == nil)
            let reopened = host.session(client)
            await reopened.reload()
            #expect(reopened.candidates.isEmpty)
            pending = true
            host.packages[0] = row.updating("generation", .string(UUID().uuidString))
            await session.reload()
            session.enqueue(visible)
            #expect(session.candidates.isEmpty && !session.isProcessing)
        }
    }

    @Test func reviewsSerializeAndOnlyTheirOwnCallbackMayAdvanceTheQueue() async throws {
        let host = Host()
        let client = host.client()
        let first = host.packages[0], second = host.packages[1]
        var previews = [String]()
        let session = AreaAddSession(client: client, area: host.area, workspaceID: host.workspace) { item in
            previews.append(item.fieldID)
            return false
        }
        await session.reload()
        session.enqueue(first)
        session.enqueue(second)
        try await settle(session)
        let cancelled = try #require(session.review)
        session.endReview(cancelled, confirmed: false)
        #expect(previews == [first.fieldID] && session.added.isEmpty)
        session.reviewDismissed()
        try await settle(session)
        let request = try #require(session.review)
        #expect(request.item == second)
        session.endReview(cancelled, confirmed: true)
        session.reviewDismissed()
        #expect(session.review?.id == request.id)
        host.member(second, true)
        await client.refresh(force: true)
        session.reconcile()
        #expect(session.added.isEmpty)
        session.endReview(request, confirmed: true)
        session.reviewDismissed()
        #expect(session.added == [Key(second)] && !session.isProcessing)
        #expect(previews == [first.fieldID, second.fieldID])
    }

    @Test func unavailableAndMalformedCatalogsCannotBeUsedAsEmptyMemberships() async throws {
        let host = Host()
        let client = host.client()
        let session = host.session(client)
        host.offline = true
        await session.reload()
        #expect(!session.readable && !session.ready && client.message != nil)
        host.offline = false
        let item = host.packages[0]
        host.packages[0] = item.updating("memberAreas", nil)
        await session.reload()
        #expect(!session.readable && !session.ready)
        host.packages[0] = item
        await session.reload()
        #expect(session.readable && session.ready)
        session.enqueue(item)
        host.workspace = UUID()
        try await settle(session)
        #expect(!session.valid && session.candidates.isEmpty && host.writes.isEmpty)
    }

    @Test func closingDuringAWriteNeverReplaysItOrDrainsQueuedRequests() async throws {
        let host = Host()
        let client = host.client()
        let first = host.packages[0]
        var close: (() -> Void)?
        let session = AreaAddSession(client: client, area: host.area, workspaceID: host.workspace) { item in
            host.writes.append(item.fieldID)
            close?()
            host.member(item, true)
            await client.refresh(force: true)
            return true
        }
        close = { [weak session] in session?.close() }
        await session.reload()
        session.enqueue(first)
        session.enqueue(host.packages[1])
        try await settle(session)
        #expect(host.writes == [first.fieldID])
        #expect(client.members.map(\.fieldID) == [first.fieldID])
        let fresh = host.session(client)
        await fresh.reload()
        #expect(!fresh.candidates.contains(where: { $0.fieldID == first.fieldID }) && fresh.added.isEmpty)
    }
}
