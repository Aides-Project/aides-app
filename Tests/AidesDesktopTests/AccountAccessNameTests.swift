import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct AccountAccessNameTests {
    @Test func legacyCatalogPreservesPunctuationAndOnlyDisambiguatesRepeatedTitles() throws {
        let id = UUID(), other = UUID()
        let title = "Work · School · Source · West"
        let first = title + " · " + id.accountTag
        var peers = [id.uuidString: ComponentJSON.object(["label": .string(first)])]
        let names = try #require(AccountAccessIssue.Names.legacy(first, id: id, known: "Source · West", peers: peers))
        #expect(names.alias == "Work · School")
        #expect(names.connection == "Source · West")
        #expect(!names.duplicate)
        peers[other.uuidString] = .object(["label": .string(title + " · " + other.accountTag)])
        #expect(AccountAccessIssue.Names.legacy(first, id: id, known: names.connection, peers: peers)?.duplicate == true)
        #expect(AccountAccessIssue.Names.legacy(first, id: id, known: "Unrelated", peers: peers) == nil)
    }

    @Test func oldChatLabelsRoundTripWithoutGuessingBindingOrAlteringRawText() throws {
        let id = UUID()
        let source = "Case · Work"
        let old = AccountAccessIssue(id: UUID(), workspace: UUID(), connection: id,
                                     label: source + " · " + id.accountTag, status: .paused)
        let data = try JSONEncoder().encode(old)
        #expect(!String(decoding: data, as: UTF8.self).contains("\"names\""))
        let decoded = try JSONDecoder().decode(AccountAccessIssue.self, from: data)
        #expect(decoded == old)
        #expect(decoded.displayLabel == source + "\n#" + id.accountTag)
        let current = AccountAccessIssue(id: old.id, workspace: old.workspace, connection: id, label: old.label,
            status: .paused, names: .init(connection: "Work", alias: "Lab · East", source: "Mail"))
        #expect(current.displayLabel == "Mail\nLab · East\nWork")
    }
}
