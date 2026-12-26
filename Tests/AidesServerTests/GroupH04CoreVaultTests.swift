import Foundation
import Testing
@testable import AidesServer

struct GroupH04CoreVaultTests {
    @Test func restartUsesSeparateKeyAndNeverResetsOnCorruption() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let vault = BotVault(directory: directory, workspace: UUID())
        var ledger = BotLedger()
        let id = UUID()
        let text = "receipt-only-private-text"
        ledger.messages[id] = .init(id: id, binding: UUID(), event: "123", received: .now,
                                    expires: Date.now.addingTimeInterval(300), text: text)
        let bytes = try BotVault.encode(ledger)
        let row = try vault.seal(bytes, initial: true)
        #expect(row.range(of: Data(text.utf8)) == nil)
        #expect(try vault.seal(bytes, initial: false) != row)
        #expect(try vault.read(row).messages[id]?.text == text)
        #expect(throws: (any Error).self) { try vault.read(row + Data([0])) }
        let other = BotVault(directory: directory, workspace: UUID())
        #expect(throws: (any Error).self) { try other.read(row) }
        let path = directory.appendingPathComponent("credentials/bot-inbox-" + vault.workspace.uuidString)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path.path)
        #expect(throws: (any Error).self) { try vault.read(row) }
        try FileManager.default.removeItem(at: path)
        #expect(throws: (any Error).self) { try vault.read(row) }
        #expect(throws: (any Error).self) { try vault.seal(bytes, initial: false) }
        #expect(!FileManager.default.fileExists(atPath: path.path))
    }
}
