#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct AccountRetirementReviewTests {
    @Test func invalidSelectionsNeverBecomeWholeAccountEdits() throws {
        let id = UUID(), device = UUID()
        var p: [String:CJ] = ["action":.string("accountImpact"), "revision":.int(4),
                              "workspaceID":.id(UUID()), "account":.id(UUID()), "remove":.bool(false)]
        #expect(try RetirementScope(.object(p), device:device).selection == nil)
        for selection: CJ in [.null, .string("invalid"), .array([]), .array([.id(id),.null]), .array([.id(id),.id(id)])] {
            p["connections"] = selection
            #expect(throws:ComponentAdapterError.invalid) { try RetirementScope(.object(p), device:device) }
        }
        p["connections"] = .array([.id(id)])
        #expect(try RetirementScope(.object(p), device:device).selection == [id])
    }

    @Test func previewPinsDeviceStoreIntentAndLifetime() async throws {
        let reviews = RetirementReviews(), sibling = RetirementReviews()
        let device = UUID(), store = ObjectIdentifier(reviews), now = ContinuousClock.now
        var p: [String:CJ] = ["action":.string("accountImpact"), "revision":.int(4),
                              "workspaceID":.id(UUID()), "account":.id(UUID()), "remove":.bool(false)]
        let scope = try RetirementScope(.object(p), device:device)
        let id = await reviews.present(scope, stamp:"original", store:store, now:now)
        p["preview"] = .id(id)
        p["remove"] = nil
        p["action"] = .string("accountDisconnect")
        let confirm = try RetirementScope(.object(p), device:device)
        let other = try RetirementScope(.object(p), device:UUID())
        p["action"] = .string("accountRemove")
        let remove = try RetirementScope(.object(p), device:device)
        #expect(await reviews.stamp(id, scope:confirm, store:store, now:now) == "original")
        #expect(await reviews.stamp(id, scope:remove, store:store, now:now) == nil)
        #expect(await reviews.stamp(id, scope:other, store:store, now:now) == nil)
        #expect(await reviews.stamp(id, scope:scope, store:ObjectIdentifier(sibling), now:now) == nil)
        #expect(await reviews.stamp(id, scope:confirm, store:store, now:now + .seconds(300)) == nil)
    }

    @Test func duplicatesJoinWithoutSharingAcrossDevices() async throws {
        let reviews = RetirementReviews()
        let request = CJ.object(["action":.string("accountImpact"), "revision":.int(4),
                                 "workspaceID":.id(UUID()), "account":.id(UUID()), "remove":.bool(false)])
        let scope = try RetirementScope(request, device:UUID())
        let other = try RetirementScope(request, device:UUID())
        let store = ObjectIdentifier(reviews)
        let id = await reviews.present(scope, stamp:"same", store:store)
        let (began, signal) = AsyncStream.makeStream(of:Void.self)
        let (finish, release) = AsyncStream.makeStream(of:Void.self)
        let task = Task {
            try await reviews.confirm(id, scope:scope, store:store) { stamp in
                #expect(stamp == "same")
                signal.yield()
                for await _ in finish { break }
                return RetirementReceipt(id:id, scopeDigest:"scope", revision:4, removing:false, pending:[], results:[])
            }
        }
        for await _ in began { break }
        await #expect(throws:ComponentAdapterError.conflict) {
            try await reviews.confirm(id, scope:other, store:store) { _ in throw ComponentAdapterError.failed }
        }
        let join = Task {
            try await reviews.confirm(id, scope:scope, store:store) { _ in throw ComponentAdapterError.failed }
        }
        defer { signal.finish(); release.finish() }
        for _ in 0..<1_000 where await !reviews.hasWaiter(id) { await Task.yield() }
        let joined = await reviews.hasWaiter(id)
        release.yield()
        #expect(joined)
        let duplicate = try await join.value
        #expect(try await task.value.projection == duplicate.projection)
    }

    @Test func residueDoesNotLeakToClients() throws {
        let id = UUID(), generation = UUID()
        let receipt = RetirementReceipt(id:id, scopeDigest:"private", revision:1, removing:true,
                                        pending:[.init(generation:generation, legacy:false)],
                                        results:[.init(connection:UUID(), provider:"unconfirmed")])
        let decoded = try RetirementReceipt.decode(CJ.encoding(receipt), id:id)
        #expect(decoded.pending == receipt.pending)
        #expect(decoded.projection["cleanupPending"] == .bool(true))
        let json = String(decoding:try JSONEncoder().encode(decoded.projection), as:UTF8.self)
        #expect(!json.contains(generation.uuidString) && !json.contains("private"))
    }
}
#endif
