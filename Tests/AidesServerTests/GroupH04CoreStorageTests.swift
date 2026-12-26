import AidesCore
import CryptoKit
import Foundation
import Testing
@testable import AidesServer

struct GroupH04CoreStorageTests {
    @Test func preInboxWorkspaceRestartsAndRejectsCorruptOrMissingRows() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let id = UUID()
        var state = ServerState()
        state.workspaceID = id
        let original = try state.workspaceSnapshot()
        #expect(!String(decoding: original, as: UTF8.self).contains("botInbox"))
        let store = try StateStore(directory: directory, defaultState: state)
        let vault = BotVault(directory: directory, workspace: id)
        #expect(try vault.read(nil).seen.isEmpty)
        let row = try vault.seal(BotVault.encode(BotLedger()), initial: true)
        try await store.update {
            $0.context.sealedBotInbox = row
            $0.botInboxDigest = Data(SHA256.hash(data: row))
        }
        let reopened = try #require(StateStore<ServerState>.readExisting(directory: directory))
        #expect(reopened.context.sealedBotInbox == row)
        let snapshot = try reopened.workspaceSnapshot()
        var missing = try AppJSON.decoder().decode(ServerState.self, from: snapshot)
        #expect(throws: (any Error).self) { try missing.restoreRows([:]) }
        #expect(throws: (any Error).self) { try missing.restoreRows(["botInbox:" + id.uuidString: row + Data([1])]) }
        #expect(reopened.chatState.chats.isEmpty)
    }
}
