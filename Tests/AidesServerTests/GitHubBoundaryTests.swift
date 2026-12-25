#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GitHubBoundaryTests {
    private let credential = "ghu_" + "fixture-secret"

    @Test func reflectedCredentialsCannotReachAccountOrRepositoryChoices() async throws {
        try await GitHubAppAPITests().isolated { peer in
            let api = GitHubAppAPI(access: credential, transport: peer.transport, check: {})
            let expected = GitHubAppAPITests().selection
            #expect(try await api.verify(expected, appID: 518, subject: "17", requiring: ["pulls.read"]) == expected)
            let file = peer.root.appending(path: "responses.json")
            let targets = [
                ("GET /user", #"{"id":17,"login":"\#(credential)"}"#),
                ("GET /user/installations/81/repositories?per_page=100&page=1", #"""
                 {"total_count":1,"repositories":[{"id":45,"name":"\#(credential)","full_name":"org/\#(credential)",
                   "owner":{"id":24,"login":"org"},"private":true,"disabled":false,"archived":false,
                   "permissions":{"pull":true,"push":false}}]}
                 """#)
            ]
            for (path, payload) in targets {
                let body = try JSONDecoder().decode(CJ.self, from: Data(payload.utf8))
                try JSONEncoder().encode([path: ["body": body]]).write(to: file)
                await #expect(throws: ComponentAdapterError.invalid) {
                    try await api.choices(appID: 518, subject: "17")
                }
                #expect(peer.events.last == path)
            }
        }
    }

    @Test func escapedCredentialsAndRoundedIdentifiersNeverReachBusinessResults() {
        func valid(_ json: String) -> Bool {
            GitHubAppAPI.decode(Data(json.utf8), credential: credential) != nil
        }
        #expect(valid(#"{"result":[{"number":17,"login":"fixture","id":17,"public":false}]}"#))
        #expect(!valid(#"{"result":[{"body":"\u0067hu_fixture-secret"}]}"#))
        #expect(!valid(#"{"result":{"\u0067hu_fixture-secret":true}}"#))
        for key in ["id", "app_id", "target_id", "number", "total_count"] {
            #expect(!valid(#"{"result":[{"\#(key)":17.0000000000000000001}]}"#))
        }
        #expect(GitHubAppOAuth.validSubject("9007199254740991"))
        for value in ["0", "+17", "0017", "17.0", "9007199254740992", "9223372036854775807"] {
            #expect(!GitHubAppOAuth.validSubject(value))
        }
    }
}
#endif
