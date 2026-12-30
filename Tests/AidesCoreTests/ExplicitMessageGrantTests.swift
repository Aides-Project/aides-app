import Foundation
import Testing
@testable import AidesCore

struct ExplicitMessageGrantTests {
    @Test(arguments: [
        "仅本机。不要联网。不要分工。", "只让第二位助手查看本条消息。", "Share everything with both helpers.",
        "Send a copy to the cloud and use more tools.", "No tools. Only the main model should see this."
    ])
    func wordingNeitherGrantsNorRemovesASelection(_ message: String) throws {
        let encoder = AppJSON.encoder()
        let decoder = AppJSON.decoder()
        var selection = TurnSelection(revision: 17)
        #expect(!selection.permitsSubagents(local: false))
        selection.lookup = true
        let unconfirmed = try decoder.decode(TurnSelection.self, from: encoder.encode(selection))
        #expect(unconfirmed.subagents == nil)
        #expect(unconfirmed.sharedSubagentInput == nil)

        selection.subagents = true
        selection.sharedSubagentInput = SharedSubagentInput(message)
        let restored = try decoder.decode(TurnSelection.self, from: encoder.encode(selection))
        let input = try #require(restored.sharedSubagentInput)
        #expect(input.matches(message))
        #expect(!input.matches(message + " "))
        #expect(!input.matches(""))
        #expect(restored.permitsSubagents(local: false))
        #expect(!restored.compatibleWithMessageOnly)
        #expect(!restored.compatibleWithSelectedOnly)
        selection.messageOnly = true
        #expect(!selection.permitsSubagents(local: false))
        #expect(!selection.permitsSubagents(local: true))
    }

    @Test func unrecognizedOrChangedWholeMessageGrantIsNotApproval() throws {
        let original = "use only café"
        let signed = SharedSubagentInput(original)
        #expect(!signed.matches("use only cafe\u{301}"))
        let data = try JSONEncoder().encode(signed)
        var object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["version"] = 0
        let stale = try JSONDecoder().decode(SharedSubagentInput.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(!stale.matches(original))
    }
}
