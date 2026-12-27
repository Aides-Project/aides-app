#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct AccountNameProjectionTests {
    @Test func onlyDuplicateVisibleNamesNeedCodesAndNoNewSecretsAreProjected() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try await AccountFixture(root)
        let first = try await fixture.connect()
        let second = try await fixture.connect(["subject": .string("second-private-subject")])
        var state = await fixture.service.store.snapshot()
        let owner = try #require(state.accounts.links[first.id]?.account)
        let peer = try #require(state.accounts.links[second.id]?.account)
        state.accounts.identities[owner]?.name = "Work · School"
        state.accounts.identities[peer]?.name = "Work · School"
        let solo = try #require(state.accountAccess([first.id])[first.id.uuidString])
        #expect(solo["alias"] == .string("Work · School"))
        #expect(solo["connectionName"] == .string("Same name"))
        #expect(solo["duplicate"] == .bool(false))
        let both = state.accountAccess([first.id, second.id])
        #expect(both[first.id.uuidString]?["duplicate"] == .bool(true))
        #expect(both[first.id.uuidString]?["label"] != both[second.id.uuidString]?["label"])
        state.accounts.identities[peer]?.name = "Personal"
        #expect(state.accountAccess([first.id, second.id])[first.id.uuidString] == solo)
        let encoded = try JSONEncoder().encode(both)
        for value in [owner.uuidString, peer.uuidString, "synthetic-access", "second-private-subject"] {
            #expect(encoded.range(of: Data(value.utf8)) == nil)
        }
    }
}
#endif
