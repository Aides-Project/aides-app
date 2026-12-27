#if DEBUG
import AidesCore
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct CredentialReplacementDisplayTests {
    @Test func tokenIssueWaitsForInputAndNeverIncludesTheValue() throws {
        let secret = "synthetic-value"
        #expect(ComponentAccountReview.httpTokenIssue("") == nil)
        #expect(ComponentAccountReview.httpTokenIssue(secret) == nil)
        let invalid = try #require(ComponentAccountReview.httpTokenIssue(secret + "\n"))
        let long = try #require(ComponentAccountReview.httpTokenIssue(String(repeating: secret, count: 600)))
        #expect(!invalid.contains(secret))
        #expect(!long.contains(secret))
        #expect(invalid != long)
    }

    @Test func titleOnlyDisambiguatesWithinTheReviewedInstallationAndSource() async {
        let workspace = Workspace()
        let identity = UUID()
        let title = "Demo · Team"
        let row = ComponentJSON.object(["id": .string(UUID().uuidString), "installation": .string("a"),
            "entry": .string("repository"), "origin": .string("https://api.github.com"), "name": .string(title)])
        let other = row.updating("id", .string(UUID().uuidString))
        let review = ComponentAccountReview(account: row, workspace: identity, revision: 1, status: .connected, canRotate: true)
        for duplicate in [false, true] {
            let client = ComponentClient(area: nil) { command in
                #expect(command["action"] == .string("catalog"))
                let peer = duplicate ? other : other.updating("installation", .string("b"))
                return .object(["workspaceID": .string(identity.uuidString), "revision": .number(1),
                                "installations": .array([]), "connections": .array([row, peer])])
            }
            await client.refresh()
            #expect(client.connections.count == 2)
            let editor = ReplaceComponentHTTPToken(workspace: workspace, client: client, review: review)
            #expect(editor.accountTitle == (duplicate ? title + " (" + String(row.fieldID.prefix(8)) + ")" : title))
        }
    }
}
#endif
