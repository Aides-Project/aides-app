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
